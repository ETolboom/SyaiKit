//
//  SyaiTransportTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import CoreBluetooth
import CryptoKit
@testable import SyaiKit
import XCTest

/// Unit tests for the pure (radio-free) logic of `SyaiBLE`: the
/// ECDH/key math, keyA→keyGroup unwrap, frame decrypt/split, version dispatch, the
/// dosing-safety seam, and the confirmed GATT constants.
final class SyaiTransportTests: XCTestCase {
    static func hex(_ s: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            out.append(UInt8(s[i ..< j], radix: 16)!)
            i = j
        }
        return out
    }

    func testSessionKeyIsOddBytesOfSharedSecret() {
        // secretX = 00 01 02 … 1F → odd-indexed bytes {01,03,…,1F} (16 bytes).
        let secretX = Data((0 ..< 32).map { UInt8($0) })
        let key = SyaiBLEAuthV2.sessionKey(fromSharedSecretX: secretX)
        XCTAssertEqual(key.count, 16)
        XCTAssertEqual([UInt8](key), (0 ..< 16).map { UInt8($0 * 2 + 1) })
    }

    func testKeyGroupSlicing() throws {
        // 96-byte group: byte value = 16*keyIndex + offset, so key(i) is all `16*i + j`.
        var raw = Data()
        for i in 0 ..< 6 { for j in 0 ..< 16 { raw.append(UInt8(16 * i + j)) } }
        let group = SyaiKeyGroup(raw: raw)
        let k2 = try SyaiBLEAuthV2.key(2, in: group)
        XCTAssertEqual([UInt8](k2), (0 ..< 16).map { UInt8(32 + $0) })
        // idx wraps mod 6.
        XCTAssertEqual(try SyaiBLEAuthV2.key(8, in: group), try SyaiBLEAuthV2.key(2, in: group))
    }

    func testKeyGroupBadLengthThrows() {
        XCTAssertThrowsError(try SyaiBLEAuthV2.key(0, in: SyaiKeyGroup(raw: Data(count: 32))))
    }

    func testMacBytes() {
        XCTAssertEqual(
            [UInt8](SyaiBLEAuthV2.macBytes("001122334455")),
            [0x00, 0x11, 0x22, 0x33, 0x44, 0x55]
        )
    }

    func testAppSignaturePreimageOrder() {
        // cx ‖ MAC ‖ pubX ‖ pubY ‖ currentTimeRaw — cx first.
        let sig = SyaiBLEAuthV2.appSignature(
            cx: Data([1]), mac: Data([2]), pubX: Data([3]), pubY: Data([4]), currentTimeRaw: Data([5])
        )
        let expected = Data(SHA256.hash(data: Data([1, 2, 3, 4, 5])))
        XCTAssertEqual(sig, expected)
    }

    /// Builds a real AES-256-ECB/PKCS7 `keyA` ciphertext under the same KDF
    /// `parseKeyGroup` derives internally, so these tests exercise the actual
    /// CommonCrypto round-trip rather than an injected fake.
    private func encryptedKeyA(
        plaintext: Data,
        respMac: String,
        produceTimeRaw: Int64,
        glucoseSecretKey: String
    ) throws -> String {
        let key = SyaiCoefficientDecipher.deriveKey(
            glucoseSecretKey: glucoseSecretKey, coeffUpdateTime: produceTimeRaw, mac: respMac
        )
        return try AESECB().encryptECB_PKCS7(plaintext, keyUTF8: key).base64EncodedString()
    }

    func testParseKeyGroupUnwraps96Bytes() throws {
        let ninetySix = Data((0 ..< 96).map { UInt8($0) })
        let keyA = try encryptedKeyA(
            plaintext: ninetySix,
            respMac: "001122334455",
            produceTimeRaw: 1_700_000_000_000,
            glucoseSecretKey: "SECRETKEY0000000"
        )
        let body: [String: Any] = ["keyA": keyA]
        let group = try SyaiServerCalibrationProvider.parseKeyGroup(
            body: body, respMac: "001122334455", produceTimeRaw: 1_700_000_000_000,
            glucoseSecretKey: "SECRETKEY0000000"
        )
        XCTAssertEqual(group.raw, ninetySix)
    }

    /// The decrypted keyA plaintext is a 192-char ASCII hex string of the 96 key bytes,
    /// not raw bytes. The beta run failed here ("keyA plaintext 192B, expected 96")
    /// before this was handled.
    func testParseKeyGroupUnwraps192HexPlaintext() throws {
        let ninetySix = Data((0 ..< 96).map { UInt8($0) })
        let hexString = ninetySix.map { String(format: "%02X", $0) }.joined()
        XCTAssertEqual(hexString.count, 192)
        let keyA = try encryptedKeyA(
            plaintext: Data(hexString.utf8),
            respMac: "001122334455",
            produceTimeRaw: 1_700_000_000_000,
            glucoseSecretKey: "SECRETKEY0000000"
        )
        let body: [String: Any] = ["keyA": keyA]
        let group = try SyaiServerCalibrationProvider.parseKeyGroup(
            body: body, respMac: "001122334455", produceTimeRaw: 1_700_000_000_000,
            glucoseSecretKey: "SECRETKEY0000000"
        )
        XCTAssertEqual(group.raw, ninetySix)
    }

    func testParseKeyGroupRejectsNonHex192Plaintext() throws {
        let keyA = try encryptedKeyA(
            plaintext: Data(repeating: 0x21, count: 192),
            respMac: "001122334455",
            produceTimeRaw: 1_700_000_000_000,
            glucoseSecretKey: "SECRETKEY0000000"
        )
        let body: [String: Any] = ["keyA": keyA]
        XCTAssertThrowsError(try SyaiServerCalibrationProvider.parseKeyGroup(
            body: body, respMac: "001122334455", produceTimeRaw: 1_700_000_000_000,
            glucoseSecretKey: "SECRETKEY0000000"
        ))
    }

    func testParseKeyGroupRejectsWrongLength() throws {
        let keyA = try encryptedKeyA(
            plaintext: Data(count: 80),
            respMac: "001122334455",
            produceTimeRaw: 1_700_000_000_000,
            glucoseSecretKey: "SECRETKEY0000000"
        )
        let body: [String: Any] = ["keyA": keyA]
        XCTAssertThrowsError(try SyaiServerCalibrationProvider.parseKeyGroup(
            body: body, respMac: "001122334455", produceTimeRaw: 1_700_000_000_000,
            glucoseSecretKey: "SECRETKEY0000000"
        ))
    }

    func testRecordLength() {
        XCTAssertEqual(SyaiFrameCipher.recordLength(parseVersion: "V1.7"), 9)
        XCTAssertEqual(SyaiFrameCipher.recordLength(parseVersion: "V1.5"), 8)
    }

    /// V1.5's 8-byte record is not the V1.6 layout: voltage is d[0], runtime
    /// is mixed-endian at d[1..4], current is LE16 at d[4..6], temperature is
    /// LE16 at d[6..8] / 100.
    func testV15FrameLayout() throws {
        let framed = Data([
            0x00, 0x00, 0x05, 0x00, // [00 00] ‖ index 5 LE
            0x1F, 0x00, 0x10, 0x0E, // voltage 31, runtime 3600
            0x39, 0x30, 0xB2, 0x0C, // current 12345, temperature 32.50
        ])
        let raw = try SyaiV15FrameParsing().rawChannels(
            fromFramedRecord: framed, parseVersion: "V1.5"
        )
        XCTAssertEqual(raw.v0, 12_345)
        XCTAssertEqual(raw.v1, 32.5, accuracy: 1e-9)
        XCTAssertEqual(raw.v2, 3_600)
    }

    /// V1.5's temperature window is signed: 0xFFFF is -0.01 °C, not 655.35.
    func testV15TemperatureIsSigned() throws {
        let framed = Data([
            0x00, 0x00, 0x05, 0x00, // [00 00] ‖ index 5 LE
            0x1F, 0x00, 0x10, 0x0E, // voltage 31, runtime 3600
            0x39, 0x30, 0xFF, 0xFF, // current 12345, temperature -0.01
        ])
        let raw = try SyaiV15FrameParsing().rawChannels(
            fromFramedRecord: framed, parseVersion: "V1.5"
        )
        XCTAssertEqual(raw.v1, -0.01, accuracy: 1e-9)
    }

    /// Real V1.5 frame from the 2026-12-13 bench log (old sensor, seq=19863).
    /// `d[1]` is non-zero only after ~18 hours of wear, so it catches a wrong
    /// mixed byte order for the runtime field.
    func testRealV15FrameWithNonZeroRuntimeHighByte() throws {
        // [RPNFIX] seq=19863 ver=V1.5 raw=0000974d1e12a22f1033c30c src=rt
        // v0=13072 v1=32.67 v2=1191842
        let framed = Data(Self.hex("0000974d1e12a22f1033c30c"))
        let raw = try SyaiFrameParser.defaultFrameParsing.rawChannels(
            fromFramedRecord: framed, parseVersion: "V1.5"
        )
        XCTAssertEqual(raw.v0, 13_072)
        XCTAssertEqual(raw.v1, 32.67, accuracy: 1e-9)
        XCTAssertEqual(raw.v2, 1_191_842)
    }

    func testV15ShortRecordIsRejected() {
        XCTAssertThrowsError(
            try SyaiV15FrameParsing().rawChannels(
                fromFramedRecord: Data(count: 11), parseVersion: "V1.5"
            )
        ) { error in
            guard case SyaiFrameParser.ParseError.shortRecord(11) = error else {
                return XCTFail("expected .shortRecord(11), got \(error)")
            }
        }
    }

    func testSplitProducesFramedRecords() throws {
        // 8-byte header `00 00 00 00 ‖ baseIndex LE16 (=5) ‖ flags(2)`,
        // then two 9-byte records plus an all-zero padding slot, which is skipped.
        var org = Data([0x00, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00])
        org.append(Data((0 ..< 9).map { UInt8($0) }))
        org.append(Data((9 ..< 18).map { UInt8($0) }))
        org.append(Data(repeating: 0x00, count: 9))
        let records = try SyaiFrameCipher.split(org: org, recLen: 9)
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records[0].index, 5)
        XCTAssertEqual(records[1].index, 6)
        // framed = [00 00] ‖ index(2 LE) ‖ data(9) = 13 bytes.
        XCTAssertEqual(records[0].framed.count, 13)
        XCTAssertEqual([UInt8](records[0].framed.prefix(4)), [0x00, 0x00, 0x05, 0x00])
        XCTAssertEqual([UInt8](records[0].framed.suffix(9)), (0 ..< 9).map { UInt8($0) })
    }

    func testAESRoundTripRawKey() throws {
        let aes = AESECB()
        let key = Data((0 ..< 16).map { UInt8($0) })
        let block = Data(repeating: 0x5A, count: 16)
        let ct = try aes.encryptECB(block, key: key, padding: false)
        XCTAssertEqual(try aes.decryptECB(ct, key: key, padding: false), block)
        let short = Data([0x06])
        let ctp = try aes.encryptECB(short, key: key, padding: true)
        XCTAssertEqual(try aes.decryptECB(ctp, key: key, padding: true), short)
    }

    func testParseVersionDispatch() {
        XCTAssertEqual(SyaiFrameParser.parseVersion(forDeviceVersion: "E2.0.1(V1.7.SH22537.1)"), "V1.7")
        XCTAssertEqual(SyaiFrameParser.parseVersion(forDeviceVersion: "x V1.6 y"), "V1.6")
        XCTAssertEqual(SyaiFrameParser.parseVersion(forDeviceVersion: "unknown"), "unknown")
        XCTAssertEqual(SyaiFrameParser.parseVersion(forDeviceVersion: "E2.1.0(V1.8.SH30101.1)"), "V1.7")
        XCTAssertEqual(SyaiFrameParser.parseVersion(forDeviceVersion: "E3.0.0(V2.0.SH30101.1)"), "V1.7")
        XCTAssertEqual(SyaiFrameParser.parseVersion(forDeviceVersion: "V1.5.S2428.1,STDRD"), "V1.5")
        XCTAssertEqual(SyaiFrameParser.parseVersion(forDeviceVersion: "E1.0.0(V1.5.SH20101.1)"), "V1.5")
        XCTAssertEqual(SyaiFrameParser.parseVersion(forDeviceVersion: "E1.0.0(V1.5.SH2446.1)"), "V1.5")
        XCTAssertEqual(SyaiFrameParser.parseVersion(forDeviceVersion: "E2.2.0(V1.9.SH30101.1)"), "unknown")
    }

    /// V1.5 is verified against the official app and is supported alongside
    /// the earlier verified layouts.
    func testSupportedParseVersions() {
        XCTAssertTrue(SyaiFrameParser.isSupported(parseVersion: "V1.5"))
        XCTAssertTrue(SyaiFrameParser.isSupported(parseVersion: "V1.6"))
        XCTAssertTrue(SyaiFrameParser.isSupported(parseVersion: "V1.7"))
        XCTAssertFalse(SyaiFrameParser.isSupported(parseVersion: "V1.9"))
        XCTAssertFalse(SyaiFrameParser.isSupported(parseVersion: "unknown"))
    }

    /// `parseVersion` only maps explicit known firmware prefixes, so unknown
    /// or newer firmware must be refused rather than decoded with V1.5.
    func testV15SupportRequiresExplicitV15Firmware() {
        XCTAssertTrue(SyaiFrameParser.isSupported(deviceVersion: "V1.5.S2428.1,STDRD"))
        XCTAssertTrue(SyaiFrameParser.isSupported(deviceVersion: "E1.0.0(V1.5.SH2446.1)"))
        XCTAssertTrue(SyaiFrameParser.isSupported(deviceVersion: "E1.0.0(V1.5.SH20101.1)"))
        XCTAssertTrue(SyaiFrameParser.isSupported(deviceVersion: "x V1.6 y"))
        XCTAssertTrue(SyaiFrameParser.isSupported(deviceVersion: "E2.0.1(V1.7.SH22537.1)"))
        XCTAssertTrue(SyaiFrameParser.isSupported(deviceVersion: "E2.1.0(V1.8.SH30101.1)"))
        XCTAssertTrue(SyaiFrameParser.isSupported(deviceVersion: "E3.0.0(V2.0.SH30101.1)"))
        XCTAssertFalse(SyaiFrameParser.isSupported(deviceVersion: "unknown"))
        XCTAssertFalse(SyaiFrameParser.isSupported(deviceVersion: "E2.2.0(V1.9.SH30101.1)"))
        XCTAssertFalse(SyaiFrameParser.isSupported(deviceVersion: "E3.1.0(V2.1.SH30101.1)"))
    }

    /// V1.5 must be reachable through the production parser chain, and the
    /// chain must still route the verified layouts correctly.
    func testDefaultFrameParsingRoutesAllSupportedVersions() throws {
        let v15 = Data([
            0x00, 0x00, 0x05, 0x00,
            0x1F, 0x00, 0x10, 0x0E,
            0x39, 0x30, 0xB2, 0x0C,
        ])
        let v15Raw = try SyaiFrameParser.defaultFrameParsing.rawChannels(
            fromFramedRecord: v15, parseVersion: "V1.5"
        )
        XCTAssertEqual(v15Raw.v0, 12_345)
        XCTAssertEqual(v15Raw.v1, 32.5, accuracy: 1e-9)
        XCTAssertEqual(v15Raw.v2, 3_600)

        let timeAndTemp = UInt32(3_600) | (UInt32(328) << 22)
        let v16 = Data([
            0x00, 0x00, 0x05, 0x00,
            0x39, 0x30, 0x00, 0x00,
            UInt8(timeAndTemp & 0xFF),
            UInt8((timeAndTemp >> 8) & 0xFF),
            UInt8((timeAndTemp >> 16) & 0xFF),
            UInt8((timeAndTemp >> 24) & 0xFF),
        ])
        let v16Raw = try SyaiFrameParser.defaultFrameParsing.rawChannels(
            fromFramedRecord: v16, parseVersion: "V1.6"
        )
        XCTAssertEqual(v16Raw.v0, 12_345)
        XCTAssertEqual(v16Raw.v1, 32.8, accuracy: 1e-9)
        XCTAssertEqual(v16Raw.v2, 3_600)

        let v17 = Data([
            0x00, 0x00, 0x05, 0x00,
            0x39, 0x30, 0x00, // current 12345
            0x00, 0x40, 0x38, 0x00, // runtime 3600 << 2
            0xD0, 0x0C, // temperature 32.80
        ])
        let v17Raw = try SyaiFrameParser.defaultFrameParsing.rawChannels(
            fromFramedRecord: v17, parseVersion: "V1.7"
        )
        XCTAssertEqual(v17Raw.v0, 12_345)
        XCTAssertEqual(v17Raw.v1, 32.8, accuracy: 1e-9)
        XCTAssertEqual(v17Raw.v2, 3_600)
    }

    /// The V1.5 fallback must never become a catch-all decoder for unknown
    /// versions; only an explicit V1.5 parse version may use its layout.
    func testDefaultChainRejectsUnknownParseVersion() {
        XCTAssertThrowsError(
            try SyaiFrameParser.defaultFrameParsing.rawChannels(
                fromFramedRecord: Data(count: 13), parseVersion: "V1.9"
            )
        ) { error in
            guard case SyaiFrameParser.ParseError.notVerified = error else {
                return XCTFail("expected .notVerified, got \(error)")
            }
        }
    }

    /// Firmware newer than the known profiles must not pass the connection gate.
    func testNewerFirmwareIsNotSupported() {
        for version in ["E2.2.0(V1.9.SH30101.1)", "E3.1.0(V2.1.SH30101.1)", "E4.0.0(V3.0.SH30101.1)"] {
            XCTAssertFalse(SyaiFrameParser.isSupported(deviceVersion: version), version)
        }
    }

    func testUnverifiedParsingIsAHardSeam() {
        // The dosing safety gate: no verified parser → no glucose, ever.
        XCTAssertThrowsError(
            try SyaiUnverifiedFrameParsing().rawChannels(fromFramedRecord: Data(count: 13), parseVersion: "V1.7")
        ) { error in
            guard case SyaiFrameParser.ParseError.notVerified = error else {
                return XCTFail("expected .notVerified, got \(error)")
            }
        }
    }

    func testAdvertisedMACDropsCompanyID() {
        let mfg = Data([0xAB, 0xCD, 0x00, 0x11, 0x22, 0x33, 0x44, 0x55])
        XCTAssertEqual(SyaiBLECentral.advertisedMAC(fromManufacturerData: mfg), "001122334455")
        XCTAssertNil(SyaiBLECentral.advertisedMAC(fromManufacturerData: Data([0x01])))
    }

    func testGATTConstants() {
        XCTAssertEqual(SyaiGATT.cgmService, CBUUID(string: "181F"))
        XCTAssertEqual(SyaiGATT.currentTime, CBUUID(string: "2A2B"))
        XCTAssertEqual(SyaiGATT.ctlDevice, CBUUID(string: "6aa799b6-b374-4148-8f36-6d440c0ec203"))
        XCTAssertEqual(SyaiGATT.cmd, CBUUID(string: "d78d0706-c775-448d-8a78-01215e7c2e11"))
    }

    /// Renders characteristics by name. Pin the ones the auth + activation sequences
    /// touch, plus the fallback.
    func testGATTCharacteristicNames() {
        XCTAssertEqual(SyaiGATT.name(for: SyaiGATT.ctlDevice), "ctlDevice")
        XCTAssertEqual(SyaiGATT.name(for: SyaiGATT.authHost), "authHost")
        XCTAssertEqual(SyaiGATT.name(for: SyaiGATT.authDev), "authDev")
        XCTAssertEqual(SyaiGATT.name(for: SyaiGATT.authFlag), "authFlag")
        XCTAssertEqual(SyaiGATT.name(for: SyaiGATT.cmd), "cmd")
        XCTAssertEqual(SyaiGATT.name(for: SyaiGATT.activeDuration), "activeDuration")
        XCTAssertEqual(SyaiGATT.name(for: SyaiGATT.newGlucose), "newGlucose")
        XCTAssertEqual(
            SyaiGATT.name(for: CBUUID(string: "FFFF")),
            "FFFF",
            "unknown UUIDs fall back to their CBUUID string"
        )
    }

    /// The dump's hex rendering is the lowercase no-separator form, so log lines
    /// diff cleanly against captures.
    func testDiagnosticsHexRendering() {
        XCTAssertEqual(SyaiDiagnostics.hex(Data([0x08, 0x19, 0x1A, 0x04, 0x06])), "08191a0406")
        XCTAssertEqual(SyaiDiagnostics.hex(Data()), "")
    }

    /// Verbose BLE logging is opt-in in every build. Restores the key afterwards —
    /// it's process-wide UserDefaults.
    func testDiagnosticsGates() {
        let defaults = UserDefaults.standard
        let verboseKey = "SyaiDiagnostics.verboseBLELogging"
        let priorVerbose = defaults.object(forKey: verboseKey)
        defer {
            if let priorVerbose { defaults.set(priorVerbose, forKey: verboseKey) }
            else { defaults.removeObject(forKey: verboseKey) }
        }

        defaults.removeObject(forKey: verboseKey)
        XCTAssertFalse(SyaiDiagnostics.verboseBLELogging, "extra BLE/wire chatter is opt-in")
    }
}
