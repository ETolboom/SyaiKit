//
//  SyaiAccountSession.swift
//  SyaiKit
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import Foundation

public struct SyaiAccountSession: Codable, Sendable, Equatable {
    public var email: String
    public var refreshToken: String
    public var accessToken: String?
    public var glucoseSecretKey: String?
    public var userId: String?
    public var password: String?
    /// Which regional tenant this account lives on. Stored with the session so refresh,
    /// silent re-login, bind, calibration and telemetry all keep talking to the same host
    /// instead of falling back to global.
    public var region: SyaiRegion

    public init(
        email: String,
        refreshToken: String,
        accessToken: String? = nil,
        glucoseSecretKey: String? = nil,
        userId: String? = nil,
        password: String? = nil,
        region: SyaiRegion = .global
    ) {
        self.email = email
        self.refreshToken = refreshToken
        self.accessToken = accessToken
        self.glucoseSecretKey = glucoseSecretKey
        self.userId = userId
        self.password = password
        self.region = region
    }

    public init(
        email: String,
        backend: SyaiBackend,
        password: String? = nil,
        region: SyaiRegion = .global
    ) {
        self.init(
            email: email,
            refreshToken: backend.credentials.refreshToken,
            accessToken: backend.credentials.accessToken,
            glucoseSecretKey: backend.glucoseSecretKey,
            userId: backend.userId,
            password: password,
            region: region
        )
    }

    private enum CodingKeys: String, CodingKey {
        case email, refreshToken, accessToken, glucoseSecretKey, userId, password, region
    }

    /// Custom decoding so a session stored before regions existed still decodes: Keychain
    /// entries survive reinstall, and an existing user must stay logged in (as global).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        email = try c.decode(String.self, forKey: .email)
        refreshToken = try c.decode(String.self, forKey: .refreshToken)
        accessToken = try c.decodeIfPresent(String.self, forKey: .accessToken)
        glucoseSecretKey = try c.decodeIfPresent(String.self, forKey: .glucoseSecretKey)
        userId = try c.decodeIfPresent(String.self, forKey: .userId)
        password = try c.decodeIfPresent(String.self, forKey: .password)
        region = try c.decodeIfPresent(SyaiRegion.self, forKey: .region) ?? .global
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(email, forKey: .email)
        try c.encode(refreshToken, forKey: .refreshToken)
        try c.encodeIfPresent(accessToken, forKey: .accessToken)
        try c.encodeIfPresent(glucoseSecretKey, forKey: .glucoseSecretKey)
        try c.encodeIfPresent(userId, forKey: .userId)
        try c.encodeIfPresent(password, forKey: .password)
        try c.encode(region, forKey: .region)
    }

    public var credentials: SyaiCredentials {
        SyaiCredentials(refreshToken: refreshToken, accessToken: accessToken)
    }

    /// Backend for this account's tenant. `template` is an escape hatch for callers that
    /// need a different identity; by default the region stored with the session wins.
    public func backend(template: SyaiBackend? = nil) -> SyaiBackend {
        var b = (template ?? SyaiBackend.template(for: region)).withCredentials(credentials)
        b.glucoseSecretKey = glucoseSecretKey
        return b
    }

    public var refreshTokenExpiry: Date? { credentials.refreshTokenExpiry }
    public var hasValidSession: Bool { credentials.hasValidSession }

    public func withRotatedCredentials(_ c: SyaiCredentials, glucoseSecretKey gsk: String? = nil) -> SyaiAccountSession {
        SyaiAccountSession(
            email: email,
            refreshToken: c.refreshToken.isEmpty ? refreshToken : c.refreshToken,
            accessToken: c.accessToken ?? accessToken,
            glucoseSecretKey: gsk ?? glucoseSecretKey,
            userId: userId ?? c.userId,
            password: password,
            region: region
        )
    }
}
