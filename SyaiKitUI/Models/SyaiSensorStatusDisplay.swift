//
//  SyaiSensorStatusDisplay.swift
//  SyaiKitUI
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import LoopKitUI
import SwiftUI
import TesseraUI

enum SyaiSensorStatusDisplay: Equatable, CaseIterable {
    case noSensor
    case connecting
    case ok
    case warmingUp
    case expired
    case malfunction
    case notActivated
    case readingsUnavailable
    case signalLost

    enum Severity { case neutral, good, warning, critical }

    var severity: Severity {
        switch self {
        case .connecting,
             .noSensor,
             .warmingUp: return .neutral
        case .ok: return .good
        case .signalLost: return .warning
        case .expired,
             .malfunction,
             .notActivated,
             .readingsUnavailable: return .critical
        }
    }

    var iconName: String {
        switch self {
        case .noSensor: return "plus.circle"
        case .connecting: return "arrow.triangle.2.circlepath"
        case .ok: return "checkmark.circle.fill"
        case .warmingUp: return "hourglass"
        case .signalLost: return "antenna.radiowaves.left.and.right.slash"
        case .expired,
             .malfunction,
             .notActivated,
             .readingsUnavailable: return "exclamationmark.triangle.fill"
        }
    }

    func iconColor(_ guidanceColors: GuidanceColors) -> Color {
        switch severity {
        case .neutral: return .secondary
        case .good: return .green
        case .warning: return guidanceColors.warning
        case .critical: return guidanceColors.critical
        }
    }

    var title: String {
        switch self {
        case .noSensor: return String(localized: "No Sensor", comment: "status no sensor")
        case .connecting: return String(localized: "Connecting", comment: "status connecting")
        case .ok: return String(localized: "Sensor OK", comment: "status ok")
        case .warmingUp: return String(localized: "Warming Up", comment: "status warming up")
        case .expired: return String(localized: "Sensor Expired", comment: "status expired")
        case .malfunction: return String(localized: "Sensor Malfunction", comment: "status malfunction")
        case .notActivated: return String(localized: "Not Activated", comment: "status sensor not activated")
        case .readingsUnavailable: return String(localized: "Readings Unavailable", comment: "status unavailable")
        case .signalLost: return String(localized: "Signal Lost", comment: "status signal lost")
        }
    }

    var message: String {
        switch self {
        case .noSensor:
            return String(localized: "Pair a new sensor to start receiving readings.", comment: "msg no sensor")
        case .connecting:
            return String(localized: "Establishing a connection to your sensor.", comment: "msg connecting")
        case .ok:
            return String(localized: "Your sensor is functioning normally.", comment: "msg ok")
        case .warmingUp:
            return String(localized: "Your sensor is warming up.", comment: "msg warming up")
        case .expired:
            return String(localized: "Your sensor has expired. Start a new one as soon as possible.", comment: "msg expired")
        case .malfunction:
            return String(localized: "Your sensor is malfunctioning. Start a new one as soon as possible.", comment: "msg malfunction")
        case .notActivated:
            return String(localized: 
                "Your sensor reports itself as not activated. Check that your sensor is nearby, or re-pair if this continues.",
                comment: "msg sensor not activated"
            )
        case .readingsUnavailable:
            return String(localized: 
                "This could be due to compression or connection loss. Wait for it to resolve, or replace the sensor if it persists.",
                comment: "msg unavailable"
            )
        case .signalLost:
            return String(localized: 
                "Readings have been unavailable for a while. This could be compression or connection loss, and it usually resolves on its own. Replace the sensor only if it persists.",
                comment: "msg signal lost"
            )
        }
    }

    /// Which vital state TesseraUI's status row keys on. The verdict stays
    /// Syai's; the composite only needs to know what kind of state this is.
    var vitalState: DeviceVitalState {
        switch self {
        case .noSensor, .connecting, .warmingUp: return .unknown
        case .ok: return .neutral
        case .expired: return .expired
        case .malfunction, .notActivated: return .failed
        case .readingsUnavailable, .signalLost: return .outOfRange
        }
    }

    /// This state's severity, from the kit's own four roles, one to one. The
    /// composite paints a severity with the host's palette; which state is
    /// critical is still decided here.
    var deviceSeverity: DeviceSeverity {
        switch severity {
        case .neutral: return .neutral
        case .good: return .positive
        case .warning: return .warning
        case .critical: return .critical
        }
    }

    /// This status as the subject of `DeviceStatusSection`.
    var deviceStatus: DeviceStatus {
        DeviceStatus(
            vital: vitalState,
            severity: deviceSeverity,
            icon: iconName,
            title: title,
            message: message
        )
    }
}
