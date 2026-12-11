//
//  SyaiLogSinkTests.swift
//  SyaiKitTests
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

@testable import SyaiKit
import XCTest

final class SyaiLogSinkTests: XCTestCase {
    private final class Owner {}

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [(category: String, level: SyaiLogSink.Level, message: String)] = []
        var lines: [(category: String, level: SyaiLogSink.Level, message: String)] {
            lock.lock()
            defer { lock.unlock() }
            return _lines
        }

        func record(_ category: String, _ level: SyaiLogSink.Level, _ message: String) {
            lock.lock()
            _lines.append((category, level, message))
            lock.unlock()
        }
    }

    func testLinesGoToTheAttachedSink() {
        let sink = SyaiLogSink()
        let owner = Owner()
        let recorder = Recorder()
        sink.attach(owner: owner, sink: recorder.record)

        sink.write(category: "BLE", level: .error, message: "link dropped")

        XCTAssertEqual(recorder.lines.count, 1)
        XCTAssertEqual(recorder.lines.first?.category, "BLE")
        XCTAssertEqual(recorder.lines.first?.level, .error)
        XCTAssertEqual(recorder.lines.first?.message, "link dropped")
    }

    /// Onboarding logs before the host has the manager; those lines must still
    /// reach the host once it attaches, in order and marked with their time.
    func testLinesLoggedBeforeAttachAreHandedOver() {
        let sink = SyaiLogSink()
        sink.write(category: "Pairing", level: .info, message: "first")
        sink.write(category: "Pairing", level: .error, message: "second")

        let owner = Owner()
        let recorder = Recorder()
        sink.attach(owner: owner, sink: recorder.record)
        sink.write(category: "Pairing", level: .info, message: "third")

        let messages = recorder.lines.map(\.message)
        XCTAssertEqual(messages.count, 3)
        XCTAssertTrue(messages[0].hasPrefix("[logged "))
        XCTAssertTrue(messages[0].hasSuffix("] first"))
        XCTAssertTrue(messages[1].hasSuffix("] second"))
        XCTAssertEqual(recorder.lines[1].level, .error)
        XCTAssertEqual(messages[2], "third")
    }

    func testBacklogIsHandedOverOnlyOnce() {
        let sink = SyaiLogSink()
        sink.write(category: "Pairing", level: .info, message: "early")

        let first = Recorder()
        let owner = Owner()
        sink.attach(owner: owner, sink: first.record)
        let second = Recorder()
        sink.attach(owner: owner, sink: second.record)

        XCTAssertEqual(first.lines.count, 1)
        XCTAssertTrue(second.lines.isEmpty)
    }

    func testBacklogKeepsTheNewestLinesAndReportsTheDrop() {
        let sink = SyaiLogSink(pendingCapacity: 2)
        for i in 1 ... 5 {
            sink.write(category: "C", level: .debug, message: "line \(i)")
        }

        let owner = Owner()
        let recorder = Recorder()
        sink.attach(owner: owner, sink: recorder.record)

        XCTAssertEqual(recorder.lines.count, 3)
        XCTAssertEqual(recorder.lines[0].level, .warning)
        XCTAssertTrue(recorder.lines[0].message.hasPrefix("3 earlier log lines were dropped"))
        XCTAssertTrue(recorder.lines[1].message.hasSuffix("] line 4"))
        XCTAssertTrue(recorder.lines[2].message.hasSuffix("] line 5"))
    }

    /// A manager that goes away stops receiving lines; they're buffered for
    /// the next one instead.
    func testReleasedOwnerStopsTheSink() {
        let sink = SyaiLogSink()
        let recorder = Recorder()
        var owner: Owner? = Owner()
        sink.attach(owner: owner!, sink: recorder.record)
        owner = nil

        sink.write(category: "C", level: .info, message: "after release")
        XCTAssertTrue(recorder.lines.isEmpty)

        let next = Recorder()
        let nextOwner = Owner()
        sink.attach(owner: nextOwner, sink: next.record)
        XCTAssertEqual(next.lines.count, 1)
        XCTAssertTrue(next.lines[0].message.hasSuffix("] after release"))
    }

    func testDetachOnlyAppliesToTheCurrentOwner() {
        let sink = SyaiLogSink()
        let owner = Owner()
        let recorder = Recorder()
        sink.attach(owner: owner, sink: recorder.record)

        sink.detach(owner: Owner())
        sink.write(category: "C", level: .info, message: "still attached")
        XCTAssertEqual(recorder.lines.count, 1)

        sink.detach(owner: owner)
        sink.write(category: "C", level: .info, message: "detached")
        XCTAssertEqual(recorder.lines.count, 1)
    }

    func testLoggerWritesThroughTheSharedSink() {
        let owner = Owner()
        let recorder = Recorder()
        SyaiLogSink.shared.attach(owner: owner, sink: recorder.record)
        defer { SyaiLogSink.shared.detach(owner: owner) }

        SyaiLogger(category: "SinkTest").warning("hello")

        let line = recorder.lines.last { $0.category == "SinkTest" }
        XCTAssertEqual(line?.level, .warning)
        XCTAssertTrue(line?.message.hasSuffix(": hello") ?? false)
    }
}
