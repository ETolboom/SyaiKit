//
//  SyaiBackfillGridTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

@testable import SyaiKit
import XCTest

/// Pins `isOnForwardGrid` — the 5-minute grid every reading is forwarded on,
/// live or backfilled. One shared grid, fixed by the sensor's own sequence,
/// is what keeps the two sources from interleaving a minute apart or landing
/// out of order when a gap is filled just after a fresh reading went out. It
/// also lets SyaiKit run on STOCK Trio with zero GlucoseStorage patches:
/// Trio's backfill dedupe drops any incoming point within 3.5 min of an
/// already-stored one, and `sequence % 5` clears that window.
final class SyaiBackfillGridTests: XCTestCase {
    func testGridKeepsFiveMinuteMultiples() {
        for sequence: UInt16 in [0, 5, 10, 45, 100, 500, 65535] {
            XCTAssertTrue(
                SyaiCGMManager.isOnForwardGrid(sequence: sequence),
                "seq \(sequence) should survive the grid"
            )
        }
    }

    func testGridDropsOffGridSequences() {
        for sequence: UInt16 in [1, 2, 3, 4, 6, 99, 101, 499, 65534] {
            XCTAssertFalse(
                SyaiCGMManager.isOnForwardGrid(sequence: sequence),
                "seq \(sequence) should be thinned out"
            )
        }
    }

    func testGridDensityIsExactlyOneInFive() {
        let kept = (UInt16(0) ... UInt16(999)).filter {
            SyaiCGMManager.isOnForwardGrid(sequence: $0)
        }
        XCTAssertEqual(kept.count, 200)
        // Consecutive kept sequences are exactly 5 minutes apart — no two kept
        // records can ever land inside stock Trio's 3.5-min dedupe window.
        for (a, b) in zip(kept, kept.dropFirst()) {
            XCTAssertEqual(Int(b) - Int(a), 5)
        }
    }
}

/// Pins `backfillRange` — what a gap actually asks the sensor for. The spike
/// filter needs all five records of a point, so off-grid records count. The
/// live frame that triggers the request is excluded: it is already ingested.
final class SyaiBackfillRangeTests: XCTestCase {
    private func range(
        have: UInt16, newest: UInt16, firstRequestable: UInt16 = 30, maxCount: UInt16 = 400,
        held: Set<UInt16> = []
    ) -> (start: UInt16, count: UInt16, remaining: UInt16?)? {
        SyaiCGMManager.backfillRange(
            have: have, newest: newest, firstRequestable: firstRequestable, maxCount: maxCount,
            isHeld: held.contains
        )
    }

    func testContiguousStreamRequestsNothing() {
        XCTAssertNil(range(have: 2905, newest: 2906))
        XCTAssertNil(range(have: 2905, newest: 2909, held: [2906, 2907, 2908]))
    }

    func testAlreadyHaveTheNewestRequestsNothing() {
        XCTAssertNil(range(have: 2905, newest: 2905))
        XCTAssertNil(range(have: 2910, newest: 2905))
    }

    func testSingleOffGridRecordIsRequested() {
        let r = range(have: 3060, newest: 3065, held: [3061, 3062, 3064])
        XCTAssertEqual(r?.start, 3063)
        XCTAssertEqual(r?.count, 1)
        XCTAssertNil(r?.remaining)
    }

    /// A reconnect in the middle of a group: the live record's own group has
    /// to be completed as well, or its point is lost.
    func testGapIncludesTheStartOfTheCurrentGroup() {
        let r = range(have: 3060, newest: 3074)
        XCTAssertEqual(r?.start, 3061)
        XCTAssertEqual(r?.count, 13, "3061…3073")
        XCTAssertNil(r?.remaining)
    }

    func testRequestStopsAtTheLastMissingRecord() {
        let r = range(have: 3060, newest: 3075, held: [3061, 3073, 3074])
        XCTAssertEqual(r?.start, 3062)
        XCTAssertEqual(r?.count, 11, "3062…3072")
    }

    func testWarmupRecordsAreClampedOut() {
        let r = range(have: 5, newest: 61, firstRequestable: 30)
        XCTAssertEqual(r?.start, 30)
        XCTAssertEqual(r?.count, 31, "30…60")
    }

    func testGapEntirelyBelowTheWarmupClampRequestsNothing() {
        XCTAssertNil(range(have: 2, newest: 20, firstRequestable: 30))
    }

    func testWideGapIsChunkedIntoWholeGroups() {
        let r = range(have: 100, newest: 131, maxCount: 18)
        XCTAssertEqual(r?.start, 101)
        XCTAssertEqual(r?.count, 15, "101…115, stopping on a grid index")
        XCTAssertEqual(r?.remaining, 115)

        let next = range(have: 115, newest: 132, maxCount: 18, held: [131])
        XCTAssertEqual(next?.start, 116)
        XCTAssertEqual(next?.count, 15, "116…130")
        XCTAssertNil(next?.remaining)
    }

    func testSaturatedSequencesDoNotTrap() {
        XCTAssertNil(range(have: .max, newest: .max))
        XCTAssertNil(range(have: .max, newest: 0))
        XCTAssertNil(range(have: 0, newest: .max, firstRequestable: .max))
        let r = range(have: 65520, newest: .max)
        XCTAssertEqual(r?.start, 65521)
        XCTAssertEqual(r?.count, 14, "65521…65534")
    }
}

/// Pins the per-firmware chunk size. One history notify packet is 176 B, an
/// 8-byte header plus fixed-width records, and the sensor is only trusted to
/// serve a request that fits in one, because at least one V1.7 build mis-serves
/// a paged response while its header keeps counting correctly.
final class SyaiBackfillChunkSizeTests: XCTestCase {
    func testChunkFitsOneNotifyPacket() {
        let packetBytes = 176
        let usable = packetBytes - SyaiFrameCipher.headerWidth
        for version in ["V1.5", "V1.6", "V1.7"] {
            let recLen = SyaiFrameCipher.recordLength(parseVersion: version)
            let chunk = Int(SyaiCGMManager.maxBackfillRequestCount(parseVersion: version))
            XCTAssertLessThanOrEqual(
                chunk * recLen, usable,
                "\(version): a \(chunk)-record request must not spill into a second packet"
            )
        }
    }

    func testMatchesTheRecordCountsSeenOnTheWire() {
        XCTAssertEqual(SyaiCGMManager.maxBackfillRequestCount(parseVersion: "V1.5"), 18)
        XCTAssertEqual(SyaiCGMManager.maxBackfillRequestCount(parseVersion: "V1.7"), 18)
        XCTAssertEqual(SyaiCGMManager.maxBackfillRequestCount(parseVersion: "V1.6"), 20)
    }

    /// An unknown version must not silently get V1.6's larger chunk: 9-byte
    /// records are the safe assumption for anything we can't identify.
    func testUnknownVersionIsNotGivenTheLargerChunk() {
        let unknown = SyaiCGMManager.maxBackfillRequestCount(parseVersion: "unknown")
        XCTAssertLessThanOrEqual(
            Int(unknown) * 9, 176 - SyaiFrameCipher.headerWidth,
            "an unidentified sensor must still fit one packet at the larger record width"
        )
    }
}
