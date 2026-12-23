//
//  SyaiRegionTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

@testable import SyaiKit
import XCTest

/// Guards the per-tenant identity SyaiKit presents: each region has its own host,
/// bundle id, versions and (for RU / CN) a forced country/region. Logging in with the
/// wrong combination is what produced `User_NotExist` for Russian accounts.
final class SyaiRegionTests: XCTestCase {
    private func headers(for region: SyaiRegion) -> [String: String] {
        let template = SyaiBackend.template(for: region)
        var request = URLRequest(url: template.endpoint("user/mail/login"))
        template.applyBaseHeaders(&request)
        return request.allHTTPHeaderFields ?? [:]
    }

    // MARK: - Identity per region

    func testGlobalIdentity() {
        let template = SyaiBackend.template(for: .global)
        XCTAssertEqual(template.baseURL.absoluteString, "https://api.syai.com")
        XCTAssertEqual(template.endpoint("user/mail/login").absoluteString,
                       "https://api.syai.com/cgm/security/app/server/user/mail/login")
        XCTAssertEqual(template.packageName, "com.syai.tag")
        XCTAssertEqual(template.versionName, "1.39.0")
        XCTAssertEqual(template.versionCode, "264831")

        let headers = headers(for: .global)
        XCTAssertEqual(headers["packageName"], "com.syai.tag")
        XCTAssertEqual(headers["versionName"], "1.39.0")
        XCTAssertEqual(headers["versionCode"], "264831")
        // No override: headers follow the device locale, like the official global app.
        let deviceRegion = Locale.current.region?.identifier ?? "US"
        XCTAssertEqual(headers["country"], deviceRegion)
        XCTAssertEqual(headers["region"], deviceRegion)
    }

    func testRussiaIdentity() {
        let template = SyaiBackend.template(for: .russia)
        XCTAssertEqual(template.baseURL.absoluteString, "https://ru.syai.com")
        XCTAssertEqual(template.endpoint("user/mail/login").absoluteString,
                       "https://ru.syai.com/cgm/security/app/server/user/mail/login")
        XCTAssertEqual(template.packageName, "com.syai.tag.ru")
        XCTAssertEqual(template.versionName, "1.38.0")
        XCTAssertEqual(template.versionCode, "264631")

        let headers = headers(for: .russia)
        XCTAssertEqual(headers["packageName"], "com.syai.tag.ru")
        XCTAssertEqual(headers["versionName"], "1.38.0")
        XCTAssertEqual(headers["versionCode"], "264631")
        XCTAssertEqual(headers["country"], "RU")
        XCTAssertEqual(headers["region"], "RU")
    }

    func testChinaIdentity() {
        let template = SyaiBackend.template(for: .china)
        XCTAssertEqual(template.baseURL.absoluteString, "https://api.aliyun.syai.com")
        XCTAssertEqual(template.endpoint("user/mail/login").absoluteString,
                       "https://api.aliyun.syai.com/cgm/security/app/server/user/mail/login")
        // China has no separate bundle id; it shares the global package.
        XCTAssertEqual(template.packageName, "com.syai.tag")
        XCTAssertEqual(template.versionName, "1.39.0")
        XCTAssertEqual(template.versionCode, "264831")

        let headers = headers(for: .china)
        XCTAssertEqual(headers["packageName"], "com.syai.tag")
        XCTAssertEqual(headers["versionName"], "1.39.0")
        XCTAssertEqual(headers["versionCode"], "264831")
        XCTAssertEqual(headers["country"], "CN")
        XCTAssertEqual(headers["region"], "CN")
    }

    /// Uploads go to the account's own region; another host refuses its token.
    func testUploadURLsPerRegion() {
        let expected: [SyaiRegion: (api: String, tracking: String)] = [
            .global: ("https://api.syai.com", "https://tracking.syai.com"),
            .russia: ("https://ru.syai.com", "https://ru.syai.com"),
            .china: ("https://api.aliyun.syai.com", "https://tracking.aliyun.syai.com")
        ]
        for region in SyaiRegion.allCases {
            let backend = SyaiBackend.template(for: region)
            XCTAssertEqual(
                backend.glucoseUploadURL.absoluteString,
                expected[region]!.api + "/cgm/security/data/collect/collect/glucose/v2"
            )
            XCTAssertEqual(
                backend.eventTrackingURL.absoluteString,
                expected[region]!.tracking + "/ab-event/data/collect/security/eventTracking/batchStoreEventTracking"
            )
        }
    }

    /// Region-independent identity stays identical across tenants.
    func testSharedIdentityIsUnchangedAcrossRegions() {
        let global = SyaiBackend.template(for: .global)
        for region in SyaiRegion.allCases {
            let template = SyaiBackend.template(for: region)
            XCTAssertEqual(template.pathPrefix, global.pathPrefix, "\(region)")
            XCTAssertEqual(template.appName, global.appName, "\(region)")
            XCTAssertEqual(template.deviceId, global.deviceId, "\(region)")
            XCTAssertTrue(template.deviceId.hasPrefix("Syai Tag:"), "\(region)")
            XCTAssertEqual(template.userAgent, "ios", "\(region)")
            XCTAssertEqual(template.deviceModel, SyaiBackend.deviceHardwareModel, "\(region)")
            XCTAssertEqual(template.timeZoneName, global.timeZoneName, "\(region)")
            XCTAssertEqual(template.timeZoneOffsetSeconds, global.timeZoneOffsetSeconds, "\(region)")
            XCTAssertEqual(template.language, global.language, "\(region)")
        }
    }

    /// The template and the `SyaiBackend` init defaults read from the same source.
    func testGlobalRegionIsTheSingleSourceOfTruthForDefaults() {
        let template = SyaiBackend.syaiTemplate
        XCTAssertEqual(template.baseURL, SyaiRegion.global.baseURL)
        XCTAssertEqual(template.packageName, SyaiRegion.global.packageName)
        XCTAssertEqual(template.versionName, SyaiRegion.global.versionName)
        XCTAssertEqual(template.versionCode, SyaiRegion.global.versionCode)

        let defaulted = SyaiBackend(
            baseURL: URL(string: "https://example.invalid")!,
            pathPrefix: "cgm/security/app/server",
            productModel: "X1",
            credentials: .placeholder,
            appName: "Syai Tag",
            deviceId: "Syai Tag:a:n:0000000000000000"
        )
        XCTAssertEqual(defaulted.packageName, SyaiRegion.global.packageName)
        XCTAssertEqual(defaulted.versionName, SyaiRegion.global.versionName)
        XCTAssertEqual(defaulted.versionCode, SyaiRegion.global.versionCode)
    }

    /// `template(for:)` must reuse one install device id per process. This host has no
    /// Keychain persistence, so without the cached id every template gets a different one.
    func testTemplatesShareOneInstallDeviceID() {
        let first = SyaiBackend.template(for: .global).deviceId
        XCTAssertEqual(SyaiBackend.template(for: .russia).deviceId, first)
        XCTAssertEqual(SyaiBackend.template(for: .china).deviceId, first)
        XCTAssertEqual(SyaiBackend.syaiTemplate.deviceId, first)
        XCTAssertTrue(first.hasPrefix("Syai Tag:"))
    }

    // MARK: - Region suggestion

    func testSuggestedForRegionCodes() {
        XCTAssertEqual(SyaiRegion.suggested(for: Locale(identifier: "ru_RU")), .russia)
        XCTAssertEqual(SyaiRegion.suggested(for: Locale(identifier: "zh_CN")), .china)
        XCTAssertEqual(SyaiRegion.suggested(for: Locale(identifier: "nl_NL")), .global)
    }

    /// Language must not decide the tenant: a Russian speaker outside Russia most likely
    /// signed up with the global app, and an English speaker in Russia is in Russia.
    func testSuggestedKeysOnRegionNotLanguage() {
        XCTAssertEqual(SyaiRegion.suggested(for: Locale(identifier: "ru_US")), .global)
        XCTAssertEqual(SyaiRegion.suggested(for: Locale(identifier: "en_RU")), .russia)
        XCTAssertEqual(SyaiRegion.suggested(for: Locale(identifier: "zh_NL")), .global)
    }

    func testSuggestedWithoutRegionFallsBackToGlobal() {
        // Language-only / region-less locales have no region code at all.
        XCTAssertNil(Locale(identifier: "en").region)
        XCTAssertEqual(SyaiRegion.suggested(for: Locale(identifier: "en")), .global)
        XCTAssertEqual(SyaiRegion.suggested(for: Locale(identifier: "und")), .global)
    }

    // MARK: - Codable / display

    func testRawValuesRoundTrip() throws {
        let data = try JSONEncoder().encode(SyaiRegion.russia)
        XCTAssertEqual(try JSONDecoder().decode(SyaiRegion.self, from: data), .russia)
        XCTAssertEqual(SyaiRegion.allCases.map(\.rawValue), ["global", "russia", "china"])
    }

    func testDisplayNames() {
        XCTAssertEqual(SyaiRegion.global.displayName, "Global")
        XCTAssertEqual(SyaiRegion.russia.displayName, "Russia")
        XCTAssertEqual(SyaiRegion.china.displayName, "China")
    }
}
