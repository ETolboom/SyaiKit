//
//  SyaiSpikeFilter.swift
//  SyaiKit
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import Foundation

/// The sensor sometimes reports a false spike for a single one-minute record.
/// For each 5-minute point, this takes the newest of its five records that is
/// less than 2.0 mmol/L from their median, as the official app does.
struct SyaiSpikeFilter {
    static let groupSize = 5
    /// 2.0 mmol/L, in tenths to avoid floating-point rounding at the limit.
    static let maxDeviationTenths = 20
    /// Records above 40.0 mmol/L are ignored.
    static let maxUsableTenths = 400

    enum Outcome: Equatable {
        /// Not all five records are in yet.
        case incomplete
        /// All five are in, but none is usable.
        case unusable
        /// `source` is the record the value was taken from.
        case value(GlucoseSample, source: UInt16)
    }

    /// Finished points: their value, or nil when withheld.
    private var closed: [UInt16: Double?] = [:]

    /// The 5-minute point a record belongs to.
    static func point(for sequence: UInt16) -> UInt16? {
        let step = groupSize
        let point = (Int(sequence) + step - 1) / step * step
        return UInt16(exactly: point)
    }

    func isClosed(_ point: UInt16) -> Bool {
        closed.index(forKey: point) != nil
    }

    /// Finishes a record's point without a value, so nothing is sent for it.
    mutating func withhold(pointFor sequence: UInt16) {
        guard let point = Self.point(for: sequence), !isClosed(point) else { return }
        closed.updateValue(nil, forKey: point)
    }

    /// The point's value, once `samples` has all five records. Returned only once.
    mutating func resolve(_ point: UInt16, from samples: [GlucoseSample]) -> Outcome {
        guard point >= Self.groupSize, !isClosed(point) else { return .incomplete }
        guard let own = samples.first(where: { $0.sequence == point }) else { return .incomplete }
        let group = (point - UInt16(Self.groupSize - 1) ... point).compactMap { sequence in
            samples.first { $0.sequence == sequence && Self.isSameSession($0, own) }
        }
        guard group.count == Self.groupSize else { return .incomplete }

        guard let chosen = Self.select(from: group) else {
            closed.updateValue(nil, forKey: point)
            return .unusable
        }

        // Rate between filtered points: a spike distorts the one-minute rate.
        let step = UInt16(Self.groupSize)
        let previous = closed[point - step] ?? nil
        let rate = previous.map { (chosen.valueMgDL - $0) / Double(step) }

        closed.updateValue(chosen.valueMgDL, forKey: point)
        return .value(
            GlucoseSample(
                date: own.date, valueMgDL: chosen.valueMgDL,
                trend: rate.map(SyaiSensorMonitor.classifyTrend(rate:)) ?? .notDetermined,
                rateOfChangeMgDLPerMinute: rate,
                sequence: own.sequence, rawBaseMgDL: chosen.rawBaseMgDL,
                rawCurrent: chosen.rawCurrent, elapsedSeconds: own.elapsedSeconds,
                condition: chosen.condition, hasBlockingIssue: false,
                source: own.source
            ),
            source: chosen.sequence
        )
    }

    /// `group` is in sequence order.
    static func select(from group: [GlucoseSample]) -> GlucoseSample? {
        select(from: group, tenths: tenths)
    }

    /// The same rule for any record with a value in tenths of mmol/L.
    static func select<Record>(from group: [Record], tenths: (Record) -> Int) -> Record? {
        let usable = group.filter { tenths($0) <= maxUsableTenths }
        guard !usable.isEmpty else { return nil }
        let ranked = usable.sorted { tenths($0) < tenths($1) }
        let median = ranked[ranked.count / 2]
        return usable.last { abs(tenths($0) - tenths(median)) < maxDeviationTenths } ?? median
    }

    /// Sequences restart with a new sensor, so the dates must be a minute apart too.
    private static func isSameSession(_ sample: GlucoseSample, _ own: GlucoseSample) -> Bool {
        let expected = TimeInterval(Int(own.sequence) - Int(sample.sequence)) * 60
        return abs(own.date.timeIntervalSince(sample.date) - expected) < 30
    }

    /// The sensor's own 0.1 mmol/L value, recovered from mg/dL.
    private static func tenths(_ sample: GlucoseSample) -> Int {
        Int((sample.rawBaseMgDL / SyaiGlucoseDecoder.mmolToMgDL * 10).rounded())
    }
}
