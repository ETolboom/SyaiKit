//
//  SyaiPairingService.swift
//  SyaiKit
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import CoreBluetooth
import Foundation

public final class SyaiPairingService {
    public static let extendedWearDays: UInt32 = 30

    public enum Stage: Sendable, Equatable {
        case discoveringSensor
        case sensorFound(mac: String)
        case bleSearching
        case bleConnecting
        case handshaking
        case resolvingCalibration
        case binding
        case activating
    }

    public enum Failure: Error, CustomStringConvertible {
        case noKeyGroup
        case bleNoSensorDiscovered
        /// The sensor may be in a firmware-idle power state (no interaction for ~2h
        /// drops the BLE radio). The real kit should throw this once it can
        /// tell "no advertisement seen, possibly dormant" apart from a generic scan
        /// timeout.
        case sensorDormantNeedsNFC
        /// The BLE link dropped after a successful connect (mid-auth or mid-GATT),
        /// as opposed to never finding/connecting the sensor at all. A much stronger
        /// "it's right here" signal than a scan/connect miss, so callers (e.g.
        /// `scheduleReconnect`) retry this near-continuously instead of backing off.
        case droppedAfterConnect(String)
        /// The sensor's firmware produces readings SyaiKit can't decode. Raised
        /// before any activation write, so the sensor is left untouched.
        case unsupportedFirmware(String)
        /// The sensor is activated but its own coefficients/keys couldn't be
        /// fetched yet. Pairing resumes from the bind on the next attempt.
        case awaitingSensorRecord(String)
        /// The post-bind coefficients disagree with the ones the server gave
        /// before activation. Refused rather than guessing which set is real.
        case calibrationMismatch
        /// The account session was revoked server-side by a login elsewhere. Not
        /// retryable and not silently re-loginable; the user must sign in again.
        case accountLoggedOutElsewhere
        /// The server permanently refused this MAC (ended, already activated, or
        /// past shelf life). Retrying it can never succeed; callers should stop
        /// offering this sensor for pairing.
        case pairingRefused(code: String)
        case underlying(String)

        public var description: String {
            switch self {
            case .noKeyGroup:
                return String(localized: "Missing the sensor key group. Please try again.")
            case .bleNoSensorDiscovered:
                return String(localized: "Couldn't find the sensor over Bluetooth. Make sure it's active and nearby.")
            case .sensorDormantNeedsNFC:
                return String(localized: "Sensor is out of range or not advertising. Keep it nearby; \(Bundle.main.syaiHostAppName) will keep trying.")
            case .droppedAfterConnect:
                return String(localized: "Lost the connection, reconnecting…")
            case let .unsupportedFirmware(version):
                return String(localized: "This sensor's firmware (\(version)) isn't supported yet. It hasn't been activated, so it can still be used with the official Syai app.")
            case let .awaitingSensorRecord(detail):
                return String(localized: "The sensor is activated, but Syai hasn't provided its calibration yet (\(detail)). Try again; pairing will pick up where it left off.")
            case .calibrationMismatch:
                return String(localized: "Syai returned two different calibrations for this sensor, so \(Bundle.main.syaiHostAppName) won't use it. Please report this with your logs.")
            case .accountLoggedOutElsewhere:
                return String(localized: "Your Syai account was signed in on another device, which ended this session. Sign in again to continue.")
            case let .pairingRefused(code):
                return SyaiServerCalibrationProvider.ServerError.describeBusiness(code: code)
            case let .underlying(m):
                return m
            }
        }
    }

    public struct AttachOutcome: Sendable {
        public let mac: String
        public let peripheralID: UUID
        public let monitor: SyaiSensorMonitor
        public let deviceInfo: DeviceInfo
        public let keyGroup: SyaiKeyGroup
        public let activatedAt: Date?
        public let methodBlob: String?
        let extensionSkipped: Bool
    }

    private let logger = SyaiLogger(category: "PairingService")

    private let sensorKit: SyaiBLE
    private let calibrationProvider: CalibrationProvider

    /// Account-backed binder and bound-sensor lookup. Required on the
    /// `activate` path (the bind is what hands out the sensor's keys), unused
    /// by `reconnect`.
    private let binder: SyaiServerDeviceBinder?
    private let boundSensorLookup: SyaiBoundSensorLookup?

    public init(
        sensorKit: SyaiBLE,
        calibrationProvider: CalibrationProvider,
        binder: SyaiServerDeviceBinder? = nil,
        boundSensorLookup: SyaiBoundSensorLookup? = nil
    ) {
        self.sensorKit = sensorKit
        self.calibrationProvider = calibrationProvider
        self.binder = binder
        self.boundSensorLookup = boundSensorLookup
    }

    /// Reconnect an already-persisted sensor: no server round-trip, the mac +
    /// keyGroup + device record all come from the persisted `SyaiSensorRecord`.
    public func reconnect(
        mac: String,
        keyGroup: SyaiKeyGroup,
        deviceInfo: DeviceInfo,
        expectedPeripheralID: UUID?,
        onStage: @Sendable @escaping (Stage) -> Void = { _ in }
    ) async throws -> AttachOutcome {
        let identity = SyaiSensorIdentity(mac: mac)
        let session = try await connect(
            identity: identity, keyGroup: keyGroup, expectedPeripheralID: expectedPeripheralID, onStage: onStage
        )
        return makeOutcome(mac: identity.mac, session: session, deviceInfo: deviceInfo, activatedAt: nil)
    }

    /// Discover a sensor (or use `preselectedIdentity`), validate it with
    /// the server, activate it, bind its record and connect for readings.
    ///
    /// With `shouldExtendSensor`, a fresh sensor first authenticates without
    /// starting. A preparation bind supplies the keys for a local start with
    /// a custom duration. Already active sensors keep their existing duration.
    ///
    /// `onActivated` persists checkpoints, including preparation, a possible
    /// start with a lost reply and the confirmed start. On retry, `pendingBind`
    /// resumes preparation (or factory activation if extension was deselected)
    /// or skips to binding when the start is already recorded.
    public func activate(
        preselectedIdentity: SyaiSensorIdentity? = nil,
        shouldExtendSensor: Bool = false,
        pendingBind: (@Sendable(String) -> SyaiPendingBind?)? = nil,
        onActivated: (@Sendable(SyaiPendingBind) async -> Void)? = nil,
        onStage: @Sendable @escaping (Stage) -> Void = { _ in }
    ) async throws -> AttachOutcome {
        logger.info("pairing start app=\(SyaiDiagnostics.appVersionStamp) verbose=\(SyaiDiagnostics.verboseBLELogging)")
        var pairMAC: String?
        var pairSucceeded = false
        defer {
            if pairSucceeded {
                logger.info("pairing end result=success mac=\(SyaiRedact.mac(pairMAC))")
            } else {
                logger.error("pairing end result=failed mac=\(SyaiRedact.mac(pairMAC))")
            }
        }

        guard let binder else { throw Failure.underlying("Log in to Syai first.") }

        // A picker-selected identity skips BLE discovery.
        let identity = try await resolveIdentity(knownIdentity: preselectedIdentity, onStage: onStage)
        pairMAC = identity.mac

        var pending: SyaiPendingBind
        var expectedCoefficients: [Double]?
        var activationPeripheralID: UUID?
        let provider = calibrationProvider
        let resumed = pendingBind?(identity.mac)
        if let resumed {
            logger.info("resuming pairing for \(SyaiRedact.mac(identity.mac))")
            if resumed.preparationPeripheral != nil, !shouldExtendSensor {
                onStage(.activating)
                activationPeripheralID = resumed.preparationPeripheral
                pending = try await Self.resumeWithFactoryDuration(resumed, onActivated: onActivated) { beforeStart in
                    _ = try await self.sensorKit.activateRemotely(identity: identity, resuming: resumed, beforeStart: beforeStart) { authDev, authFlag in
                        try await provider.authorizeActivation(mac: identity.mac, authDev: authDev, authFlag: authFlag)
                    }
                }
            } else {
                pending = resumed
            }
        } else {
            onStage(.resolvingCalibration)
            let validation: SyaiSensorValidation
            do {
                validation = try await calibrationProvider.validate(mac: identity.mac)
            } catch let error as SyaiEnvelopedClient.TransportError where error.isAccountLoggedInElsewhere {
                throw Failure.accountLoggedOutElsewhere
            } catch let error as SyaiServerCalibrationProvider.ServerError {
                if case let .business(code) = error, Self.isPermanentPairingRefusal(code) {
                    throw Failure.pairingRefused(code: code)
                }
                throw Failure.underlying("Could not check this sensor with Syai: \(error.localizedDescription)")
            } catch {
                // Prefer the error's own description: `localizedDescription` on a Swift
                // error without LocalizedError is the generic "The operation couldn't
                // be completed.", which is all a user would see.
                let detail = (error as? CustomStringConvertible)?.description ?? error.localizedDescription
                throw Failure.underlying("Could not check this sensor with Syai: \(detail)")
            }
            expectedCoefficients = validation.coefficients
            let warmup = validation.preheatDuration ?? 0
            logger.info("Validation warmup: \(warmup)s")

            onStage(.bleSearching)
            onStage(.handshaking)
            onStage(.activating)
            var activateAttemptedAt: Date?
            var attempt = 0
            var outcome: SyaiBLE.RemoteActivationOutcome?
            while outcome == nil {
                attempt += 1
                do {
                    outcome = try await sensorKit.activateRemotely(identity: identity, prepareOnly: shouldExtendSensor) { authDev, authFlag in
                        try await provider.authorizeActivation(mac: identity.mac, authDev: authDev, authFlag: authFlag)
                    }
                } catch {
                    if let transport = error as? SyaiEnvelopedClient.TransportError, transport.isAccountLoggedInElsewhere {
                        throw Failure.accountLoggedOutElsewhere
                    }
                    if case SyaiActivationSequence.ActivationError.interrupted(at: .activate, _) = error, activateAttemptedAt == nil {
                        // The activate command may have landed; the cmd gate on the next attempt tells.
                        let attempted = Date()
                        activateAttemptedAt = attempted
                        await onActivated?(SyaiPendingBind(
                            mac: identity.mac, deviceVersion: validation.deviceVersion, activatedAt: attempted,
                            preheatDuration: warmup
                        ))
                    }
                    guard Self.isRetryableActivationFailure(error), attempt < Self.maxActivationAttempts else {
                        if let failure = error as? Failure { throw failure }
                        throw Failure.underlying("Activation failed: \(error.localizedDescription)")
                    }
                    logger.warning("activation attempt \(attempt) failed (\(error)); reconnecting for attempt \(attempt + 1)")
                    try await Task.sleep(nanoseconds: Self.activationRetryDelayNanos)
                }
            }
            guard let outcome else { throw Failure.underlying("Activation failed.") }
            let alreadyActive = !outcome.didActivate && !outcome.needsPreparation && activateAttemptedAt == nil
            if alreadyActive {
                logger.warning("sensor was already activated before this attempt; binding with the current time as its start")
            }
            activationPeripheralID = outcome.peripheralID
            let deviceVersion = validation.deviceVersion.isEmpty
                ? Self.deviceVersion(fromFirmware: outcome.firmwareVersion)
                : validation.deviceVersion
            // Started on this attempt → now; already active after an interrupted
            // activate write on an earlier attempt → that write's time.
            let activatedAt = outcome.didActivate ? Date() : (activateAttemptedAt ?? Date())
            pending = SyaiPendingBind(mac: identity.mac,
                                      deviceVersion: outcome.needsPreparation ? outcome.firmwareVersion : deviceVersion,
                                      activatedAt: activatedAt,
                                      preparationPeripheral: outcome.needsPreparation ? outcome.peripheralID : nil,
                                      preheatDuration: alreadyActive ? nil : warmup)
            await onActivated?(pending)
        }

        let extensionSkipped = shouldExtendSensor && pending.preparationPeripheral == nil && pending.acceptedDuration == nil
        if let peripheral = pending.preparationPeripheral {
            onStage(.activating)
            let materials = try await Self.preparationMaterials(for: identity.mac) {
                guard resumed != nil else { return nil }
                return try await self.boundSensorLookup?.boundSensor()
            } bind: {
                try await binder.bindForPreparation(mac: identity.mac, firmware: pending.deviceVersion)
            }
            if let expectedCoefficients, !Self.coefficientsMatch(expectedCoefficients, materials.deviceInfo.coefficients) {
                throw Failure.calibrationMismatch
            }
            expectedCoefficients = materials.deviceInfo.coefficients
            let preparationWarmup = materials.deviceInfo.preheatDuration
            logger.info("Preparation warmup: \(preparationWarmup)s")
            if pending.keepLongerWarmup(preparationWarmup) {
                await onActivated?(pending)
            }
            let preparation = pending
            let outcome = try await sensorKit.activateExtended(preparation, materials: materials) { startedAt, seconds in
                await onActivated?(SyaiPendingBind(
                    mac: preparation.mac, deviceVersion: preparation.deviceVersion, activatedAt: startedAt,
                    preparationPeripheral: peripheral, acceptedDuration: seconds, preheatDuration: preparation.preheatDuration
                ))
            }
            activationPeripheralID = peripheral
            pending = SyaiPendingBind(
                mac: identity.mac, deviceVersion: Self.deviceVersion(fromFirmware: preparation.deviceVersion),
                activatedAt: outcome.startedAt ?? preparation.activatedAt,
                acceptedDuration: outcome.duration ?? preparation.acceptedDuration,
                preheatDuration: preparation.preheatDuration
            )
            await onActivated?(pending)
        }

        onStage(.binding)
        let (provisioning, methodBlob) = try await bindAndProvision(
            pending, binder: binder, expectedCoefficients: expectedCoefficients
        )

        var deviceInfo = provisioning.deviceInfo
        pending.applyWarmup(to: &deviceInfo, logger: logger)
        if pending.keepLongerWarmup(provisioning.deviceInfo.preheatDuration) {
            await onActivated?(pending)
        }
        let session = try await connect(
            identity: identity, keyGroup: provisioning.keyGroup,
            expectedPeripheralID: activationPeripheralID, onStage: onStage
        )

        if let duration = pending.acceptedDuration { deviceInfo.activeDuration = duration }
        pairSucceeded = true
        return makeOutcome(
            mac: identity.mac,
            session: session,
            deviceInfo: deviceInfo,
            activatedAt: pending.activatedAt,
            methodBlob: methodBlob,
            extensionSkipped: extensionSkipped
        )
    }

    static func preparationMaterials(
        for mac: String,
        lookup: () async throws -> SyaiBoundSensor?,
        bind: () async throws -> SyaiProvisioning
    ) async throws -> SyaiProvisioning {
        do {
            if let bound = try await lookup(), bound.mac.caseInsensitiveCompare(mac) == .orderedSame {
                return SyaiProvisioning(deviceInfo: bound.deviceInfo, keyGroup: bound.keyGroup)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw error
        } catch SyaiEnvelopedClient.TransportError.accountLockedOutElsewhere {
            throw Failure.accountLoggedOutElsewhere
        } catch let error as SyaiEnvelopedClient.TransportError where error.isAccountLoggedInElsewhere {
            throw Failure.accountLoggedOutElsewhere
        } catch let SyaiServerCalibrationProvider.ServerError.invalidMethod(message) {
            throw Failure.awaitingSensorRecord(message)
        } catch {
            // The preparation bind can also supply the sensor record.
        }
        try Task.checkCancellation()
        return try await bind()
    }

    static func resumeWithFactoryDuration(
        _ preparation: SyaiPendingBind,
        onActivated: (@Sendable(SyaiPendingBind) async -> Void)?,
        activate: (_ beforeStart: () async -> Void) async throws -> Void
    ) async throws -> SyaiPendingBind {
        var pending = preparation
        try await activate {
            // Keep the checkpoint in case the start reply is lost.
            pending = SyaiPendingBind(mac: preparation.mac, deviceVersion: preparation.deviceVersion,
                                      activatedAt: Date(), preparationPeripheral: preparation.preparationPeripheral,
                                      preheatDuration: preparation.preheatDuration)
            await onActivated?(pending)
        }
        let started = SyaiPendingBind(mac: pending.mac, deviceVersion: deviceVersion(fromFirmware: pending.deviceVersion),
                                      activatedAt: pending.activatedAt, acceptedDuration: pending.acceptedDuration,
                                      preheatDuration: pending.preheatDuration)
        await onActivated?(started)
        return started
    }

    /// Binds the activated sensor and resolves its own record: the bind
    /// response first, then the bound-sensor lookup. A failed bind is not
    /// fatal by itself, since the sensor may already be bound from an earlier
    /// attempt; only ending up with no record is.
    private func bindAndProvision(
        _ pending: SyaiPendingBind,
        binder: SyaiServerDeviceBinder,
        expectedCoefficients: [Double]?
    ) async throws -> (SyaiProvisioning, String?) {
        let mac = pending.mac
        await Self.attemptMarkDeviceStatus(binder: binder, mac: mac, inProgress: true)
        defer {
            Task { await Self.attemptMarkDeviceStatus(binder: binder, mac: mac, inProgress: false) }
        }

        var bindResult: SyaiBindResult?
        var lastProblem = "no bind response"
        do {
            let result = try await binder.bind(
                mac: mac, deviceVersion: pending.deviceVersion, activatedAt: pending.activatedAt
            )
            logger.info("registering sensor: \(result.code)")
            bindResult = result
            lastProblem = "bind answered \(result.code)"
        } catch {
            logger.warning("registering sensor failed: \(error.localizedDescription)")
            lastProblem = error.localizedDescription
        }

        var provisioning: SyaiProvisioning?
        if let bindResult, bindResult.isSuccess {
            do {
                provisioning = try binder.provisioning(from: bindResult, mac: mac)
            } catch let SyaiServerCalibrationProvider.ServerError.invalidMethod(message) {
                throw Failure.awaitingSensorRecord(message)
            } catch {
                logger.warning("bind response has no usable sensor record: \(error)")
                lastProblem = "\(error)"
            }
        }
        if provisioning == nil, let boundSensorLookup {
            do {
                if let bound = try await boundSensorLookup.boundSensor(),
                   bound.mac.uppercased() == mac.uppercased()
                {
                    logger.info("sensor record resolved from the bound-sensor lookup")
                    provisioning = SyaiProvisioning(deviceInfo: bound.deviceInfo, keyGroup: bound.keyGroup)
                } else {
                    lastProblem = "the account has no record of this sensor yet"
                }
            } catch {
                logger.warning("bound-sensor lookup failed: \(error.localizedDescription)")
                lastProblem = error.localizedDescription
            }
        }
        guard let provisioning else { throw Failure.awaitingSensorRecord(lastProblem) }

        if let expectedCoefficients,
           !Self.coefficientsMatch(expectedCoefficients, provisioning.deviceInfo.coefficients)
        {
            logger.error("post-bind coefficients differ from the pre-activation set; refusing the sensor")
            throw Failure.calibrationMismatch
        }
        return (provisioning, bindResult?.methodBlob)
    }

    /// Activation attempts per pairing. Each one is a fresh connection with a
    /// fresh server answer, since the frames are only valid for the link they
    /// were made for.
    static let maxActivationAttempts = 3
    static let activationRetryDelayNanos: UInt64 = 2_000_000_000

    /// Server refusals that can never succeed for this MAC: an ended,
    /// already-activated, or shelf-life-expired sensor stays unpairable forever.
    static func isPermanentPairingRefusal(_ code: String) -> Bool {
        code == "AppDevice_EndUsing" || code == "AppDevice_AlreadyUsed" || code == "AppDevice_OutOfProduceTime"
    }

    /// A dropped link or an interrupted write is worth another connection; the
    /// cmd-state gate keeps a retry from re-activating a sensor that got there.
    /// Server refusals, missing frames and unsupported firmware are final.
    static func isRetryableActivationFailure(_ error: Error) -> Bool {
        switch error {
        case Failure.droppedAfterConnect: return true
        case SyaiActivationSequence.ActivationError.interrupted: return true
        default: return false
        }
    }

    static func coefficientsMatch(_ a: [Double], _ b: [Double]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).allSatisfy { abs($0 - $1) <= 1e-9 * max(1, abs($0), abs($1)) }
    }

    /// The server-style firmware version (`V1.7.SH22601.3`) out of the BLE
    /// version string (`E2.0.3(V1.7.SH22601.3),STDRD`), for a bind whose
    /// validate answer didn't carry one.
    static func deviceVersion(fromFirmware firmware: String) -> String {
        guard let open = firmware.firstIndex(of: "("),
              let close = firmware[open...].firstIndex(of: ")"),
              firmware.index(after: open) < close
        else { return firmware.trimmingCharacters(in: .whitespaces) }
        return String(firmware[firmware.index(after: open) ..< close])
    }

    private func resolveIdentity(
        knownIdentity: SyaiSensorIdentity?,
        onStage: @Sendable @escaping (Stage) -> Void
    ) async throws -> SyaiSensorIdentity {
        if let knownIdentity { return knownIdentity }
        onStage(.discoveringSensor)
        let identity: SyaiSensorIdentity
        do {
            identity = try await sensorKit.readMAC()
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.underlying("Sensor discovery failed: \(error.localizedDescription)")
        }
        guard !identity.mac.isEmpty else { throw Failure.bleNoSensorDiscovered }
        logger.info("discovered sensor \(SyaiRedact.mac(identity.mac))")
        onStage(.sensorFound(mac: identity.mac))
        return identity
    }

    private func connect(
        identity: SyaiSensorIdentity,
        keyGroup: SyaiKeyGroup?,
        expectedPeripheralID: UUID?,
        onStage: @Sendable @escaping (Stage) -> Void
    ) async throws -> SyaiSensorSession {
        onStage(.bleSearching)
        onStage(.bleConnecting)
        onStage(.handshaking)
        do {
            return try await sensorKit.connectAndAuthenticate(
                identity: identity, keyGroup: keyGroup, expectedPeripheralID: expectedPeripheralID
            )
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.underlying("BLE connect/auth failed: \(error.localizedDescription)")
        }
    }

    private func makeOutcome(
        mac: String, session: SyaiSensorSession, deviceInfo: DeviceInfo, activatedAt: Date?,
        methodBlob: String? = nil, extensionSkipped: Bool = false
    ) -> AttachOutcome {
        let monitor = SyaiSensorMonitor.make(session: session, sensorKit: sensorKit, calibration: deviceInfo.calibration)
        return AttachOutcome(
            mac: mac,
            peripheralID: session.peripheralID,
            monitor: monitor,
            deviceInfo: deviceInfo,
            keyGroup: session.keyGroup,
            activatedAt: activatedAt,
            methodBlob: methodBlob,
            extensionSkipped: extensionSkipped
        )
    }

    private static func attemptMarkDeviceStatus(binder: SyaiServerDeviceBinder, mac: String, inProgress: Bool) async {
        do {
            try await binder.markDeviceStatus(mac: mac, inProgress: inProgress)
        } catch {
            SyaiLogger(category: "PairingService").debug(
                "could not send markDeviceStatus(\(inProgress)): \(error.localizedDescription)"
            )
        }
    }
}
