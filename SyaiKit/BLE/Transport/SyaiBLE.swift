//
//  SyaiBLE.swift
//  SyaiKit
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import CoreBluetooth
import Foundation

public final class SyaiBLE: @unchecked Sendable {
    private let logger = SyaiLogger(category: "SensorKit")
    private let central = SyaiBLECentral.shared
    private let frameParsing: SyaiFrameParsing
    private let overrideMAC: String?
    private let discoveryScanTimeout: TimeInterval
    private let scanTimeout: TimeInterval
    private let reconnectScanTimeout: TimeInterval
    private let aes = AESECB()

    public init(
        frameParsing: SyaiFrameParsing = SyaiV17FrameParsing(fallback: SyaiV16FrameParsing()),
        overrideMAC: String? = nil,
        discoveryScanTimeout: TimeInterval = 30,
        scanTimeout: TimeInterval = 20,
        reconnectScanTimeout: TimeInterval = 180
    ) {
        self.frameParsing = frameParsing
        self.overrideMAC = overrideMAC
        self.discoveryScanTimeout = discoveryScanTimeout
        self.scanTimeout = scanTimeout
        self.reconnectScanTimeout = reconnectScanTimeout
    }

    public func readMAC() async throws -> SyaiSensorIdentity {
        if let overrideMAC, !overrideMAC.isEmpty {
            return SyaiSensorIdentity(mac: overrideMAC.uppercased())
        }

        let found = try await central.discoverSensors(scanTimeout: discoveryScanTimeout)
        guard let strongest = found.first else {
            throw SyaiPairingService.Failure.bleNoSensorDiscovered
        }
        if found.count > 1 {
            logger.info(
                "multiple sensors in range; picking strongest \(SyaiRedact.mac(strongest.mac)) "
                    + "(rssi \(strongest.rssi)) of \(found.count)"
            )
        }
        return SyaiSensorIdentity(mac: strongest.mac)
    }

    public func discoverSensorCandidates() async throws -> [SyaiSensorCandidate] {
        if let overrideMAC, !overrideMAC.isEmpty {
            return [SyaiSensorCandidate(mac: overrideMAC.uppercased())]
        }

        return try await central.discoverSensors(scanTimeout: discoveryScanTimeout)
            .map { SyaiSensorCandidate(mac: $0.mac, rssi: $0.rssi) }
    }

    public func connectAndAuthenticate(
        identity: SyaiSensorIdentity,
        keyGroup: SyaiKeyGroup?,
        expectedPeripheralID: UUID?
    ) async throws -> SyaiSensorSession {
        guard let keyGroup else { throw SyaiPairingService.Failure.noKeyGroup }
        let s = try await connectAndAuth(
            mac: identity.mac,
            keyGroup: keyGroup,
            expectedPeripheralID: expectedPeripheralID,
            scanTimeout: reconnectScanTimeout
        )
        try refuseUnverifiedFirmware(s)
        return makeSession(s, keyGroup: keyGroup, cmdState: s.cmdState)
    }

    /// What a remote activation left behind. The link is closed afterwards:
    /// the server held the session key for it, so nothing can be read on it.
    public struct RemoteActivationOutcome: Sendable {
        public let peripheralID: UUID
        public let firmwareVersion: String
        /// False when the cmd gate found the sensor already activated and no
        /// activation frame was written.
        public let didActivate: Bool
        var needsPreparation = false
    }

    /// Activates a factory sensor the way the official app now does: the
    /// sensor's auth challenge (`authDev` + `authFlag`) is answered by the
    /// server through `authorize`, which also returns the encrypted activation
    /// frames for this connection. The phone never holds the key group or the
    /// session key here; the key group arrives with the bind afterwards, and
    /// streaming starts on a fresh, locally authenticated connection.
    public func activateRemotely(
        identity: SyaiSensorIdentity,
        prepareOnly: Bool = false,
        authorize: @Sendable (_ authDev: Data, _ authFlag: Data) async throws -> SyaiRemoteActivation
    ) async throws -> RemoteActivationOutcome {
        let peripheral = try await connect(mac: identity.mac, expectedPeripheralID: nil, scanTimeout: scanTimeout)
        defer { peripheral.disconnect() }

        let firmware = await readFirmware(peripheral)
        try refuseUnverifiedFirmware(peripheral: peripheral, firmwareVersion: firmware.version, parseVersion: firmware.parseVersion)

        let authDev: Data
        let authFlag: Data
        do {
            authDev = try await peripheral.read(SyaiGATT.authDev)
            authFlag = try await peripheral.read(SyaiGATT.authFlag)
        } catch {
            throw SyaiPairingService.Failure.droppedAfterConnect(error.localizedDescription)
        }
        logger.debug("remote auth: challenge read (authDev \(authDev.count) B, authFlag \(authFlag.count) B)")
        // An all-zero signature is not a real challenge yet; don't spend a server round-trip on it.
        guard authFlag.contains(where: { $0 != 0 }) else {
            throw SyaiPairingService.Failure.droppedAfterConnect("sensor presented an empty auth challenge")
        }

        let activation = try await authorize(authDev, authFlag)

        do {
            try await peripheral.write(activation.authHost, to: SyaiGATT.authHost, withResponse: true)
            try await peripheral.write(activation.authFlag, to: SyaiGATT.authFlag, withResponse: true)
        } catch {
            throw SyaiPairingService.Failure.droppedAfterConnect(error.localizedDescription)
        }
        logger.debug("remote auth: server answer written")

        if prepareOnly {
            let state = try await SyaiActivationSequence.readCmdState(transport: peripheral)
            guard state <= Self.healthyCmdState else { throw SyaiPairingService.Failure.underlying("This sensor has ended.") }
            if state < Self.healthyCmdState {
                guard Self.preparationMinor(firmware.version) != nil else {
                    throw SyaiPairingService.Failure.underlying("Extended wear is unavailable for this firmware.")
                }
            }
            return RemoteActivationOutcome(peripheralID: peripheral.peripheralID, firmwareVersion: firmware.version,
                                           didActivate: false, needsPreparation: state < Self.healthyCmdState)
        }

        var didActivate = false
        do {
            logger.info("activating sensor mac=\(SyaiRedact.mac(identity.mac)) fw=\"\(firmware.version)\"")
            try await SyaiActivationSequence.run(transport: peripheral, activation: activation)
            didActivate = true
            logger.info("activated sensor mac=\(SyaiRedact.mac(identity.mac))")
        } catch let SyaiActivationSequence.ActivationError.alreadyActive(state) {
            logger.info("sensor already activated (cmd-state \(state)); skipping writes mac=\(SyaiRedact.mac(identity.mac))")
        }
        return RemoteActivationOutcome(
            peripheralID: peripheral.peripheralID,
            firmwareVersion: firmware.version,
            didActivate: didActivate
        )
    }

    private static func preparationMinor(_ version: String) -> Int? {
        let version = SyaiPairingService.deviceVersion(fromFirmware: version)
        guard version.hasPrefix("V1.") else { return nil }
        return Int(version.dropFirst(3).prefix(while: { $0.isNumber }))
    }

    static func wearCandidates(rated: TimeInterval) -> [UInt32] {
        let day: UInt32 = 86400
        let cloud = (10 * 86400...45 * 86400).contains(rated) ? UInt32(rated) : 15 * day
        let days = (15...30).reversed().map { UInt32($0) * day }
        if days.contains(cloud) { return days }
        return cloud > 30 * day ? [cloud] + days : days + [cloud]
    }

    func activateExtended(_ pending: SyaiPendingBind, materials: SyaiProvisioning,
                          beforeStart: (TimeInterval) async -> Void) async throws -> TimeInterval? {
        let info = materials.deviceInfo
        let version = SyaiPairingService.deviceVersion(fromFirmware: pending.deviceVersion)
        guard version == SyaiPairingService.deviceVersion(fromFirmware: info.deviceVersion),
              let minor = Self.preparationMinor(version),
              (1...255).contains(info.coefficients.count),
              info.coefficients.allSatisfy({ Float($0).isFinite }),
              minor < 8 || (info.hasFactoryCalibration && info.k.isFinite && info.b.isFinite)
        else { throw SyaiPairingService.Failure.underlying("Missing factory settings for this firmware.") }

        let candidates = Self.wearCandidates(rated: info.activeDuration)
        for (index, seconds) in candidates.enumerated() {
            if index > 0 { try await Task.sleep(nanoseconds: SyaiPairingService.activationRetryDelayNanos) }
            try Task.checkCancellation()
            let link = try await connectAndAuth(mac: pending.mac, keyGroup: materials.keyGroup,
                                                expectedPeripheralID: pending.preparationPeripheral, scanTimeout: scanTimeout)
            let sensor = link.peripheral
            defer { sensor.disconnect() }
            guard sensor.peripheralID == pending.preparationPeripheral, link.firmwareVersion == pending.deviceVersion else {
                throw SyaiPairingService.Failure.underlying("The sensor or firmware changed during pairing.")
            }
            let state = try await SyaiActivationSequence.readCmdState(transport: sensor)
            if state == Self.healthyCmdState {
                // A previous attempt may have started the sensor.
                let data = try await sensor.read(SyaiGATT.activeDuration)
                let plain = data.count == 16 ? try aes.decryptECB(data, key: link.sessionKey, padding: false) : data
                guard plain.count >= 4 else { return nil }
                let value = plain.prefix(8).reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                return (864000...3888000).contains(value) ? Double(value) : nil
            }
            guard state < Self.healthyCmdState else { throw SyaiPairingService.Failure.underlying("This sensor has ended.") }
            do {
                try await SyaiActivationSequence.startExtended(
                    transport: sensor, info: info, minor: minor, sessionKey: link.sessionKey,
                    seconds: seconds, beforeStart: beforeStart
                )
            } catch SyaiActivationSequence.ActivationError.interrupted(at: .duration, _) where seconds != candidates.last {
                continue
            }
            for attempt in 0..<4 {
                try await Task.sleep(nanoseconds: attempt == 0 ? 1_000_000_000 : 1_500_000_000)
                let state = try await SyaiActivationSequence.readCmdState(transport: sensor)
                if state == Self.healthyCmdState { return Double(seconds) }
                if state > Self.healthyCmdState { break }
            }
            throw SyaiPairingService.Failure.underlying("The sensor did not confirm activation. Try pairing again.")
        }
        throw SyaiPairingService.Failure.underlying("The sensor refused the requested wear time.")
    }

    public func rawChannels(from frame: SyaiDecryptedFrame) throws -> SyaiGlucoseDecoder.RawChannels {
        try SyaiFrameParser.rawChannels(from: frame, using: frameParsing)
    }

    private struct AuthedLink {
        let peripheral: SyaiBLEPeripheral
        let sessionKey: Data
        let firmwareVersion: String
        let parseVersion: String
        /// The cmd characteristic's lifecycle state at connect, or nil if the read failed.
        let cmdState: Int?
    }

    // 0: starting, 1: self-test, 2: unactivated, 3: healthy, 4: faulty/obsolete
    static let healthyCmdState = 3

    private func connect(mac: String, expectedPeripheralID: UUID?, scanTimeout: TimeInterval) async throws -> SyaiBLEPeripheral {
        do {
            return try await central.scanAndConnect(
                mac: mac, expectedPeripheralID: expectedPeripheralID, scanTimeout: scanTimeout
            )
        } catch let SyaiBLECentral.BLEError.disconnected(reason) {
            throw SyaiPairingService.Failure.droppedAfterConnect(reason)
        }
    }

    private func readFirmware(_ peripheral: SyaiBLEPeripheral) async -> (version: String, parseVersion: String) {
        let versionData = (try? await peripheral.read(SyaiGATT.softVersion)) ?? Data()
        let versionStr = String(data: versionData, encoding: .utf8) ?? ""
        let parseVersion = SyaiFrameParser.parseVersion(forDeviceVersion: versionStr)
        if versionStr.contains("V1.8.") || versionStr.contains("V2.0.") {
            logger.info("firmware \"\(versionStr)\" is decoded as V1.7 per the vendor profile; first hardware sighting")
        }
        return (versionStr, parseVersion)
    }

    private func connectAndAuth(
        mac: String,
        keyGroup: SyaiKeyGroup,
        expectedPeripheralID: UUID?,
        scanTimeout: TimeInterval
    ) async throws -> AuthedLink {
        let peripheral = try await connect(mac: mac, expectedPeripheralID: expectedPeripheralID, scanTimeout: scanTimeout)

        let sessionKey: Data
        do {
            sessionKey = try await SyaiBLEAuthV2.authenticate(
                transport: peripheral, mac: mac, keyGroup: keyGroup
            )
        } catch {
            throw SyaiPairingService.Failure.droppedAfterConnect(error.localizedDescription)
        }

        let firmware = await readFirmware(peripheral)

        do {
            try await peripheral.write(
                SyaiActivationFrame.defaultBleIntervalFrame(),
                to: SyaiGATT.ctlDevice,
                withResponse: false
            )
            logger.debug("wrote BLE interval setting")
        } catch {
            logger.debug("BLE interval setting write failed: \(error.localizedDescription)")
        }

        let cmdState = (try? await peripheral.read(SyaiGATT.cmd)).flatMap(\.first).map(Int.init)
        if let cmdState, cmdState > Self.healthyCmdState {
            logger
                .error("sensor cmd-state \(cmdState) (> \(Self.healthyCmdState)): device state obsolete (sensor needs replacing)")
        }
        logger
            .info(
                "authenticated. mac=\(SyaiRedact.mac(mac)) fw=\"\(firmware.version)\" parseVersion=\(firmware.parseVersion) cmdState=\(cmdState.map(String.init) ?? "unread")"
            )
        return AuthedLink(
            peripheral: peripheral,
            sessionKey: sessionKey,
            firmwareVersion: firmware.version,
            parseVersion: firmware.parseVersion,
            cmdState: cmdState
        )
    }

    /// Drops the link to a sensor whose readings can't be decoded, before
    /// anything is written to it.
    private func refuseUnverifiedFirmware(_ link: AuthedLink) throws {
        try refuseUnverifiedFirmware(
            peripheral: link.peripheral, firmwareVersion: link.firmwareVersion, parseVersion: link.parseVersion
        )
    }

    private func refuseUnverifiedFirmware(peripheral: SyaiBLEPeripheral, firmwareVersion: String, parseVersion: String) throws {
        guard !SyaiFrameParser.isVerified(parseVersion: parseVersion) else { return }
        logger.error("refusing sensor: firmware \"\(firmwareVersion)\" has no verified glucose decode")
        peripheral.disconnect()
        throw SyaiPairingService.Failure.unsupportedFirmware(firmwareVersion)
    }

    private func makeSession(_ link: AuthedLink, keyGroup: SyaiKeyGroup, cmdState: Int?) -> SyaiSensorSession {
        SyaiSensorSession(
            transport: link.peripheral, keyGroup: keyGroup, sessionKey: link.sessionKey,
            parseVersion: link.parseVersion, aes: aes,
            reportedCmdState: cmdState
        )
    }
}
