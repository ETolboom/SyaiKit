//
//  SyaiAccountSessionRegionTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import CryptoKit
@testable import SyaiKit
import XCTest

/// The region must live with the stored session so every later call hits the right tenant.
/// Covers the decode fallback, the stored-region backend, rotation and silent re-login.
final class SyaiAccountSessionRegionTests: XCTestCase {
    // MARK: - Stubbed transport

    /// Serves the login handshake (`security/exchangeKey`), `user/apiToken` and
    /// `user/mail/login`, and records every request so the test can assert the host.
    final class StubURLProtocol: URLProtocol {
        static var handler: ((URLRequest, Data?) -> (Int, Data))?
        static var requests: [(request: URLRequest, body: Data?)] = []

        static func reset() {
            handler = nil
            requests = []
        }

        override class func canInit(with _: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            // URLSession moves `httpBody` into `httpBodyStream` by the time it reaches
            // a URLProtocol, so read the stream rather than `request.httpBody`.
            let body = Self.readBody(of: request)
            Self.requests.append((request, body))
            let (status, data) = Self.handler?(request, body) ?? (500, Data())
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["content-type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}

        private static func readBody(of request: URLRequest) -> Data? {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return nil }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            return data
        }
    }

    private func makeStubbedSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    // MARK: - Fixtures

    /// A minimal unsigned JWT — only the payload claims are ever read.
    private func makeJWT(_ claims: [String: Any]) -> String {
        func b64url(_ d: Data) -> String {
            d.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header = b64url(Data(#"{"alg":"HS256","typ":"JWT"}"#.utf8))
        let payload = b64url(try! JSONSerialization.data(withJSONObject: claims))
        return "\(header).\(payload).signature"
    }

    private func jwt(sub: String, expiresIn: TimeInterval) -> String {
        makeJWT(["sub": sub, "exp": Int(Date().addingTimeInterval(expiresIn).timeIntervalSince1970)])
    }

    /// A valid `/security/exchangeKey` reply: a freshly generated server P-256 key so
    /// `deriveSession` succeeds. Responses are stubbed unenveloped, as in
    /// `SyaiEnvelopedClientTests`, so the derived key is never actually used.
    private func handshakeResponse() -> Data {
        let serverKey = P256.KeyAgreement.PrivateKey()
        let raw = serverKey.publicKey.rawRepresentation
        let body: [String: Any] = [
            "code": "OK",
            "data": [
                "serverPubKeyX": raw.prefix(32).base64EncodedString(),
                "serverPubKeyY": raw.suffix(32).base64EncodedString(),
                "secretId": "STUBSECRETID0001",
                "expireTime": Int(Date().addingTimeInterval(3600).timeIntervalSince1970) * 1000
            ]
        ]
        return try! JSONSerialization.data(withJSONObject: body)
    }

    private func stubSuccessfulLogin(access: String, refresh: String, userId: String) {
        let handshake = handshakeResponse()
        StubURLProtocol.handler = { request, _ in
            let path = request.url!.path
            if path.hasSuffix("security/exchangeKey") { return (200, handshake) }
            if path.hasSuffix("user/apiToken") {
                let body: [String: Any] = [
                    "code": "OK",
                    "data": "11111111-2222-3333-4444-555555555555"
                ]
                return (200, try! JSONSerialization.data(withJSONObject: body))
            }
            let body: [String: Any] = [
                "code": "OK",
                "data": [
                    "userId": userId,
                    "glucoseSecretKey": "SECRETKEY0000000",
                    "jwtToken": ["accessToken": access, "refreshToken": refresh]
                ]
            ]
            return (200, try! JSONSerialization.data(withJSONObject: body))
        }
    }

    // MARK: - Decoding

    /// A session stored before regions existed has no `region` key. Keychain entries
    /// survive reinstall, so it must decode as global instead of failing.
    func testLegacySessionJSONWithoutRegionDecodesAsGlobal() throws {
        let legacy = """
        {"email":"user@example.com","refreshToken":"r.token","accessToken":"a.token",\
        "glucoseSecretKey":"SECRETKEY0000000","userId":"cust-1","password":"pw"}
        """
        let session = try JSONDecoder().decode(SyaiAccountSession.self, from: Data(legacy.utf8))
        XCTAssertEqual(session.region, .global)
        XCTAssertEqual(session.email, "user@example.com")
        XCTAssertEqual(session.userId, "cust-1")
    }

    func testLegacyMinimalJSONWithoutRegionDecodesAsGlobal() throws {
        let legacy = #"{"email":"u@e.com","refreshToken":"r"}"#
        let session = try JSONDecoder().decode(SyaiAccountSession.self, from: Data(legacy.utf8))
        XCTAssertEqual(session.region, .global)
        XCTAssertNil(session.accessToken)
    }

    func testRoundTripKeepsEachRegion() throws {
        for region in SyaiRegion.allCases {
            let session = SyaiAccountSession(
                email: "user@example.com",
                refreshToken: "r.token",
                accessToken: "a.token",
                glucoseSecretKey: "SECRETKEY0000000",
                userId: "cust-1",
                password: "pw",
                region: region
            )
            let back = try JSONDecoder().decode(SyaiAccountSession.self, from: JSONEncoder().encode(session))
            XCTAssertEqual(back, session, "\(region)")
            XCTAssertEqual(back.region, region)
        }
    }

    // MARK: - Derived backend

    func testBackendUsesStoredRegionIdentity() {
        for region in SyaiRegion.allCases {
            let session = SyaiAccountSession(
                email: "u@e.com",
                refreshToken: "r",
                accessToken: jwt(sub: "cust-1", expiresIn: 1200),
                region: region
            )
            let backend = session.backend()
            XCTAssertEqual(backend.baseURL.host, region.baseURL.host, "\(region)")
            XCTAssertEqual(backend.packageName, region.packageName, "\(region)")
            XCTAssertEqual(backend.versionName, region.versionName, "\(region)")
            XCTAssertEqual(backend.versionCode, region.versionCode, "\(region)")
            XCTAssertEqual(backend.credentials.refreshToken, "r", "\(region)")
        }
    }

    /// The explicit template argument still wins, for callers that need a specific identity.
    func testBackendTemplateOverrideStillWins() {
        let session = SyaiAccountSession(email: "u@e.com", refreshToken: "r", region: .russia)
        XCTAssertEqual(session.backend(template: .syaiTemplate).baseURL.host, "api.syai.com")
    }

    func testRotationKeepsRegion() {
        for region in [SyaiRegion.russia, .china] {
            let session = SyaiAccountSession(
                email: "u@e.com",
                refreshToken: "r0",
                accessToken: "a0",
                glucoseSecretKey: "g0",
                userId: "cust-1",
                password: "pw",
                region: region
            )
            let rotated = session.withRotatedCredentials(
                SyaiCredentials(refreshToken: "r1", accessToken: "a1"),
                glucoseSecretKey: "g1"
            )
            XCTAssertEqual(rotated.region, region, "\(region)")
            XCTAssertEqual(rotated.refreshToken, "r1", "\(region)")
            XCTAssertEqual(rotated.accessToken, "a1", "\(region)")
            XCTAssertEqual(rotated.glucoseSecretKey, "g1", "\(region)")
            XCTAssertEqual(rotated.backend().baseURL.host, region.baseURL.host, "\(region)")
        }
    }

    // MARK: - Login / silent re-login host

    /// The factory both `login` and silent re-login build from must pick the tenant's host,
    /// not the global default.
    func testLoginProviderTargetsTheChosenRegion() {
        let manager = SyaiCGMManager()
        let china = manager.makeLoginProvider(email: "u@e.com", password: "pw", region: .china, session: .shared)
        XCTAssertEqual(china.template.baseURL.absoluteString, "https://api.aliyun.syai.com")
        XCTAssertEqual(china.template.packageName, "com.syai.tag")
        XCTAssertEqual(china.template.country, "CN")
        XCTAssertEqual(china.template.region, "CN")

        let russia = manager.makeLoginProvider(email: "u@e.com", password: "pw", region: .russia, session: .shared)
        XCTAssertEqual(russia.template.baseURL.absoluteString, "https://ru.syai.com")
        XCTAssertEqual(russia.template.packageName, "com.syai.tag.ru")
        XCTAssertEqual(russia.template.versionName, "1.38.0")
        XCTAssertEqual(russia.template.versionCode, "264631")
        XCTAssertEqual(russia.template.country, "RU")
        XCTAssertEqual(russia.template.region, "RU")
    }

    /// Silent re-login authenticates against the region stored on the account: the
    /// refresh/bind/calibration traffic would otherwise leave the RU tenant for global.
    func testSilentReloginTargetsStoredRegionHost() async throws {
        let access = jwt(sub: "cust-ru", expiresIn: 20 * 60)
        let refresh = jwt(sub: "cust-ru", expiresIn: 265 * 86400)
        stubSuccessfulLogin(access: access, refresh: refresh, userId: "cust-ru")

        // The manager loads the Keychain account on init; restore whatever was there.
        let saved = SyaiKeychain.loadAccount()
        defer {
            if let saved {
                SyaiKeychain.saveAccount(saved)
            } else {
                SyaiKeychain.deleteAccount()
            }
        }
        SyaiKeychain.deleteAccount()

        let manager = SyaiCGMManager()
        manager.account = SyaiAccountSession(
            email: "ru@example.com",
            refreshToken: "old-refresh",
            accessToken: "old-access",
            userId: "cust-ru",
            password: "pw",
            region: .russia
        )

        let maybeBackend = await manager.attemptSilentRelogin(session: makeStubbedSession())
        let backend = try XCTUnwrap(maybeBackend)

        XCTAssertEqual(backend.baseURL.host, "ru.syai.com")
        XCTAssertEqual(backend.packageName, "com.syai.tag.ru")
        XCTAssertEqual(backend.versionName, "1.38.0")
        XCTAssertEqual(backend.credentials.accessToken, access)

        XCTAssertFalse(StubURLProtocol.requests.isEmpty, "silent re-login should have hit the network stub")
        for sent in StubURLProtocol.requests {
            XCTAssertEqual(sent.request.url?.host, "ru.syai.com", "\(sent.request.url!.path)")
            XCTAssertEqual(sent.request.value(forHTTPHeaderField: "country"), "RU")
            XCTAssertEqual(sent.request.value(forHTTPHeaderField: "region"), "RU")
        }

        // The re-installed session keeps the tenant, not just the tokens.
        XCTAssertEqual(manager.account?.region, .russia)
        XCTAssertEqual(manager.account?.accessToken, access)
        XCTAssertEqual(manager.account?.backend().baseURL.host, "ru.syai.com")
    }
}
