//
//  SyaiSaveIntervalTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import LoopKit
@testable import SyaiKit
import XCTest

/// Stands in for the host: keeps the last saved state and the readings it was given.
private final class HostStub: CGMManagerDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "SyaiSaveIntervalTests")
    private var saves = 0
    private var saved: CGMManager.RawStateValue = [:]
    private var readings: [String] = []

    var saveCount: Int { queue.sync { saves } }
    var savedState: CGMManager.RawStateValue { queue.sync { saved } }
    var receivedReadings: [String] { queue.sync { readings } }

    func cgmManagerDidUpdateState(_ manager: CGMManager) {
        saves += 1
        saved = manager.rawState
    }

    func cgmManager(_: CGMManager, hasNew result: CGMReadingResult) {
        if case let .newData(samples) = result { readings += samples.map(\.syncIdentifier) }
    }

    func startDateToFilterNewData(for _: CGMManager) -> Date? { nil }
    func cgmManager(_: CGMManager, hasNew _: [PersistedCgmEvent]) {}
    nonisolated func cgmManagerWantsDeletion(_: CGMManager) async {}
    func credentialStoragePrefix(for _: CGMManager) -> String { "" }
    func cgmManager(_: CGMManager, didUpdate _: CGMManagerStatus) {}
    func deviceManager(
        _: DeviceManager, logEventForDeviceIdentifier _: String?, type _: DeviceLogEntryType,
        message _: String, completion _: ((Error?) -> Void)?
    ) {}
    func deviceManagerControlDidBecomeReady(_: DeviceManager) {}
    func issueAlert(_: Alert) async {}
    func retractAlert(identifier _: Alert.Identifier) async {}
    func doesIssuedAlertExist(identifier _: Alert.Identifier) async throws -> Bool { false }
    func lookupAllUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }
    func lookupAllUnacknowledgedUnretracted(managerIdentifier _: String) async throws -> [PersistedAlert] { [] }
    func recordRetractedAlert(_: Alert, at _: Date) async throws {}
}

@MainActor final class SyaiSaveIntervalTests: XCTestCase {
    private let host = HostStub()

    private func attach(_ manager: SyaiCGMManager) -> SyaiCGMManager {
        manager.delegateQueue = host.queue
        manager.cgmManagerDelegate = host
        return manager
    }

    private func reading(
        _ sequence: UInt16, source: GlucoseSample.Source = .realtime, blocked: Bool = false
    ) -> GlucoseSample {
        let elapsed = TimeInterval(sequence) * 60 + 60
        return GlucoseSample(
            date: Date(timeIntervalSince1970: 1_800_000_000 + elapsed), valueMgDL: 108,
            trend: .stable, rateOfChangeMgDLPerMinute: nil,
            sequence: sequence, rawBaseMgDL: 108, rawCurrent: 10000, elapsedSeconds: elapsed,
            hasBlockingIssue: blocked, source: source
        )
    }

    func testSavesOncePerFiveMinutePoint() {
        let manager = attach(SyaiCGMManager())
        var savedAt: [UInt16] = []
        for sequence: UInt16 in 96 ... 115 {
            let before = host.saveCount
            manager.ingest(reading(sequence))
            savedAt += Array(repeating: sequence, count: host.saveCount - before)
        }
        XCTAssertEqual(savedAt, [100, 105, 110, 115])
    }

    /// Readings that weren't saved come back through backfill, and none is sent twice.
    func testRelaunchContinuesFromTheLastSave() throws {
        let first = attach(SyaiCGMManager())
        for sequence: UInt16 in 96 ... 100 { first.ingest(reading(sequence)) }
        XCTAssertEqual(host.saveCount, 1) // also waits for the host to read the state
        for sequence: UInt16 in 101 ... 103 { first.ingest(reading(sequence)) }

        let second = attach(try XCTUnwrap(SyaiCGMManager(rawState: host.savedState)))
        XCTAssertEqual(second.recentSamples.first?.sequence, 100)
        XCTAssertEqual(second.state.lastGridSequence, 100, "backfill starts after the last saved point")
        second.ingest(reading(104))
        for sequence: UInt16 in 101 ... 103 { second.ingest(reading(sequence, source: .historicalBackfill)) }
        second.ingest(reading(105))

        XCTAssertEqual(host.receivedReadings.map { $0.split(separator: "-").last }, ["100", "105"])
    }

    func testPointCompletedByBackfillIsSavedOnceItIsSent() {
        let manager = attach(SyaiCGMManager())
        for sequence: UInt16 in [96, 97, 99, 100] { manager.ingest(reading(sequence)) }
        XCTAssertEqual(host.saveCount, 0, "still waiting for 98")
        manager.ingest(reading(98, source: .historicalBackfill))
        XCTAssertEqual(host.saveCount, 0)
        manager.flushPendingBackfill()
        XCTAssertEqual(host.receivedReadings.count, 1)
        XCTAssertEqual(host.saveCount, 1)
    }

    func testPointThatNeverCompletesDoesNotStopSaving() {
        let manager = attach(SyaiCGMManager())
        for sequence: UInt16 in 96 ... 125 where sequence % 5 != 3 { manager.ingest(reading(sequence)) }
        XCTAssertTrue(host.receivedReadings.isEmpty)
        XCTAssertEqual(host.saveCount, 4, "24 records, saved every fifth")
    }

    /// The host only looks at the status again after a save.
    func testSensorIssueReachesTheHostRightAway() {
        let manager = attach(SyaiCGMManager())
        manager.ingest(reading(96))
        manager.ingest(reading(97, blocked: true))
        XCTAssertEqual(host.saveCount, 1)
    }

    func testSensorFailureIsSavedRightAway() throws {
        let manager = attach(SyaiCGMManager())
        manager.ingest(reading(96))
        manager.markSensorFailed(SyaiSensorFault(kind: .signalImplausible, raw: Data(), receivedAt: Date()))
        XCTAssertEqual(host.saveCount, 1)
        XCTAssertEqual(CGMManagerState(rawValue: host.savedState)?.sensorFault, .signalImplausible)
    }

    /// A restored reading time can be five minutes behind, which must not look like signal loss.
    func testRestoredReadingTimeGetsMoreRoomBeforeSignalLoss() {
        let now = Date()
        func lifecycle(silence minutes: Double, allowed: TimeInterval) -> SyaiSensorLifecycle {
            .compute(
                sensorPaired: true, activatedAt: now.addingTimeInterval(-86400),
                latestReadingAt: now.addingTimeInterval(-minutes * 60), signalLostAfter: allowed,
                hasLiveMonitor: false, activeDuration: 14 * 86400, preheatDuration: 1800, now: now
            )
        }
        let normal = SyaiSensorLifecycle.signalLostThreshold
        let restored = normal + SyaiCGMManager.maxUnsavedInterval
        XCTAssertEqual(lifecycle(silence: 8, allowed: normal).displayName, "Signal loss")
        XCTAssertEqual(lifecycle(silence: 8, allowed: restored).displayName, "Active")
        XCTAssertEqual(lifecycle(silence: 12, allowed: restored).displayName, "Signal loss")

        let manager = SyaiCGMManager()
        XCTAssertFalse(manager.hasReadingSinceLaunch)
        manager.ingest(reading(96, source: .historicalBackfill))
        XCTAssertFalse(manager.hasReadingSinceLaunch)
        manager.ingest(reading(97))
        XCTAssertTrue(manager.hasReadingSinceLaunch)
    }
}
