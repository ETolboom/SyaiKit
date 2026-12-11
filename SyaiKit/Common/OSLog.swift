//
//  OSLog.swift
//  SyaiKit
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import Foundation
import OSLog

public final class SyaiLogger: @unchecked Sendable {
    private let logger: Logger
    private let category: String

    public init(category: String) {
        self.category = category
        logger = Logger(subsystem: "org.loopkit.SyaiKit", category: category)
    }

    public func debug(_ msg: String, file: String = #file, _ function: String = #function, _ line: Int = #line) {
        let message = "\(file.file) - \(function)#\(line): \(msg)"
        logger.debug("\(message, privacy: .public)")
        SyaiLogSink.shared.write(category: category, level: .debug, message: message)
    }

    public func info(_ msg: String, file: String = #file, _ function: String = #function, _ line: Int = #line) {
        let message = "\(file.file) - \(function)#\(line): \(msg)"
        logger.info("\(message, privacy: .public)")
        SyaiLogSink.shared.write(category: category, level: .info, message: message)
    }

    public func warning(_ msg: String, file: String = #file, _ function: String = #function, _ line: Int = #line) {
        let message = "\(file.file) - \(function)#\(line): \(msg)"
        logger.warning("\(message, privacy: .public)")
        SyaiLogSink.shared.write(category: category, level: .warning, message: message)
    }

    public func error(_ msg: String, file: String = #file, _ function: String = #function, _ line: Int = #line) {
        let message = "\(file.file) - \(function)#\(line): \(msg)"
        logger.error("\(message, privacy: .public)")
        SyaiLogSink.shared.write(category: category, level: .error, message: message)
    }
}

/// Hands every log line to the host's device log. Trio only gets the manager
/// after onboarding, so earlier lines are buffered and handed over on attach.
public final class SyaiLogSink: @unchecked Sendable {
    public static let shared = SyaiLogSink()

    public enum Level: String, Sendable {
        case debug = "DEBUG"
        case info = "INFO"
        case warning = "WARNING"
        case error = "ERROR"
    }

    public typealias Sink = (_ category: String, _ level: Level, _ message: String) -> Void

    private struct Pending {
        let date: Date
        let category: String
        let level: Level
        let message: String
    }

    /// Lines kept while no sink is attached. The oldest are dropped first.
    let pendingCapacity: Int

    private let lock = NSLock()
    private weak var owner: AnyObject?
    private var sink: Sink?
    private var pending: [Pending] = []
    private var droppedCount = 0

    init(pendingCapacity: Int = 2000) {
        self.pendingCapacity = pendingCapacity
    }

    /// Routes lines to `sink` until `owner` detaches or goes away, after first
    /// handing it everything logged while nothing was attached.
    public func attach(owner: AnyObject, sink: @escaping Sink) {
        lock.lock()
        self.owner = owner
        self.sink = sink
        let backlog = pending
        let dropped = droppedCount
        pending = []
        droppedCount = 0
        lock.unlock()

        if dropped > 0 {
            sink("LogSink", .warning, "\(dropped) earlier log lines were dropped before logging to the host started")
        }
        for line in backlog {
            sink(line.category, line.level, "[logged \(Self.timestamp(line.date))] \(line.message)")
        }
    }

    public func detach(owner: AnyObject) {
        lock.lock()
        defer { lock.unlock() }
        guard self.owner === owner else { return }
        self.owner = nil
        sink = nil
    }

    public func write(category: String, level: Level, message: String) {
        lock.lock()
        guard owner != nil, let sink else {
            pending.append(Pending(date: Date(), category: category, level: level, message: message))
            let overflow = pending.count - pendingCapacity
            if overflow > 0 {
                pending.removeFirst(overflow)
                droppedCount += overflow
            }
            lock.unlock()
            return
        }
        lock.unlock()
        sink(category, level, message)
    }

    private static func timestamp(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
    }
}

private extension String {
    var file: String { components(separatedBy: "/").last ?? "" }
}
