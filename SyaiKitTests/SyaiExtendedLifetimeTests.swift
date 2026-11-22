//
//  SyaiExtendedLifetimeTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import CoreBluetooth
@testable import SyaiKit
import XCTest

final class SyaiExtendedLifetimeTests: XCTestCase {
    private let day: TimeInterval = 86400

    // MARK: - Candidates

    func testFourteenDayUnitTriesThirtyDownToFifteenThenTheServerValue() throws {
        let plan = try XCTUnwrap(SyaiExtendedLifetime(serverWear: 14 * day, preheat: 1800))
        let expected = stride(from: 30.0, through: 15.0, by: -1).map { $0 * day } + [14 * day]
        XCTAssertEqual(plan.candidates, expected)
    }

    func testTwentyOneDayUnitOnlyTriesLongerLifetimes() throws {
        let plan = try XCTUnwrap(SyaiExtendedLifetime(serverWear: 21 * day, preheat: 1800))
        XCTAssertEqual(plan.candidates.first, 30 * day)
        XCTAssertEqual(plan.candidates.last, 21 * day)
        XCTAssertFalse(plan.candidates.dropLast().contains { $0 <= 21 * day })
    }

    func testServerLifetimeAtOrAboveTheCeilingIsNeverShortened() throws {
        let plan = try XCTUnwrap(SyaiExtendedLifetime(serverWear: 35 * day, preheat: 1800))
        XCTAssertEqual(plan.candidates, [35 * day])
    }

    func testImplausibleServerLifetimeGetsNoPlan() {
        XCTAssertNil(SyaiExtendedLifetime(serverWear: 0, preheat: 1800))
        XCTAssertNil(SyaiExtendedLifetime(serverWear: 9 * day, preheat: 1800))
        XCTAssertNil(SyaiExtendedLifetime(serverWear: 46 * day, preheat: 1800))
        XCTAssertNil(SyaiExtendedLifetime(serverWear: 14 * day, preheat: -1))
    }

    /// The stock frame carries wear + preheat: 1,211,400 s for a 14-day unit.
    func testWrittenSecondsAreWearPlusPreheat() throws {
        let plan = try XCTUnwrap(SyaiExtendedLifetime(serverWear: 14 * day, preheat: 1800))
        XCTAssertEqual(plan.writtenSeconds(at: 0), UInt32(30 * day + 1800))
        XCTAssertEqual(plan.writtenSeconds(at: plan.candidates.count - 1), 1_211_400)
        XCTAssertNil(plan.writtenSeconds(at: plan.candidates.count))
        XCTAssertNil(plan.writtenSeconds(at: -1))
    }

    // MARK: - Step-down

    func testOnlyDurationOrRTCFailuresStepDown() throws {
        let plan = try XCTUnwrap(SyaiExtendedLifetime(serverWear: 14 * day, preheat: 1800))
        XCTAssertEqual(plan.nextIndex(after: 0, failedAt: .duration, activateSent: false), 1)
        XCTAssertEqual(plan.nextIndex(after: 0, failedAt: .rtc, activateSent: false), 1)
        XCTAssertNil(plan.nextIndex(after: 0, failedAt: .coefficient, activateSent: false))
        XCTAssertNil(plan.nextIndex(after: 0, failedAt: .activate, activateSent: false))
    }

    func testNeverStepsDownOnceTheActivateCommandMayHaveLanded() throws {
        let plan = try XCTUnwrap(SyaiExtendedLifetime(serverWear: 14 * day, preheat: 1800))
        XCTAssertNil(plan.nextIndex(after: 0, failedAt: .duration, activateSent: true))
    }

    func testStepDownStopsAtTheServerValue() throws {
        let plan = try XCTUnwrap(SyaiExtendedLifetime(serverWear: 14 * day, preheat: 1800))
        XCTAssertNil(plan.nextIndex(after: plan.candidates.count - 1, failedAt: .duration, activateSent: false))
    }

    // MARK: - Readback

    func testReadbackDecodesLittleEndianSeconds() {
        XCTAssertEqual(SyaiExtendedLifetime.decodeReadback(Data([0x08, 0x7C, 0x12, 0x00]) + Data(count: 12)), 1_211_400)
        XCTAssertNil(SyaiExtendedLifetime.decodeReadback(Data([0x01, 0x02])))
    }

    // MARK: - Local write sequence

    private func encryptMarker(_ data: Data) -> Data { Data([0xEE]) + data }

    func testLocalSequenceWritesTheSameSetAndOrder() async throws {
        let transport = SyaiActivationSequenceTests.RecordingTransport()
        try await SyaiActivationSequence.runLocal(
            transport: transport, coefficientFrame: Data([0x09, 0x00]), durationSeconds: 1_211_400,
            encrypt: encryptMarker
        )
        XCTAssertEqual(transport.writes.map(\.characteristic), [
            SyaiGATT.ctlDevice, SyaiGATT.activeDuration, SyaiGATT.currentTime, SyaiGATT.cmd
        ])
        XCTAssertTrue(transport.writes.allSatisfy(\.withResponse))
    }

    func testLocalSequenceEncryptsDurationAndActivateOnly() async throws {
        let transport = SyaiActivationSequenceTests.RecordingTransport()
        try await SyaiActivationSequence.runLocal(
            transport: transport, coefficientFrame: Data([0x09, 0x00]), durationSeconds: 1_211_400,
            encrypt: encryptMarker
        )
        let w = transport.writes.map(\.data)
        XCTAssertEqual(w[0], Data([0x09, 0x00]))
        XCTAssertEqual(w[1], Data([0xEE, 0x08, 0x7C, 0x12, 0x00]))
        XCTAssertEqual(w[2], Data([0, 0, 0, 0]))
        XCTAssertEqual(w[3], Data([0xEE, 0x03]))
    }

    func testLocalSequenceRespectsTheCmdGate() async {
        let transport = SyaiActivationSequenceTests.RecordingTransport()
        transport.cmdStateOnRead = 3
        do {
            try await SyaiActivationSequence.runLocal(
                transport: transport, coefficientFrame: Data([0x09]), durationSeconds: 1, encrypt: encryptMarker
            )
            XCTFail("expected alreadyActive")
        } catch SyaiActivationSequence.ActivationError.alreadyActive {
        } catch { XCTFail("unexpected \(error)") }
        XCTAssertTrue(transport.writes.isEmpty)
    }

    func testEncryptionFailureAbortsBeforeAnyWrite() async {
        struct Boom: Error {}
        let transport = SyaiActivationSequenceTests.RecordingTransport()
        do {
            try await SyaiActivationSequence.runLocal(
                transport: transport, coefficientFrame: Data([0x09]), durationSeconds: 1, encrypt: { _ in throw Boom() }
            )
            XCTFail("expected a throw")
        } catch {}
        XCTAssertTrue(transport.writes.isEmpty)
    }

    func testRefusedDurationSurfacesAsAnInterruptionAtThatStep() async {
        let transport = SyaiActivationSequenceTests.RecordingTransport()
        transport.failWriteTo = SyaiGATT.activeDuration
        do {
            try await SyaiActivationSequence.runLocal(
                transport: transport, coefficientFrame: Data([0x09]), durationSeconds: 1, encrypt: encryptMarker
            )
            XCTFail("expected interruption")
        } catch SyaiActivationSequence.ActivationError.interrupted(at: .duration, _) {
        } catch { XCTFail("unexpected \(error)") }
        XCTAssertFalse(transport.writes.contains { $0.characteristic == SyaiGATT.cmd })
    }

    // MARK: - Persistence

    private func device(_ mac: String) -> DeviceInfo {
        DeviceInfo(
            mac: mac, serialNo: "S", batchNo: "B", deviceType: "X1", deviceVersion: "V1.7.SH22601.3",
            coefficients: Calibration.appDefaultCoefficientsFixture, k: 1, b: 0,
            produceTime: Date(timeIntervalSince1970: 1_700_000_000),
            activeDuration: 14 * day, preheatDuration: 1800
        )
    }

    func testAcceptedLifetimeRoundTripsAndDrivesTheWearWindow() {
        let record = SyaiSensorRecord(
            deviceInfo: device("AABBCCDDEEFF"), keyGroup: SyaiKeyGroup(raw: Data([1])),
            activatedAt: Date().addingTimeInterval(-20 * day), acceptedActiveDuration: 30 * day
        )
        XCTAssertEqual(SyaiSensorRecord(rawValue: record.rawValue), record)
        XCTAssertEqual(record.wearDuration, 30 * day)
        XCTAssertTrue(record.isWithinWearWindow)

        var stock = record
        stock.acceptedActiveDuration = nil
        XCTAssertEqual(stock.wearDuration, 14 * day)
        XCTAssertFalse(stock.isWithinWearWindow)
    }

    func testReAdoptingKeepsTheAcceptedLifetime() {
        var store = SyaiSensorStore()
        let mac = "AABBCCDDEEFF"
        store.adopt(device(mac), keyGroup: SyaiKeyGroup(raw: Data([1])), peripheralID: nil, activatedAt: Date(),
                    acceptedActiveDuration: 25 * day)
        // A bound-sensor takeover re-serves the server's record without it.
        store.adopt(device(mac), keyGroup: SyaiKeyGroup(raw: Data([1])), peripheralID: nil, activatedAt: Date())
        XCTAssertEqual(store.current()?.acceptedActiveDuration, 25 * day)

        var state = CGMManagerState()
        state.sensors = store
        XCTAssertEqual(state.activeDuration, 25 * day)
    }

    func testPendingBindCarriesTheAcceptedLifetime() {
        let pending = SyaiPendingBind(mac: "AABBCCDDEEFF", deviceVersion: "V1.7", activatedAt: Date(), acceptedActiveDuration: 30 * day)
        XCTAssertEqual(SyaiPendingBind(rawValue: pending.rawValue), pending)
        let legacy: [String: Any] = ["mac": "AABBCCDDEEFF", "activatedAt": Date()]
        XCTAssertNil(SyaiPendingBind(rawValue: legacy)?.acceptedActiveDuration)
    }
}
