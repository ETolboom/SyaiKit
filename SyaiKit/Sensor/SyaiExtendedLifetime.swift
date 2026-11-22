//
//  SyaiExtendedLifetime.swift
//  SyaiKit
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import Foundation

/// The lifetimes to offer a sensor during an extended activation, and when to
/// move on to the next one.
///
/// The sensor's wear window is whatever was written to its `activeDuration`
/// characteristic at activation. The server only ever hands out its own value
/// (14 days for the units seen so far), so an extended activation writes a
/// longer one itself and steps down when the sensor refuses it. A refusal looks
/// like a dropped link right after the duration write, which surfaces as an
/// interruption at `.duration` or `.rtc`; only those step down, and never once
/// the activate command may have been sent.
///
/// Candidates are wear durations, longest first: 30 days down to 15 a day at a
/// time, then the server's own value as the last resort. A server value at or
/// above the ceiling is never shortened. What goes on the wire is the wear
/// duration plus the preheat, the same convention the local activation path
/// used before activation moved to the server-built frames.
public struct SyaiExtendedLifetime: Equatable, Sendable {
    public static let ceiling: TimeInterval = 30 * 86400
    public static let floor: TimeInterval = 15 * 86400

    /// Server lifetimes outside this range are treated as garbage: no
    /// extension is attempted on top of them.
    static let plausibleServerRange: ClosedRange<TimeInterval> = (10 * 86400) ... (45 * 86400)

    /// Wear durations to try, longest first. The last one is the server's.
    public let candidates: [TimeInterval]
    public let serverWear: TimeInterval
    public let preheat: TimeInterval

    public init?(serverWear: TimeInterval, preheat: TimeInterval) {
        guard Self.plausibleServerRange.contains(serverWear), preheat >= 0 else { return nil }
        var candidates: [TimeInterval] = []
        var day = Self.ceiling
        while day >= Self.floor {
            if day > serverWear { candidates.append(day) }
            day -= 86400
        }
        candidates.append(serverWear)
        self.candidates = candidates
        self.serverWear = serverWear
        self.preheat = preheat
    }

    /// Seconds to write to `activeDuration` for candidate `index`.
    public func writtenSeconds(at index: Int) -> UInt32? {
        guard candidates.indices.contains(index) else { return nil }
        let total = candidates[index] + preheat
        guard total > 0, total <= TimeInterval(UInt32.max) else { return nil }
        return UInt32(total)
    }

    /// The next candidate after a failed activation write, or nil to stop
    /// stepping down (and fall back to the ordinary retry rules).
    public func nextIndex(after index: Int, failedAt step: SyaiActivationSequence.Step, activateSent: Bool) -> Int? {
        guard !activateSent, step == .duration || step == .rtc,
              candidates.indices.contains(index + 1) else { return nil }
        return index + 1
    }

    /// Decodes a read of the `activeDuration` characteristic: the first four
    /// bytes, little-endian, of the decrypted block. Diagnostics only.
    public static func decodeReadback(_ plaintext: Data) -> UInt32? {
        guard plaintext.count >= 4 else { return nil }
        let b = [UInt8](plaintext.prefix(4))
        return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    }
}
