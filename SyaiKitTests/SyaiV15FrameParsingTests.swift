//
//  SyaiV15FrameParsingTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

@testable import SyaiKit
import XCTest

/// V1.5 windows as read from the vendor app's parser. There is no live V1.5
/// capture yet, so these records are hand-built to pin each window.
final class SyaiV15FrameParsingTests: XCTestCase {
    private let parser = SyaiV15FrameParsing()

    /// `[00 00] ‖ index(2 LE) ‖ d(8)`
    private func framed(_ d: [UInt8], index: UInt16 = 0x0102) -> Data {
        Data([0x00, 0x00, UInt8(index & 0xFF), UInt8(index >> 8)] + d)
    }

    func testWindows() throws {
        // voltage 0x00; runSec high 0x01, low LE 0x9C40; current LE 0x1234; temp LE 0x0E7C
        let record = framed([0x00, 0x01, 0x40, 0x9C, 0x34, 0x12, 0x7C, 0x0E])
        let raw = try parser.rawChannels(fromFramedRecord: record, parseVersion: "V1.5")
        XCTAssertEqual(raw.v0, 4660) // 0x1234
        XCTAssertEqual(raw.v1, 37.08, accuracy: 1e-9) // 0x0E7C / 100
        XCTAssertEqual(raw.v2, 105_536) // 0x01 << 16 | 0x9C40
    }

    /// The high runSec byte sits before the low 16 bits, not after them: a plain
    /// LE24 over `d[1:4]` would give a very different value.
    func testRunSecByteOrder() throws {
        let record = framed([0x00, 0xAA, 0x02, 0x01, 0, 0, 0, 0])
        let raw = try parser.rawChannels(fromFramedRecord: record, parseVersion: "V1.5")
        XCTAssertEqual(raw.v2, Double(0xAA0102))
    }

    func testTemperatureIsSigned() throws {
        let record = framed([0, 0, 0, 0, 0, 0, 0xFF, 0xFF])
        let raw = try parser.rawChannels(fromFramedRecord: record, parseVersion: "V1.5")
        XCTAssertEqual(raw.v1, -0.01, accuracy: 1e-9)
    }

    /// The voltage byte and the frame index don't feed any channel.
    func testVoltageAndIndexAreIgnored() throws {
        let d: [UInt8] = [0x00, 0x00, 0x3C, 0x00, 0x10, 0x00, 0x00, 0x0C]
        var withVoltage = d
        withVoltage[0] = 0xFF
        let a = try parser.rawChannels(fromFramedRecord: framed(d, index: 0), parseVersion: "V1.5")
        let b = try parser.rawChannels(fromFramedRecord: framed(withVoltage, index: 0xFFFF), parseVersion: "V1.5")
        XCTAssertEqual(a, b)
    }

    func testShortRecordThrows() {
        XCTAssertThrowsError(
            try parser.rawChannels(fromFramedRecord: Data(count: 11), parseVersion: "V1.5")
        ) { error in
            guard case SyaiFrameParser.ParseError.shortRecord(11) = error else {
                return XCTFail("expected .shortRecord(11), got \(error)")
            }
        }
    }

    func testOtherVersionsFallThrough() {
        XCTAssertThrowsError(
            try parser.rawChannels(fromFramedRecord: Data(count: 12), parseVersion: "V1.6")
        ) { error in
            guard case SyaiFrameParser.ParseError.notVerified = error else {
                return XCTFail("expected .notVerified, got \(error)")
            }
        }
    }

    /// The production chain reaches the V1.5 parser, and still refuses unknown firmware.
    func testDefaultChainDispatchesV15() throws {
        let chain = SyaiV17FrameParsing(fallback: SyaiV16FrameParsing(fallback: SyaiV15FrameParsing()))
        let record = framed([0x00, 0x01, 0x40, 0x9C, 0x34, 0x12, 0x7C, 0x0E])
        XCTAssertEqual(
            try chain.rawChannels(fromFramedRecord: record, parseVersion: "V1.5"),
            try parser.rawChannels(fromFramedRecord: record, parseVersion: "V1.5")
        )
        XCTAssertThrowsError(
            try chain.rawChannels(fromFramedRecord: record, parseVersion: SyaiFrameParser.unknownParseVersion)
        )
    }

    /// Parsing exists, but V1.5 stays out of the loop until a live sensor confirms it.
    func testV15IsStillGated() {
        XCTAssertFalse(SyaiFrameParser.isVerified(parseVersion: "V1.5"))
    }
}
