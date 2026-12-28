//
//  SyaiPairingServiceTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

@testable import SyaiKit
import XCTest

final class SyaiPairingServiceTests: XCTestCase {
    func testPreparationFallsBackToBindWhenLookupFailsOrReturnsAnotherSensor() async throws {
        let info = DeviceInfo(mac: "AABB", serialNo: "", batchNo: "", deviceType: "", deviceVersion: "V1.7",
                              coefficients: [1], k: 1, b: 0, produceTime: Date(), activeDuration: 1209600, preheatDuration: 0)
        let keys = SyaiKeyGroup(raw: Data([1]))
        let bound = SyaiBoundSensor(deviceInfo: info, keyGroup: keys, activatedAt: nil)
        let materials = SyaiProvisioning(deviceInfo: info, keyGroup: keys)
        for lookup: () throws -> SyaiBoundSensor? in [{ throw URLError(.timedOut) }, { nil }, { bound }] {
            var bindCalls = 0
            let result = try await SyaiPairingService.preparationMaterials(for: "CCDD", lookup: lookup) {
                bindCalls += 1
                return materials
            }
            XCTAssertEqual(result, materials)
            XCTAssertEqual(bindCalls, 1)
        }
        let reused = try await SyaiPairingService.preparationMaterials(for: "aabb", lookup: { bound }) {
            XCTFail("Unexpected bind")
            return materials
        }
        XCTAssertEqual(reused, materials)
    }

    func testPreparationDoesNotReplaceAnInvalidMethodWithAnotherBind() async throws {
        do {
            _ = try await SyaiPairingService.preparationMaterials(for: "AABB") {
                throw SyaiServerCalibrationProvider.ServerError.invalidMethod("bad method")
            } bind: {
                XCTFail("Unexpected bind")
                throw CancellationError()
            }
            XCTFail("Expected failure")
        } catch let SyaiPairingService.Failure.awaitingSensorRecord(message) {
            XCTAssertEqual(message, "bad method")
        }
    }

    func testPreparationStopsOnCancellationOrRevokedSession() async {
        let errors: [Error] = [CancellationError(), URLError(.cancelled), SyaiEnvelopedClient.TransportError.accountLockedOutElsewhere,
                               SyaiEnvelopedClient.TransportError.sessionRejected("AuthFailed_LoginElsewhere")]
        for error in errors {
            do {
                _ = try await SyaiPairingService.preparationMaterials(for: "AABB", lookup: { throw error }) {
                    XCTFail("Unexpected bind")
                    throw error
                }
                XCTFail("Expected failure")
            } catch is CancellationError {
            } catch let error as URLError where error.code == .cancelled {
            } catch SyaiPairingService.Failure.accountLoggedOutElsewhere {
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    /// NFC is off the shipping path, so the dormant-sensor copy must not
    /// suggest tapping the phone.
    func testSensorDormantNeedsNFCDescription() {
        let failure = SyaiPairingService.Failure.sensorDormantNeedsNFC
        XCTAssertEqual(failure.description, "Sensor is out of range or not advertising. Keep it nearby; \(Bundle.main.syaiHostAppName) will keep trying.")
    }

    func testDroppedAfterConnectDescription() {
        let failure = SyaiPairingService.Failure.droppedAfterConnect("peer closed")
        XCTAssertEqual(failure.description, "Lost the connection, reconnecting…")
    }

    /// The bind needs the server-style version; the BLE string wraps it.
    func testDeviceVersionFromFirmwareString() {
        XCTAssertEqual(
            SyaiPairingService.deviceVersion(fromFirmware: "E2.0.3(V1.7.SH22601.3),STDRD "),
            "V1.7.SH22601.3"
        )
        XCTAssertEqual(SyaiPairingService.deviceVersion(fromFirmware: "V1.6.SH22523.3 "), "V1.6.SH22523.3")
        XCTAssertEqual(SyaiPairingService.deviceVersion(fromFirmware: "E2.0.3()"), "E2.0.3()")
    }

    /// The pre-activation and post-bind coefficient sets must agree exactly;
    /// any real difference refuses the sensor.
    func testCoefficientCrossCheck() {
        let set: [Double] = [0.1, 0.5, 18.5, 0, -0.0014, 0.5212, -0.2606, 0.015, 0.95, 0.8, 1.1, 0.05, 172_800, 1]
        XCTAssertTrue(SyaiPairingService.coefficientsMatch(set, set))
        var shifted = set
        shifted[5] += 0.0001
        XCTAssertFalse(SyaiPairingService.coefficientsMatch(set, shifted))
        XCTAssertFalse(SyaiPairingService.coefficientsMatch(set, Array(set.dropLast())))
    }

    /// Only a dropped link or an interrupted write earns another connection.
    func testOnlyLinkFailuresAreRetried() {
        typealias F = SyaiPairingService.Failure
        typealias A = SyaiActivationSequence.ActivationError
        XCTAssertTrue(SyaiPairingService.isRetryableActivationFailure(F.droppedAfterConnect("x")))
        XCTAssertTrue(SyaiPairingService.isRetryableActivationFailure(A.interrupted(at: .duration, "x")))
        XCTAssertFalse(SyaiPairingService.isRetryableActivationFailure(F.unsupportedFirmware("V1.5")))
        XCTAssertFalse(SyaiPairingService.isRetryableActivationFailure(A.missingFrame("duration")))
        XCTAssertFalse(SyaiPairingService.isRetryableActivationFailure(
            SyaiServerCalibrationProvider.ServerError.business(code: "AppDevice_AlreadyUsed")
        ))
    }
}
