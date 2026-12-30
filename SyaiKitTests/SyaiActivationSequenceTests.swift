//
//  SyaiActivationSequenceTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import CoreBluetooth
@testable import SyaiKit
import XCTest

/// Pins the activation write **set and order**. The server builds and encrypts
/// the frames (`cgmAuth/verify`); this side writes them verbatim, in order:
///
///     coefficient (ctlDevice) → duration (activeDuration) → RTC(0) → activate (cmd)
///
/// Activation is a one-shot, irreversible operation on real hardware: a wrong
/// write set can only be observed on the actual sensor, so it is locked down here.
final class SyaiActivationSequenceTests: XCTestCase {
    /// Records every GATT op in order. `cmdStateOnRead` drives the `readCmd` freshness
    /// gate (`state >= 3` ⇒ already activated); `cmdReadPayload` overrides it with raw
    /// bytes so the "only the first byte counts" rule can be exercised.
    final class RecordingTransport: SyaiGATTTransport {
        struct Write { let characteristic: CBUUID
            let data: Data
            let withResponse: Bool }

        let peripheralID = UUID()
        var writes: [Write] = []
        var reads: [CBUUID] = []
        var cmdStateOnRead: Int = 0
        var cmdReadPayload: Data?
        var wearReadback: Data?
        var readError: Error?
        var writeError: Error?
        var activateOnCommand = false
        /// Fail the write to this characteristic, as a dropped link would.
        var failWriteTo: CBUUID?

        func read(_ characteristic: CBUUID) async throws -> Data {
            reads.append(characteristic)
            if let readError { throw readError }
            if characteristic == SyaiGATT.activeDuration {
                guard let wearReadback else { throw SyaiBLEPeripheral.PeripheralError.characteristicNotFound(characteristic) }
                return wearReadback
            }
            return cmdReadPayload ?? Data([UInt8(cmdStateOnRead & 0xFF)])
        }

        func write(_ data: Data, to characteristic: CBUUID, withResponse: Bool) async throws {
            struct LinkDropped: Error {}
            if characteristic == failWriteTo { throw writeError ?? LinkDropped() }
            if activateOnCommand && characteristic == SyaiGATT.cmd { cmdStateOnRead = 3 }
            writes.append(Write(characteristic: characteristic, data: data, withResponse: withResponse))
        }

        func notifications(for _: CBUUID) -> AsyncStream<Data> {
            AsyncStream { $0.finish() }
        }

        func disconnect() {}
    }

    /// Distinct, recognisable stand-ins for the server's encrypted frames.
    private let coefficientFrame = Data([0xC0, 0xEF, 0x01])
    private let durationFrame = Data([0xD0, 0x02])
    private let activateFrame = Data([0xAC, 0x03])

    private func activation(
        coefficient: Data? = Data([0xC0, 0xEF, 0x01]),
        duration: Data? = Data([0xD0, 0x02]),
        activate: Data? = Data([0xAC, 0x03])
    ) -> SyaiRemoteActivation {
        SyaiRemoteActivation(
            authHost: Data([0xA1]), authFlag: Data([0xF1]),
            coefficientFrame: coefficient, durationFrame: duration, activateFrame: activate
        )
    }

    private actor Checkpoints {
        var saved: [SyaiPendingBind] = []
        func append(_ pending: SyaiPendingBind) { saved.append(pending) }
    }

    func testFactoryFallbackKeepsPreparationUntilStart() async throws {
        let sensor = RecordingTransport()
        let saved = Checkpoints()
        let original = SyaiPendingBind(mac: "TEST", deviceVersion: "V1.7", activatedAt: .distantPast,
                                       preparationPeripheral: sensor.peripheralID, acceptedDuration: 2592000,
                                       preheatDuration: 1800)
        sensor.failWriteTo = SyaiGATT.activeDuration
        func resume(_ pending: SyaiPendingBind) async throws -> SyaiPendingBind {
            try await SyaiPairingService.resumeWithFactoryDuration(pending, onActivated: { await saved.append($0) }) { beforeStart in
                try await SyaiActivationSequence.run(transport: sensor, activation: self.activation(), beforeStart: beforeStart)
            }
        }
        do {
            _ = try await resume(original)
            XCTFail("Expected duration failure")
        } catch SyaiActivationSequence.ActivationError.interrupted(at: .duration, _) {}
        let beforeStart = await saved.saved
        XCTAssertTrue(beforeStart.isEmpty)

        sensor.failWriteTo = SyaiGATT.cmd
        do {
            _ = try await resume(original)
            XCTFail("Expected start failure")
        } catch SyaiActivationSequence.ActivationError.interrupted(at: .activate, _) {}
        let afterStart = await saved.saved
        let attempted = try XCTUnwrap(afterStart.last)
        XCTAssertEqual(attempted.preparationPeripheral, sensor.peripheralID)
        XCTAssertGreaterThan(attempted.activatedAt, original.activatedAt)
        XCTAssertNil(attempted.acceptedDuration)
        XCTAssertEqual(attempted.preheatDuration, 1800)

        sensor.failWriteTo = nil
        let started = try await resume(attempted)
        XCTAssertNil(started.preparationPeripheral)
        XCTAssertNil(started.acceptedDuration)
        XCTAssertEqual(started.preheatDuration, 1800)
        XCTAssertEqual(sensor.writes.last?.data, activateFrame)
        XCTAssertEqual(sensor.writes.last { $0.characteristic == SyaiGATT.activeDuration }?.data, durationFrame)
    }

    func testFactoryFallbackPreservesStartWhenAlreadyActive() async throws {
        let original = SyaiPendingBind(mac: "TEST", deviceVersion: "E2(V1.7)", activatedAt: .distantPast,
                                       preparationPeripheral: UUID(), acceptedDuration: 2592000)
        let saved = Checkpoints()
        let started = try await SyaiPairingService.resumeWithFactoryDuration(original, onActivated: { await saved.append($0) }) { _ in }
        XCTAssertEqual(started.activatedAt, original.activatedAt)
        XCTAssertEqual(started.acceptedDuration, original.acceptedDuration)
        XCTAssertNil(started.preparationPeripheral)
        let checkpoints = await saved.saved
        XCTAssertEqual(checkpoints, [started])
    }

    func testExtendedWearCandidates() {
        let day: UInt32 = 86400
        let days = (15...30).reversed().map { UInt32($0) * day }
        XCTAssertEqual(SyaiExtendedActivation.wearCandidates(rated: 15 * 86400), days)
        XCTAssertEqual(SyaiExtendedActivation.wearCandidates(rated: 14 * 86400), days + [14 * day])
        XCTAssertEqual(SyaiExtendedActivation.wearCandidates(rated: 35 * 86400), [35 * day] + days)
        XCTAssertEqual(SyaiExtendedActivation.wearCandidates(rated: .nan), days)
    }

    func testExtendedActivationWritesWearTimeInSeconds() async throws {
        let sensor = RecordingTransport()
        sensor.activateOnCommand = true
        let activation = try extendedActivation()
        let key = Data(repeating: 1, count: 16)
        var checkpoint: Date?
        let accepted = try await activation.attempt(
            on: sensor, sessionKey: key, seconds: 2592000, prepareFactorySettings: true
        ) { startedAt, duration in
            checkpoint = startedAt
            XCTAssertEqual(duration, 2592000)
            XCTAssertFalse(sensor.writes.contains { $0.characteristic == SyaiGATT.cmd })
        }
        XCTAssertNotNil(checkpoint)
        XCTAssertEqual(accepted.startedAt, checkpoint)
        XCTAssertEqual(accepted.duration, 2592000)
        XCTAssertEqual(sensor.writes.map(\.characteristic), [
            SyaiGATT.ctlDevice, SyaiGATT.activeDuration, SyaiGATT.currentTime, SyaiGATT.cmd
        ])
        XCTAssertEqual(sensor.writes[2].data, Data([0, 0, 0, 0]))
        let duration = try AESECB().decryptECB(sensor.writes[1].data, key: key, padding: false)
        XCTAssertEqual(duration, Data([0x00, 0x8d, 0x27]) + Data(repeating: 0, count: 13))
    }

    private func extendedActivation(firmware: String = "V1.7") throws -> SyaiExtendedActivation {
        let info = DeviceInfo(mac: "TEST", serialNo: "", batchNo: "", deviceType: "", deviceVersion: firmware,
                              coefficients: [1], k: 1, b: 0, produceTime: Date(), activeDuration: 1209600, preheatDuration: 0)
        return try SyaiExtendedActivation(firmware: info.deviceVersion, info: info)
    }

    func testExtendedActivationSkipsCoefficientWriteForV15() async throws {
        let sensor = RecordingTransport()
        sensor.activateOnCommand = true
        let activation = try extendedActivation(firmware: "E1.0.0(V1.5.SH2446.1)")
        let accepted = try await activation.attempt(
            on: sensor, sessionKey: Data(repeating: 1, count: 16), seconds: 2592000,
            prepareFactorySettings: true
        ) { _, duration in XCTAssertEqual(duration, 2592000) }
        XCTAssertEqual(accepted.duration, 2592000)
        XCTAssertEqual(sensor.writes.map(\.characteristic), [
            SyaiGATT.activeDuration, SyaiGATT.currentTime, SyaiGATT.cmd
        ])
    }

    func testV18StartsWithoutFactoryKB() async throws {
        let sensor = RecordingTransport()
        sensor.activateOnCommand = true
        let activation = try extendedActivation(firmware: "V1.8.SH2616")
        _ = try await activation.attempt(on: sensor, sessionKey: Data(repeating: 1, count: 16),
                                         seconds: 2592000, prepareFactorySettings: true) { _, _ in }
        XCTAssertFalse(sensor.writes.contains { $0.characteristic == SyaiGATT.ctlDevice && $0.data.first == SyaiActivationFrame.opCalibration })
        XCTAssertEqual(sensor.writes.last?.characteristic, SyaiGATT.cmd)
    }

    func testFactorySettingsMustMatchTheFirmwareVariant() {
        let version = "E1.2.6(V1.7.SH2616.1)"
        let firmware = version + ",STDRD"
        for cloud in [firmware, version, "V1.7.SH2616.1", version + ",OTHER"] {
            let info = DeviceInfo(mac: "TEST", serialNo: "", batchNo: "", deviceType: "", deviceVersion: cloud,
                                  coefficients: [1], k: 1, b: 0, produceTime: Date(), activeDuration: 1209600, preheatDuration: 0)
            if cloud.hasSuffix(",OTHER") {
                XCTAssertThrowsError(try SyaiExtendedActivation(firmware: firmware, info: info))
            } else {
                XCTAssertNoThrow(try SyaiExtendedActivation(firmware: firmware, info: info))
            }
        }
    }

    func testResumedActiveSensorUsesReadbackWithoutWrites() async throws {
        let sensor = RecordingTransport()
        sensor.cmdStateOnRead = 3
        let activation = try extendedActivation()
        let seconds: UInt32 = 27 * 86_400
        let plain = SyaiActivationFrame.activeDurationPayload(seconds: seconds)
        let key = Data(repeating: 1, count: 16)
        let encrypted = try AESECB().encryptECB(SyaiActivationFrame.zeroPadToBlock(plain), key: key, padding: false)
        for (readback, expected) in [(plain, Double(seconds)), (encrypted, Double(seconds)), (nil, nil), (Data([0]), nil)] {
            sensor.wearReadback = readback
            let result = try await activation.attempt(on: sensor, sessionKey: key, seconds: 2592000,
                                                      prepareFactorySettings: true) { _, _ in XCTFail("already started") }
            XCTAssertNil(result.startedAt)
            XCTAssertEqual(result.duration, expected)
        }
        XCTAssertTrue(sensor.writes.isEmpty)
    }

    func testWritePermissionAndAuthenticationErrorsDoNotTriggerDurationRetries() {
        for code in [CBATTError.Code.writeNotPermitted, .insufficientAuthentication, .insufficientEncryption,
                     .insufficientAuthorization, .invalidAttributeValueLength] {
            let error = NSError(domain: CBATTErrorDomain, code: code.rawValue)
            guard case .writeFailed = SyaiBLEPeripheral.PeripheralError.writeError(error) else {
                return XCTFail("Unexpected duration retry for ATT error \(code)")
            }
        }
    }

    func testGenericAndUnknownATTFailuresDoNotTriggerDurationRetries() async throws {
        let activation = try extendedActivation()
        for code in [0x0E, 0x80] {
            let sensor = RecordingTransport()
            sensor.failWriteTo = SyaiGATT.activeDuration
            sensor.writeError = SyaiBLEPeripheral.PeripheralError.writeError(NSError(domain: CBATTErrorDomain, code: code))
            do {
                _ = try await activation.attempt(on: sensor, sessionKey: Data(repeating: 1, count: 16),
                                                 seconds: 2592000, prepareFactorySettings: true) { _, _ in XCTFail("Unexpected start") }
                XCTFail("Expected ATT write failure")
            } catch let SyaiBLEPeripheral.PeripheralError.writeRejected(received, _) {
                XCTAssertEqual(received, code)
            }
            XCTAssertEqual(sensor.writes.map(\.characteristic), [SyaiGATT.ctlDevice])
        }
    }

    func testDurationRetrySkipsFactoryWritesAndUsesNewKey() async throws {
        let activation = try extendedActivation()
        let first = RecordingTransport()
        first.failWriteTo = SyaiGATT.activeDuration
        first.writeError = SyaiBLEPeripheral.PeripheralError.writeError(NSError(domain: CBATTErrorDomain, code: 0x13))
        do {
            _ = try await activation.attempt(on: first, sessionKey: Data(repeating: 1, count: 16), seconds: 2592000,
                                             prepareFactorySettings: true) { _, _ in XCTFail("duration rejected") }
            XCTFail("expected duration rejection")
        } catch SyaiExtendedActivation.DurationRejected.bySensor {}
        XCTAssertEqual(first.writes.map(\.characteristic), [SyaiGATT.ctlDevice])

        let retry = RecordingTransport()
        retry.activateOnCommand = true
        let key = Data(repeating: 2, count: 16)
        let seconds: UInt32 = 29 * 86_400
        let result = try await activation.attempt(on: retry, sessionKey: key, seconds: seconds,
                                                  prepareFactorySettings: false) { _, duration in XCTAssertEqual(duration, Double(seconds)) }
        XCTAssertEqual(result.duration, Double(seconds))
        XCTAssertEqual(retry.writes.map(\.characteristic), [SyaiGATT.activeDuration, SyaiGATT.currentTime, SyaiGATT.cmd])
        XCTAssertEqual(retry.writes[1].data, Data([0, 0, 0, 0]))
        let plain = try AESECB().decryptECB(retry.writes[0].data, key: key, padding: false)
        XCTAssertEqual(plain, SyaiActivationFrame.zeroPadToBlock(SyaiActivationFrame.activeDurationPayload(seconds: seconds)))
    }

    func testExtendedActivationStopsBeforeStartWhenRTCWriteFails() async throws {
        let sensor = RecordingTransport()
        sensor.failWriteTo = SyaiGATT.currentTime
        sensor.writeError = SyaiBLEPeripheral.PeripheralError.timeout
        let activation = try extendedActivation()
        do {
            _ = try await activation.attempt(on: sensor, sessionKey: Data(repeating: 1, count: 16),
                                             seconds: 2592000, prepareFactorySettings: true) { _, _ in XCTFail("Unexpected start") }
            XCTFail("Expected RTC failure")
        } catch SyaiBLEPeripheral.PeripheralError.timeout {}
        XCTAssertEqual(sensor.writes.map(\.characteristic), [SyaiGATT.ctlDevice, SyaiGATT.activeDuration])
    }

    func testMissingDurationUsesFactoryWearAndTimeoutAborts() async throws {
        let activation = try extendedActivation()
        let sensor = RecordingTransport()
        sensor.failWriteTo = SyaiGATT.activeDuration
        sensor.writeError = SyaiBLEPeripheral.PeripheralError.timeout
        let key = Data(repeating: 1, count: 16)
        do {
            _ = try await activation.attempt(on: sensor, sessionKey: key, seconds: 2592000,
                                             prepareFactorySettings: true) { _, _ in XCTFail("duration write timed out") }
            XCTFail("expected timeout")
        } catch SyaiBLEPeripheral.PeripheralError.timeout {}
        XCTAssertFalse(sensor.writes.contains { $0.characteristic == SyaiGATT.cmd })

        sensor.writeError = SyaiBLEPeripheral.PeripheralError.characteristicNotFound(SyaiGATT.activeDuration)
        sensor.activateOnCommand = true
        let result = try await activation.attempt(on: sensor, sessionKey: key, seconds: 2592000,
                                                  prepareFactorySettings: true) { _, duration in XCTAssertNil(duration) }
        XCTAssertNil(result.duration)
    }

    func testWriteSetAndOrderMatchTheOfficialApp() async throws {
        let transport = RecordingTransport()
        try await SyaiActivationSequence.run(transport: transport, activation: activation())

        // Exactly four writes — no more (the app sends no calibration/authKey/wake-up
        // /destroy-duration writes) and no fewer.
        XCTAssertEqual(transport.writes.count, 4, "expected coefficient, duration, RTC, activate")

        XCTAssertEqual(transport.writes.map(\.characteristic), [
            SyaiGATT.ctlDevice,
            SyaiGATT.activeDuration,
            SyaiGATT.currentTime,
            SyaiGATT.cmd
        ])

        // Every activation write takes the ATT write-response ACK path.
        XCTAssertTrue(transport.writes.allSatisfy(\.withResponse))
    }

    /// Firmware without coefficient support (V1.5) gets the other three writes,
    /// in the same order, and doesn't need a coefficient frame from the server.
    func testCoefficientWriteIsSkippedWhenFirmwareTakesNone() async throws {
        let transport = RecordingTransport()
        try await SyaiActivationSequence.run(
            transport: transport, activation: activation(coefficient: nil), writesCoefficients: false
        )
        XCTAssertEqual(transport.writes.map(\.characteristic), [
            SyaiGATT.activeDuration,
            SyaiGATT.currentTime,
            SyaiGATT.cmd
        ])
    }

    /// A coefficient frame the server sent anyway is still not written.
    func testCoefficientFrameIsIgnoredWhenFirmwareTakesNone() async throws {
        let transport = RecordingTransport()
        try await SyaiActivationSequence.run(
            transport: transport, activation: activation(), writesCoefficients: false
        )
        XCTAssertFalse(transport.writes.contains { $0.characteristic == SyaiGATT.ctlDevice })
        XCTAssertEqual(transport.writes.count, 3)
    }

    /// Skipping the coefficient write must not weaken the up-front frame check:
    /// duration and activate are still required, and a partial answer still
    /// leaves the sensor untouched.
    func testSkippingCoefficientStillRequiresTheOtherFrames() async {
        let partials = [
            activation(coefficient: nil, duration: nil),
            activation(coefficient: nil, activate: nil)
        ]
        for partial in partials {
            let transport = RecordingTransport()
            do {
                try await SyaiActivationSequence.run(
                    transport: transport, activation: partial, writesCoefficients: false
                )
                XCTFail("expected .missingFrame")
            } catch let error as SyaiActivationSequence.ActivationError {
                guard case .missingFrame = error else { return XCTFail("wrong error: \(error)") }
                XCTAssertTrue(transport.writes.isEmpty, "no writes may be issued for a partial answer")
            } catch {
                XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testOnlyV15SkipsTheCoefficientWrite() {
        XCTAssertFalse(SyaiFrameParser.acceptsCoefficientWrite(parseVersion: "V1.5"))
        XCTAssertTrue(SyaiFrameParser.acceptsCoefficientWrite(parseVersion: "V1.6"))
        XCTAssertTrue(SyaiFrameParser.acceptsCoefficientWrite(parseVersion: "V1.7"))
    }

    /// The server's frames go out byte-for-byte, each to its own characteristic.
    func testServerFramesAreWrittenVerbatim() async throws {
        let transport = RecordingTransport()
        try await SyaiActivationSequence.run(transport: transport, activation: activation())

        func written(to characteristic: CBUUID) -> Data? {
            transport.writes.first { $0.characteristic == characteristic }?.data
        }
        XCTAssertEqual(written(to: SyaiGATT.ctlDevice), coefficientFrame)
        XCTAssertEqual(written(to: SyaiGATT.activeDuration), durationFrame)
        XCTAssertEqual(written(to: SyaiGATT.cmd), activateFrame)
    }

    /// A partial server answer must not leave the sensor half-written: every
    /// frame is checked before the first write.
    func testMissingFrameAbortsBeforeAnyWrite() async {
        let partials = [
            activation(coefficient: nil),
            activation(duration: nil),
            activation(activate: nil)
        ]
        for partial in partials {
            let transport = RecordingTransport()
            do {
                try await SyaiActivationSequence.run(transport: transport, activation: partial)
                XCTFail("expected .missingFrame")
            } catch let error as SyaiActivationSequence.ActivationError {
                guard case .missingFrame = error else { return XCTFail("wrong error: \(error)") }
                XCTAssertTrue(transport.writes.isEmpty, "no writes may be issued for a partial answer")
            } catch {
                XCTFail("unexpected error: \(error)")
            }
        }
    }

    /// The end-of-sensor control word shares `ctlDevice` with the coefficient
    /// frame and permanently kills the hardware. Activation must never emit it.
    func testEndSensorCommandIsNeverWrittenDuringActivation() async throws {
        let transport = RecordingTransport()
        try await SyaiActivationSequence.run(transport: transport, activation: activation())

        for write in transport.writes {
            XCTAssertNotEqual(
                write.data,
                SyaiActivationFrame.endSensorFrame(),
                "activation must never send the end-of-sensor command"
            )
        }
    }

    /// `_active` passes 0 in both captures — not a real epoch, which is what this code
    /// used to send off the back of a `[?]` guess from the field name.
    func testRTCIsWrittenAsZero() async throws {
        let transport = RecordingTransport()
        try await SyaiActivationSequence.run(transport: transport, activation: activation())

        let rtc = try XCTUnwrap(transport.writes.first { $0.characteristic == SyaiGATT.currentTime })
        XCTAssertEqual(Array(rtc.data), [0, 0, 0, 0], "RTC payload must be int32LE(0)")
    }

    /// The freshness gate still wins: an already-activated sensor must not be re-fired.
    ///
    /// **3 counts as already-active.** It is the activate command's own value, read
    /// back — the steady state of every activated sensor, not an edge case. The app
    /// bails at `>= 3` (`readCgmActiveStatus`); a `> 3` bound here would have re-run
    /// the entire write set against a live sensor.
    func testAlreadyActiveSensorIsNotRewritten() async {
        for state in [3, 4] {
            let transport = RecordingTransport()
            transport.cmdStateOnRead = state
            do {
                try await SyaiActivationSequence.run(transport: transport, activation: activation())
                XCTFail("expected .alreadyActive for cmd-state \(state)")
            } catch let error as SyaiActivationSequence.ActivationError {
                guard case let .alreadyActive(reported) = error else {
                    return XCTFail("wrong error: \(error)")
                }
                XCTAssertEqual(reported, state)
                XCTAssertTrue(transport.writes.isEmpty, "no writes may be issued once already active")
            } catch {
                XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testStatesBelowThreeStillActivate() async throws {
        for state in [0, 1, 2] {
            let transport = RecordingTransport()
            transport.cmdStateOnRead = state
            try await SyaiActivationSequence.run(transport: transport, activation: activation())
            XCTAssertEqual(transport.writes.count, 4, "cmd-state \(state) must still activate")
        }
    }

    /// `readCmd` takes `bytes.first`; trailing bytes are the sensor's business, not
    /// ours. The old little-endian fold turned `00 01` into 256 and would have skipped
    /// activation on a factory sensor reporting state 0.
    func testOnlyTheFirstByteOfTheCmdReadIsTheState() async throws {
        let transport = RecordingTransport()
        transport.cmdReadPayload = Data([0x00, 0x01, 0xFF, 0xFF])
        try await SyaiActivationSequence.run(transport: transport, activation: activation())
        XCTAssertEqual(
            transport.writes.count,
            4,
            "state is byte 0 (= 0 here); trailing bytes must not inflate it"
        )
    }

    /// The cmd-state gate fails closed: a sensor whose state can't be read must
    /// not be written to. A transient read error used to fall through to the
    /// full write sequence, which on an already-activated sensor would re-write
    /// RTC(0) and re-date every reading.
    func testCmdReadErrorAbortsWithoutWrites() async {
        struct ReadFailed: Error {}
        let transport = RecordingTransport()
        transport.readError = ReadFailed()
        do {
            try await SyaiActivationSequence.run(transport: transport, activation: activation())
            XCTFail("expected the read error to propagate")
        } catch {
            XCTAssertTrue(transport.writes.isEmpty, "no writes may be issued when the state is unknown")
        }
    }

    func testEmptyCmdReadAbortsWithoutWrites() async {
        let transport = RecordingTransport()
        transport.cmdReadPayload = Data()
        do {
            try await SyaiActivationSequence.run(transport: transport, activation: activation())
            XCTFail("expected .emptyCmdRead")
        } catch let error as SyaiActivationSequence.ActivationError {
            guard case .emptyCmdRead = error else {
                return XCTFail("wrong error: \(error)")
            }
            XCTAssertTrue(transport.writes.isEmpty, "no writes may be issued when the state is unknown")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    /// A failed write names its step and nothing after it goes out: a link that
    /// dropped mid-sequence is retried on a fresh connection, and a future
    /// duration step-down needs to know the duration was the last write landed.
    func testInterruptedWriteNamesItsStepAndStops() async {
        let cases: [(CBUUID, SyaiActivationSequence.Step, Int)] = [
            (SyaiGATT.ctlDevice, .coefficient, 0),
            (SyaiGATT.activeDuration, .duration, 1),
            (SyaiGATT.currentTime, .rtc, 2),
            (SyaiGATT.cmd, .activate, 3)
        ]
        for (characteristic, expectedStep, landed) in cases {
            let transport = RecordingTransport()
            transport.failWriteTo = characteristic
            do {
                try await SyaiActivationSequence.run(transport: transport, activation: activation())
                XCTFail("expected .interrupted at \(expectedStep)")
            } catch let SyaiActivationSequence.ActivationError.interrupted(step, _) {
                XCTAssertEqual(step, expectedStep)
                XCTAssertEqual(transport.writes.count, landed, "no write may follow the failed one")
            } catch {
                XCTFail("unexpected error: \(error)")
            }
        }
    }
}
