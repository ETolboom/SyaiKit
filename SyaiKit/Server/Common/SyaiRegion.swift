//
//  SyaiRegion.swift
//  SyaiKit
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import Foundation

/// Regional Syai tenant an account lives on. Each region has its own backend, bundle id
/// and forced `country` / `region`, so the region travels with the session.
/// China is not yet verified with a real account.
public enum SyaiRegion: String, Codable, CaseIterable, Sendable {
    case global
    case russia
    case china

    /// API host for this tenant. Shared path prefix (`cgm/security/app/server`) is not region-specific.
    public var baseURL: URL {
        switch self {
        case .global: return URL(string: "https://api.syai.com")!
        case .russia: return URL(string: "https://ru.syai.com")!
        case .china: return URL(string: "https://api.aliyun.syai.com")!
        }
    }

    /// Host for event tracking. Russia has no separate one.
    public var trackingBaseURL: URL {
        switch self {
        case .global: return URL(string: "https://tracking.syai.com")!
        case .russia: return baseURL
        case .china: return URL(string: "https://tracking.aliyun.syai.com")!
        }
    }

    /// App bundle id the tenant expects. China has no separate package of its own.
    public var packageName: String {
        switch self {
        case .global, .china: return "com.syai.tag"
        case .russia: return "com.syai.tag.ru"
        }
    }

    /// App version string reported in the `versionName` header.
    /// Global / China mirror the global app (1.39.0), Russia the RU app (1.38.0).
    public var versionName: String {
        switch self {
        case .global, .china: return "1.39.0"
        case .russia: return "1.38.0"
        }
    }

    /// Build number reported in the `versionCode` header (`CFBundleVersion` on iOS).
    ///
    /// Global / China: 264831 for 1.39.0; Russia: 264631 for 1.38.0.
    public var versionCode: String {
        switch self {
        case .global, .china: return "264831"
        case .russia: return "264631"
        }
    }

    /// Forced ISO country code for the `country` / `region` headers; nil keeps the device locale.
    public var countryOverride: String? {
        switch self {
        case .global: return nil
        case .russia: return "RU"
        case .china: return "CN"
        }
    }

    /// Name shown in the region picker.
    public var displayName: String {
        switch self {
        case .global: return String(localized: "Global", comment: "Syai region: global tenant")
        case .russia: return String(localized: "Russia", comment: "Syai region: Russian tenant")
        case .china: return String(localized: "China", comment: "Syai region: Chinese tenant")
        }
    }

    /// Region to preselect for a locale, keyed on the region code rather than the language:
    /// a Russian speaker abroad most likely signed up with the global app.
    public static func suggested(for locale: Locale = .current) -> SyaiRegion {
        switch locale.region?.identifier.uppercased() {
        case "RU": return .russia
        case "CN": return .china
        default: return .global
        }
    }
}
