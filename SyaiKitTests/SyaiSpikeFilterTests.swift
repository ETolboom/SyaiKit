//
//  SyaiSpikeFilterTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

@testable import SyaiKit
import XCTest

private let activatedAt = Date(timeIntervalSince1970: 1_800_000_000)

private func reading(
    _ sequence: UInt16, _ mmol: Double, source: GlucoseSample.Source = .realtime, blocked: Bool = false
) -> GlucoseSample {
    let mgDL = (mmol * SyaiGlucoseDecoder.mmolToMgDL).rounded()
    let elapsed = TimeInterval(sequence) * 60 + 60
    return GlucoseSample(
        date: activatedAt.addingTimeInterval(elapsed),
        valueMgDL: min(max(mgDL, SyaiGlucoseDecoder.minDisplayableMgDL), SyaiGlucoseDecoder.maxDisplayableMgDL),
        trend: .risingQuickly, rateOfChangeMgDLPerMinute: 99,
        sequence: sequence, rawBaseMgDL: mgDL, rawCurrent: 10000, elapsedSeconds: elapsed,
        hasBlockingIssue: blocked, source: source
    )
}

/// Pins the rule against the official app's. All values are made up.
final class SyaiSpikeFilterRuleTests: XCTestCase {
    /// The index of the chosen record in a group of five.
    private func chosen(_ mmol: [Double]) -> Int? {
        let group = mmol.enumerated().map { reading(UInt16($0.offset + 96), $0.element) }
        return SyaiSpikeFilter.select(from: group).map { Int($0.sequence) - 96 }
    }

    func testSteadyGroupUsesTheNewest() {
        XCTAssertEqual(chosen([6.0, 6.1, 6.1, 6.2, 6.3]), 4)
    }

    func testSpikeOnThePointIsReplaced() {
        XCTAssertEqual(chosen([6.0, 6.1, 6.1, 6.2, 22.0]), 3)
        XCTAssertEqual(chosen([6.0, 6.1, 6.1, 6.2, 2.5]), 3, "downward spikes too")
    }

    func testSpikeEarlierInTheGroupChangesNothing() {
        XCTAssertEqual(chosen([6.0, 6.1, 22.0, 6.2, 6.3]), 4)
    }

    /// Every tenth across the range, so floating point can't move the limit.
    func testLimitIsStrictlyBelowTwoMmolFromTheMedian() {
        for tenths in 20 ... 200 {
            let base = Double(tenths) / 10
            XCTAssertEqual(chosen([base, base, base, base, base + 1.9]), 4, "\(base) + 1.9")
            XCTAssertEqual(chosen([base, base, base, base, base + 2.0]), 3, "\(base) + 2.0")
        }
    }

    /// The limit applies to the median, not to the record before.
    func testComparesWithTheMedianNotThePreviousRecord() {
        XCTAssertEqual(chosen([7.0, 7.0, 6.8, 6.7, 8.9]), 4, "2.2 above the previous, 1.9 above the median")
    }

    func testTwoSpikesInARowFallBackFurther() {
        XCTAssertEqual(chosen([5.0, 5.0, 5.1, 12.0, 7.5]), 2)
    }

    func testValuesAboveFortyAreIgnored() {
        XCTAssertEqual(chosen([6.0, 41.0, 41.0, 41.0, 6.1]), 4)
        XCTAssertNil(chosen([41.0, 41.0, 41.0, 41.0, 41.0]))
    }

    /// A known limit of the rule, not a goal.
    func testThreeRecordSpikeGetsThrough() {
        XCTAssertEqual(chosen([6.0, 6.0, 12.0, 12.0, 12.0]), 4)
    }
}

final class SyaiSpikeFilterGroupTests: XCTestCase {
    func testPointIsTheNextMultipleOfFive() {
        XCTAssertEqual(SyaiSpikeFilter.point(for: 96), 100)
        XCTAssertEqual(SyaiSpikeFilter.point(for: 100), 100)
        XCTAssertEqual(SyaiSpikeFilter.point(for: 101), 105)
        XCTAssertEqual(SyaiSpikeFilter.point(for: .max), .max)
    }

    func testIncompleteGroupHasNoValue() {
        var filter = SyaiSpikeFilter()
        var samples = [96, 97, 99, 100].map { reading($0, 6) }
        XCTAssertEqual(filter.resolve(100, from: samples), .incomplete)
        samples.append(reading(98, 6))
        guard case .value = filter.resolve(100, from: samples) else { return XCTFail("complete now") }
        XCTAssertEqual(filter.resolve(100, from: samples), .incomplete, "a point is only handed out once")
    }

    func testValueKeepsThePointsOwnTimeAndDropsTheRawTrend() {
        var filter = SyaiSpikeFilter()
        let samples = [reading(96, 6), reading(97, 6), reading(98, 6), reading(99, 6.2), reading(100, 20)]
        guard case let .value(sample, source) = filter.resolve(100, from: samples) else { return XCTFail("no value") }
        XCTAssertEqual(source, 99)
        XCTAssertEqual(sample.sequence, 100)
        XCTAssertEqual(sample.date, reading(100, 20).date)
        XCTAssertEqual(sample.valueMgDL, reading(99, 6.2).valueMgDL)
        XCTAssertNil(sample.rateOfChangeMgDLPerMinute)
        XCTAssertEqual(sample.trend, .notDetermined)
    }

    func testTrendComesFromThePreviousPoint() throws {
        var filter = SyaiSpikeFilter()
        let samples = (96 ... 105).map { reading($0, $0 <= 100 ? 6 : 7) }
        _ = filter.resolve(100, from: samples)
        guard case let .value(sample, _) = filter.resolve(105, from: samples) else { return XCTFail("no value") }
        XCTAssertEqual(try XCTUnwrap(sample.rateOfChangeMgDLPerMinute), 18.0 / 5, accuracy: 1e-9)
        XCTAssertEqual(sample.trend, .risingQuickly)
    }

    func testWithheldPointNeverResolves() {
        var filter = SyaiSpikeFilter()
        filter.withhold(pointFor: 98)
        XCTAssertTrue(filter.isClosed(100))
        XCTAssertFalse(filter.isClosed(105))
        XCTAssertEqual(filter.resolve(100, from: (96 ... 100).map { reading($0, 6) }), .incomplete)
    }

    func testRecordsFromAnotherSensorDoNotFillAGroup() {
        var filter = SyaiSpikeFilter()
        let old = reading(98, 6)
        let samples = [96, 97, 99, 100].map { reading($0, 6) } + [GlucoseSample(
            date: old.date.addingTimeInterval(-86400), valueMgDL: old.valueMgDL, trend: .stable,
            rateOfChangeMgDLPerMinute: nil, sequence: 98, rawBaseMgDL: old.rawBaseMgDL
        )]
        XCTAssertEqual(filter.resolve(100, from: samples), .incomplete)
    }
}

/// The filter as `ingest` uses it.
final class SyaiSpikeFilterIngestTests: XCTestCase {
    @MainActor private func makeManager() -> SyaiCGMManager {
        SyaiCGMManager()
    }

    @MainActor private func outcome(_ manager: SyaiCGMManager, _ sequence: UInt16) -> GlucoseSample? {
        manager.recentSamples.first { $0.sequence == sequence }
    }

    @MainActor func testSpikeNeverBecomesTheLatestReading() {
        let manager = makeManager()
        for sequence: UInt16 in 96 ... 99 { manager.ingest(reading(sequence, 6)) }
        XCTAssertNil(manager.latestSample)
        manager.ingest(reading(100, 22))
        XCTAssertEqual(manager.latestSample?.sequence, 100)
        XCTAssertEqual(manager.latestSample?.valueMgDL, 108)
        XCTAssertEqual(outcome(manager, 100)?.wasForwarded, false)
        XCTAssertNotNil(outcome(manager, 100)?.forwardSkipReason)
        XCTAssertEqual(outcome(manager, 99)?.wasForwarded, true)
    }

    @MainActor func testMissingRecordHoldsThePointUntilBackfillBringsIt() {
        let manager = makeManager()
        for sequence: UInt16 in [96, 97, 99, 100] { manager.ingest(reading(sequence, 6)) }
        XCTAssertNil(manager.latestSample)
        XCTAssertTrue(manager.pendingBackfillSamples.isEmpty)

        manager.ingest(reading(98, 6, source: .historicalBackfill))
        XCTAssertEqual(manager.latestSample?.sequence, 100)
        XCTAssertEqual(manager.pendingBackfillSamples.count, 1)

        manager.ingest(reading(98, 6, source: .historicalBackfill))
        XCTAssertEqual(manager.pendingBackfillSamples.count, 1, "a repeat forwards nothing")
        XCTAssertEqual(manager.recentSamples.filter { $0.sequence == 98 }.count, 1)
        XCTAssertNotNil(outcome(manager, 98)?.forwardSkipReason)
        XCTAssertEqual(outcome(manager, 100)?.wasForwarded, true)
    }

    @MainActor func testLateBackfillDoesNotReplaceANewerLatestReading() {
        let manager = makeManager()
        for sequence: UInt16 in [96, 97, 99, 100] { manager.ingest(reading(sequence, 6)) }
        for sequence: UInt16 in 101 ... 105 { manager.ingest(reading(sequence, 7)) }
        XCTAssertEqual(manager.latestSample?.sequence, 105)
        manager.ingest(reading(98, 6, source: .historicalBackfill))
        XCTAssertEqual(manager.latestSample?.sequence, 105)
        XCTAssertEqual(manager.pendingBackfillSamples.count, 1)
    }

    @MainActor func testFaultedRecordWithholdsItsPoint() {
        let manager = makeManager()
        for sequence: UInt16 in 96 ... 100 {
            manager.ingest(reading(sequence, 6, blocked: sequence == 97))
        }
        XCTAssertNil(manager.latestSample)
        XCTAssertTrue(manager.hasSensorIssue)
        for sequence: UInt16 in 101 ... 104 { manager.ingest(reading(sequence, 6)) }
        XCTAssertTrue(manager.hasSensorIssue, "until a point goes out again")
        manager.ingest(reading(105, 6))
        XCTAssertEqual(manager.latestSample?.sequence, 105)
        XCTAssertFalse(manager.hasSensorIssue)
    }

    /// A spike has a good value to send instead, and a missing record is a
    /// connection matter. Neither says the sensor's data can't be trusted.
    @MainActor func testReplacedSpikeAndMissingRecordAreNotSensorIssues() {
        let manager = makeManager()
        for sequence: UInt16 in 96 ... 99 { manager.ingest(reading(sequence, 6)) }
        manager.ingest(reading(100, 22))
        XCTAssertFalse(manager.hasSensorIssue)
        for sequence: UInt16 in [101, 102, 104, 105] { manager.ingest(reading(sequence, 6)) }
        XCTAssertFalse(manager.hasSensorIssue)
    }

    /// Far more single spikes than the shake limit: the sensor stays in use.
    @MainActor func testNewSensorStartsWithoutTheOldReadings() {
        let manager = makeManager()
        for sequence: UInt16 in 96 ... 98 { manager.ingest(reading(sequence, 6)) }
        manager.resetReadings()
        for sequence: UInt16 in 99 ... 100 { manager.ingest(reading(sequence, 6)) }
        XCTAssertNil(manager.latestSample)
    }

    /// The saved readings complete the group that was open before a relaunch.
    @MainActor func testOpenGroupSurvivesARelaunch() throws {
        let manager = makeManager()
        for sequence: UInt16 in 96 ... 98 { manager.ingest(reading(sequence, 6)) }
        let restarted = try XCTUnwrap(SyaiCGMManager(rawState: manager.rawState))
        for sequence: UInt16 in 99 ... 100 { restarted.ingest(reading(sequence, 6)) }
        XCTAssertEqual(restarted.latestSample?.sequence, 100)
    }

    @MainActor func testManyFilteredSpikesDoNotFailTheSensor() {
        let manager = makeManager()
        for sequence: UInt16 in 96 ... 500 {
            manager.ingest(reading(sequence, sequence % 5 == 0 ? 15 : 6))
        }
        XCTAssertNil(manager.state.sensorFault)
        XCTAssertEqual(manager.latestSample?.sequence, 500)
        XCTAssertEqual(manager.latestSample?.valueMgDL, 108)
    }

    /// Values that still swing after filtering do fail it, and the point that
    /// crosses the limit is not sent.
    @MainActor func testSwingingFilteredValuesStillFailTheSensor() {
        let manager = makeManager()
        for sequence: UInt16 in 96 ... 400 {
            let point = (sequence + 4) / 5
            manager.ingest(reading(sequence, point % 2 == 0 ? 5 : 9))
        }
        XCTAssertEqual(manager.state.sensorFault, .signalImplausible)
        XCTAssertEqual(manager.latestSample?.sequence, 250, "31 points went out, the 32nd did not")
    }

    @MainActor func testGroupWithoutAUsableReadingIsASensorIssue() {
        let manager = makeManager()
        for sequence: UInt16 in 96 ... 100 { manager.ingest(reading(sequence, 41)) }
        XCTAssertNil(manager.latestSample)
        XCTAssertTrue(manager.hasSensorIssue)
    }
}

/// From raw V1.5 frame bytes to the filtered value. The frames are built here
/// from made-up currents, so no one's glucose data is in the repository.
final class SyaiSpikeFilterV15FrameTests: XCTestCase {
    private func frame(sequence: UInt16, current: UInt16, centidegrees: Int16 = 3300) -> Data {
        let runtime = UInt32(sequence) * 60 + 60
        let temperature = UInt16(bitPattern: centidegrees)
        return Data([
            0, 0, UInt8(sequence & 0xFF), UInt8(sequence >> 8),
            30, UInt8(runtime >> 16 & 0xFF), UInt8(runtime & 0xFF), UInt8(runtime >> 8 & 0xFF),
            UInt8(current & 0xFF), UInt8(current >> 8),
            UInt8(temperature & 0xFF), UInt8(temperature >> 8)
        ])
    }

    func testSpikeInTheCurrentIsFilteredOut() throws {
        let calibration = Calibration(coefficients: Calibration.appDefaultCoefficientsFixture, k: 1, b: 0)
        var filter = SyaiSpikeFilter()
        var decoded: [UInt16: Double] = [:]
        var samples: [GlucoseSample] = []
        // Past 18 hours of wear, so the runtime's high byte is in use.
        for (sequence, current): (UInt16, UInt16) in [
            (2996, 12000), (2997, 12100), (2998, 11900), (2999, 12200), (3000, 45000)
        ] {
            let raw = try SyaiFrameParser.defaultFrameParsing.rawChannels(
                fromFramedRecord: frame(sequence: sequence, current: current), parseVersion: "V1.5"
            )
            XCTAssertEqual(raw.v0, Double(current))
            XCTAssertEqual(raw.v2, Double(sequence) * 60 + 60)
            let output = try SyaiGlucoseDecoder().glucose(from: raw, calibration: calibration)
            decoded[sequence] = output.adjustedGlucoseMgDL
            samples.append(GlucoseSample(
                date: activatedAt.addingTimeInterval(raw.v2), valueMgDL: output.adjustedGlucoseMgDL,
                trend: .stable, rateOfChangeMgDLPerMinute: nil, sequence: sequence,
                rawBaseMgDL: output.rawGlucoseMgDL, rawCurrent: raw.v0, elapsedSeconds: raw.v2
            ))
        }
        let spike = try XCTUnwrap(decoded[3000]), good = try XCTUnwrap(decoded[2999])
        XCTAssertGreaterThan(spike, good + 36, "the made-up spike has to be one")
        guard case let .value(sample, source) = filter.resolve(3000, from: samples) else { return XCTFail("no value") }
        XCTAssertEqual(source, 2999)
        XCTAssertEqual(sample.valueMgDL, good)
    }
}
