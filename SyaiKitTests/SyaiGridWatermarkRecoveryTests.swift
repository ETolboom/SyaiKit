//
//  SyaiGridWatermarkRecoveryTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

@testable import SyaiKit
import XCTest

/// Pins the grid watermark carried across a same-sensor re-adoption. After a
/// sensor is marked failed and then re-adopted through the bound-sensor flow,
/// its sequence counter continues where it left off. Keeping the last
/// forwarded grid sequence lets ingest see and backfill the hole opened while
/// the sensor was faulted. A different sensor or a new activation must start
/// with no watermark.
final class SyaiGridWatermarkRecoveryTests: XCTestCase {
    private let mac = "AABBCCDDEEFF"
    private let activatedAt = Date(timeIntervalSince1970: 1_797_178_639.574)

    private func sensor(mac: String = "AABBCCDDEEFF", activatedAt: Date?) -> SyaiBoundSensor {
        let deviceInfo = DeviceInfo(
            mac: mac, serialNo: "SER1", batchNo: "BATCH", deviceType: "X1",
            deviceVersion: "V1.5.S2428.1", coefficients: Calibration.appDefaultCoefficientsFixture,
            k: 1, b: 1, produceTime: Date(timeIntervalSince1970: 1_700_000_000),
            activeDuration: 14 * 24 * 3600, preheatDuration: 1800
        )
        return SyaiBoundSensor(
            deviceInfo: deviceInfo,
            keyGroup: SyaiKeyGroup(raw: Data(repeating: 0x0F, count: 96)),
            activatedAt: activatedAt
        )
    }

    func testSameSensorSameActivationCarriesPreviousGridWatermark() {
        XCTAssertEqual(
            SyaiCGMManager.retainedGridSequence(
                previousMAC: mac,
                previousActivatedAt: activatedAt,
                previousLastGridSequence: 10_745,
                adopting: sensor(activatedAt: activatedAt)
            ),
            10_745
        )
    }

    /// The server stores activation time cut to whole milliseconds, while the
    /// locally persisted activation time keeps full sub-millisecond precision.
    func testServerMillisecondTruncationStillCarriesPreviousGridWatermark() {
        let stored = Date(timeIntervalSince1970: 1_797_178_639.574_321)
        let server = Date(timeIntervalSince1970: 1_797_178_639.574)
        XCTAssertEqual(
            SyaiCGMManager.retainedGridSequence(
                previousMAC: mac,
                previousActivatedAt: stored,
                previousLastGridSequence: 10_745,
                adopting: sensor(activatedAt: server)
            ),
            10_745
        )
    }

    func testActivationOneSecondApartGetsNoWatermark() {
        XCTAssertNil(
            SyaiCGMManager.retainedGridSequence(
                previousMAC: mac,
                previousActivatedAt: activatedAt,
                previousLastGridSequence: 10_745,
                adopting: sensor(activatedAt: activatedAt.addingTimeInterval(1))
            )
        )
    }

    func testDifferentSensorGetsNoWatermark() {
        XCTAssertNil(
            SyaiCGMManager.retainedGridSequence(
                previousMAC: "112233445566",
                previousActivatedAt: activatedAt,
                previousLastGridSequence: 10_745,
                adopting: sensor(activatedAt: activatedAt)
            )
        )
    }

    func testSameSensorNewActivationGetsNoWatermark() {
        XCTAssertNil(
            SyaiCGMManager.retainedGridSequence(
                previousMAC: mac,
                previousActivatedAt: activatedAt,
                previousLastGridSequence: 10_745,
                adopting: sensor(activatedAt: activatedAt.addingTimeInterval(60))
            )
        )
    }

    func testMissingPreviousActivationGetsNoWatermark() {
        XCTAssertNil(
            SyaiCGMManager.retainedGridSequence(
                previousMAC: mac,
                previousActivatedAt: nil,
                previousLastGridSequence: 10_745,
                adopting: sensor(activatedAt: activatedAt)
            )
        )
    }

    func testMissingSensorActivationGetsNoWatermark() {
        XCTAssertNil(
            SyaiCGMManager.retainedGridSequence(
                previousMAC: mac,
                previousActivatedAt: activatedAt,
                previousLastGridSequence: 10_745,
                adopting: sensor(activatedAt: nil)
            )
        )
    }

    func testNoPreviousWatermarkStaysNil() {
        XCTAssertNil(
            SyaiCGMManager.retainedGridSequence(
                previousMAC: mac,
                previousActivatedAt: activatedAt,
                previousLastGridSequence: nil,
                adopting: sensor(activatedAt: activatedAt)
            )
        )
    }
}
