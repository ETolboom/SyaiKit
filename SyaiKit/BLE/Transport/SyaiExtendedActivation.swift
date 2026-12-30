//
//  SyaiExtendedActivation.swift
//  SyaiKit
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import Foundation

struct SyaiExtendedActivation {
    enum DurationRejected: Error { case bySensor }

    // ATT 0x13 explicitly rejects the value. Generic errors (including
    // 0x0E) give no reason to try another duration.
    private static let attValueNotAllowed = 0x13
    static let day: UInt32 = 86_400
    private static let validSeconds = (10 * day)...(45 * day)
    private let info: DeviceInfo
    private let writesCoefficients: Bool
    let candidates: [UInt32]

    init(firmware: String, info: DeviceInfo, validationWarmup: TimeInterval = 0) throws {
        guard Self.firmwareMinor(firmware) != nil,
              Self.matchesFirmware(firmware, cloud: info.deviceVersion),
              (1...255).contains(info.coefficients.count),
              info.coefficients.allSatisfy({ Float($0).isFinite })
        else { throw SyaiPairingService.Failure.underlying("Missing factory settings for this firmware.") }
        self.info = info
        let parseVersion = SyaiFrameParser.parseVersion(forDeviceVersion: firmware)
        writesCoefficients = SyaiFrameParser.acceptsCoefficientWrite(parseVersion: parseVersion)
        // The duration characteristic includes warmup and grace in addition
        // to the advertised wear period. Readback is already the full duration.
        let extra = max(validationWarmup, info.preheatDuration) + info.graceDuration
        let durations = Self.wearCandidates(rated: info.activeDuration).map { Double($0) + extra }
        guard extra >= 0, durations.allSatisfy({ $0 <= Double(Self.validSeconds.upperBound) }) else {
            throw SyaiPairingService.Failure.underlying("Invalid sensor wear duration.")
        }
        candidates = durations.map { UInt32($0) }
    }

    static func firmwareMinor(_ firmware: String) -> Int? {
        let version = SyaiPairingService.deviceVersion(fromFirmware: firmware)
        guard version.hasPrefix("V1.") else { return nil }
        return Int(version.dropFirst(3).prefix(while: { $0.isNumber }))
    }

    private static func matchesFirmware(_ firmware: String, cloud: String) -> Bool {
        let sensor = firmware.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = cloud.trimmingCharacters(in: .whitespacesAndNewlines)
        if sensor == record { return true }
        if sensor.contains("("), record.contains("(") {
            // A shortened cloud version may omit the variant after the comma.
            guard !sensor.contains(",") || !record.contains(",") else { return false }
            return sensor.split(separator: ",").first == record.split(separator: ",").first
        }
        return SyaiPairingService.deviceVersion(fromFirmware: sensor) == SyaiPairingService.deviceVersion(fromFirmware: record)
    }

    static func wearCandidates(rated: TimeInterval) -> [UInt32] {
        let ladder = (15...SyaiPairingService.extendedWearDays).reversed().map { $0 * day }
        let range = Double(validSeconds.lowerBound)...Double(validSeconds.upperBound)
        guard range.contains(rated) else { return ladder }
        let cloud = UInt32(rated)
        if ladder.contains(cloud) { return ladder }
        return cloud > SyaiPairingService.extendedWearDays * day ? [cloud] + ladder : ladder + [cloud]
    }

    struct Outcome {
        /// Nil if the sensor was already active. Keep the saved start in that case.
        let startedAt: Date?
        let duration: TimeInterval?
    }

    /// One attempt on a freshly authenticated connection. After a duration rejection,
    /// the factory settings are already on the sensor, but the session key changes.
    func attempt(
        on sensor: SyaiGATTTransport, sessionKey: Data, seconds: UInt32,
        prepareFactorySettings: Bool, beforeStart: (Date, TimeInterval?) async -> Void
    ) async throws -> Outcome {
        let state = try await SyaiActivationSequence.readCmdState(transport: sensor)
        if state == SyaiBLE.healthyCmdState {
            return Outcome(startedAt: nil, duration: await readWearDuration(on: sensor, sessionKey: sessionKey))
        }
        guard state < SyaiBLE.healthyCmdState else {
            throw SyaiPairingService.Failure.underlying("This sensor has ended.")
        }
        let command = try encrypt(Data(SyaiActivationFrame.cmdActivate), key: sessionKey)
        if prepareFactorySettings && writesCoefficients {
            let coefficients = SyaiActivationFrame.coefficientFrame(info.coefficients)
            try await sensor.write(coefficients, to: SyaiGATT.ctlDevice, withResponse: true)
        }
        let acknowledgedDuration = try await requestDuration(seconds, on: sensor, sessionKey: sessionKey)
        let rtc = SyaiActivationFrame.rtcPayload(epochSeconds: 0)
        try await sensor.write(rtc, to: SyaiGATT.currentTime, withResponse: true)
        try Task.checkCancellation()
        let startedAt = Date()
        await beforeStart(startedAt, acknowledgedDuration)
        try Task.checkCancellation()
        try await sensor.write(command, to: SyaiGATT.cmd, withResponse: true)
        for attempt in 0..<4 {
            try await Task.sleep(nanoseconds: attempt == 0 ? 1_000_000_000 : 1_500_000_000)
            let state = try await SyaiActivationSequence.readCmdState(transport: sensor)
            if state == SyaiBLE.healthyCmdState {
                let duration = await readWearDuration(on: sensor, sessionKey: sessionKey) ?? acknowledgedDuration
                return Outcome(startedAt: startedAt, duration: duration)
            }
            if state > SyaiBLE.healthyCmdState { break }
        }
        throw SyaiPairingService.Failure.underlying("The sensor did not confirm activation. Try pairing again.")
    }

    private func encrypt(_ payload: Data, key: Data) throws -> Data {
        try AESECB().encryptECB(SyaiActivationFrame.zeroPadToBlock(payload), key: key, padding: false)
    }

    private func requestDuration(_ seconds: UInt32, on sensor: SyaiGATTTransport, sessionKey: Data) async throws -> TimeInterval? {
        let duration = try encrypt(SyaiActivationFrame.activeDurationPayload(seconds: seconds), key: sessionKey)
        do {
            try await sensor.write(duration, to: SyaiGATT.activeDuration, withResponse: true)
            return Double(seconds)
        } catch SyaiBLEPeripheral.PeripheralError.characteristicNotFound {
            // Some firmware exposes only its factory wear time.
            return nil
        } catch SyaiBLEPeripheral.PeripheralError.writeRejected(Self.attValueNotAllowed, _) {
            throw DurationRejected.bySensor
        }
    }

    private func readWearDuration(on sensor: SyaiGATTTransport, sessionKey: Data) async -> TimeInterval? {
        guard let data = try? await sensor.read(SyaiGATT.activeDuration) else { return nil }
        let plain: Data
        if data.count == 16 {
            guard let decoded = try? AESECB().decryptECB(data, key: sessionKey, padding: false) else { return nil }
            plain = decoded
        } else {
            plain = data
        }
        guard plain.count >= 4 else { return nil }
        let seconds = plain.prefix(plain.count >= 8 ? 8 : 4).reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard let value = UInt32(exactly: seconds), Self.validSeconds.contains(value) else { return nil }
        return TimeInterval(value)
    }
}
