//
//  SyaiTelemetryService+Upload.swift
//  SyaiKit
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import Foundation

extension SyaiTelemetryService {
    /// Offline-queue cap: 360 records (~6h at one record/min). Past it the oldest are dropped.
    public static let queueCap = 360

    /// Transport-failure backoff ladder in seconds.
    public static let backoffSeconds: [TimeInterval] = [30, 60, 120, 300]

    /// Test/diagnostic introspection (@testable).
    var pendingCount: Int { queue.count }
    var pendingRecords: [SyaiUploadRecord] { queue }

    /// Enqueue one decoded record for upload. No-op when opted out or already seen.
    /// Also mirrors into the event channel as a `cgm_state` event. Never blocks the caller.
    public func enqueue(_ record: SyaiUploadRecord) {
        guard tier().uploadsGlucose else { return }
        if let sensor = sensorContext(), let account = accountContext() {
            bufferEvent(
                eventType: "flutter_cgm_event",
                eventName: "cgm_state",
                eventInfo: Self.cgmStateEventInfo(record: record, sensor: sensor, account: account),
                account: account
            )
        }
        // Backfill delivers records after newer ones have gone up, so order says nothing.
        guard remember(record) else { return }
        queue.append(record)
        if queue.count > Self.queueCap {
            let dropped = queue.count - Self.queueCap
            queue.removeFirst(dropped)
            logger.warning("upload queue over cap \(Self.queueCap); dropped \(dropped) oldest record(s)")
        }
        // While uploads fail, save with each 5-minute record: backfill won't fetch it again.
        persistQueue(queue, retryTask != nil && record.frontIdx % UInt16(SyaiSpikeFilter.groupSize) == 0)
        // After a failure, wait for the scheduled retry instead of trying on every record.
        if retryTask == nil { kickDrain() }
    }

    /// Final upload before a sensor is ended; returns `true` when nothing is outstanding.
    /// Answers "were readings that *should* have been uploaded left behind?", not "does the
    /// server have every reading?". Below `full` tier there is nothing outstanding by design.
    /// Bounded: each pass must shrink the queue or the loop stops, so teardown is not blocked.
    public func flushBeforeTeardown(timeout: TimeInterval = 10) async -> Bool {
        guard !queue.isEmpty else { return true }
        guard tier().uploadsGlucose else { return false }
        let deadline = Date().addingTimeInterval(timeout)
        while !queue.isEmpty, Date() < deadline {
            let before = queue.count
            kickDrain()
            guard let task = drainTask else { break }
            await task.value
            if queue.count >= before {
                logger.debug("teardown flush made no progress; \(queue.count) record(s) unsynced")
                break
            }
        }
        return queue.isEmpty
    }

    func kickDrain() {
        guard drainTask == nil else {
            drainAgain = true
            return
        }
        drainAgain = false
        drainTask = Task { [weak self] in
            await self?.drain()
        }
    }

    /// One drain pass: upload the backlog as one batched POST. All entries share one `timeAppReceive`.
    private func drain() async {
        defer {
            drainTask = nil
            if drainAgain, retryTask == nil { kickDrain() }
        }
        guard tier().uploadsGlucose else { return }
        guard !queue.isEmpty else { return }
        guard let context = sensorContext() else {
            logger.debug("no active sensor context; \(queue.count) record(s) stay queued")
            return
        }

        // `serverDeviceId` comes from `device/authInfo`, fetched lazily on first upload and then
        // persisted. If it can't be fetched, records stay queued; an id is never fabricated.
        var serverDeviceId = context.serverDeviceId
        if serverDeviceId == nil {
            do {
                let fetched = try await fetchServerDeviceId(context.mac)
                await forwardSessionRotation()
                if let fetched {
                    persistServerDeviceId(fetched)
                    serverDeviceId = fetched
                    logger.debug("authInfo: lazily fetched serverDeviceId=\(fetched)")
                } else {
                    logger.warning("authInfo carried no device id; keeping \(queue.count) record(s) queued")
                    scheduleRetry()
                    return
                }
            } catch {
                await forwardSessionRotation()
                logger.warning("authInfo failed: \(String(describing: error)); keeping \(queue.count) record(s) queued")
                handleTransportFailure()
                return
            }
        }
        guard tier().uploadsGlucose, let deviceId = serverDeviceId else { return }

        // Every record contributes a raw `dataType:1` row. Each 5-minute record also gets a filtered
        // `dataType:2` checkpoint once its five records are in; ones completed late by backfill go
        // first. A multi-record batch shares the newest record's `timeAppReceive`.
        let batch = queue
        let sharedReceiptMs = batch[batch.count - 1].receivedAtMs
        var dataList: [[String: Any]] = []
        dataList.reserveCapacity(batch.count * 2)
        var checkpoints: [UInt16] = []
        func appendCheckpoint(_ point: UInt16) {
            guard !checkpoints.contains(point),
                  var row = checkpoint(point, activatedAtMs: context.activatedAtMs) else { return }
            if batch.count > 1 { row["timeAppReceive"] = NSNumber(value: sharedReceiptMs) }
            dataList.append(row)
            checkpoints.append(point)
        }
        let batchIndices = Set(batch.map(\.frontIdx))
        for point in recentRecords.keys.sorted() where !batchIndices.contains(point) {
            appendCheckpoint(point)
        }
        for record in batch {
            var entry = record.dataListEntry(activatedAtMs: context.activatedAtMs)
            if batch.count > 1 { entry["timeAppReceive"] = NSNumber(value: sharedReceiptMs) }
            dataList.append(entry)
            appendCheckpoint(record.frontIdx)
        }
        let body: [String: Any] = [
            "deviceId": NSNumber(value: deviceId),
            "embeddedSoftVersion": context.embeddedSoftVersion,
            "dataList": dataList
        ]

        do {
            let code = try await sendBatch(body)
            await forwardSessionRotation()
            // applyTierChange / clearQueue may have emptied the queue while
            // the POST was in flight; only mutate when our batch is still
            // intact at the front.
            guard queue.starts(with: batch) else { return }
            finishedCheckpoints.formUnion(checkpoints)
            retryTask?.cancel()
            retryTask = nil
            if code == "OK" || code == "SUCCESS" {
                queue.removeFirst(batch.count)
                persistQueue(queue, batch.count > 1) // a backlog must not go up again after a relaunch
                consecutiveFailures = 0
                logger.debug("uploaded \(batch.count) record(s) (\(dataList.count) entries); code=\(code)")
                if !queue.isEmpty { kickDrain() } // records arrived mid-flight
            } else {
                // Business-code rejection is terminal for the batch; drop rather than spin.
                logger.error("glucose upload rejected code=\(code); dropping \(batch.count) record(s)")
                queue.removeFirst(batch.count)
                persistQueue(queue, batch.count > 1)
                consecutiveFailures = 0
            }
        } catch {
            await forwardSessionRotation()
            logger.warning("glucose upload failed: \(String(describing: error)); \(batch.count) record(s) stay queued")
            handleTransportFailure()
        }
    }

    /// Keeps the record for the checkpoint of its 5-minute group. False if it was already there.
    func remember(_ record: SyaiUploadRecord) -> Bool {
        if let mac = sensorContext()?.mac, mac != recentMac {
            if recentMac != nil { forgetRecentRecords() }
            recentMac = mac
        }
        guard recentRecords[record.frontIdx] == nil else { return false }
        recentRecords[record.frontIdx] = record
        if recentRecords.count > Self.queueCap, let oldest = recentRecords.keys.min() {
            recentRecords[oldest] = nil
            finishedCheckpoints = finishedCheckpoints.filter { $0 > oldest }
        }
        return true
    }

    func forgetRecentRecords() {
        recentRecords.removeAll()
        finishedCheckpoints.removeAll()
        recentMac = nil
    }

    /// The filtered row for a 5-minute record, or nil while its group is incomplete, has no
    /// usable record, or was already sent.
    private func checkpoint(_ point: UInt16, activatedAtMs: Int64) -> [String: Any]? {
        let size = UInt16(SyaiSpikeFilter.groupSize)
        guard point >= size, point % size == 0, !finishedCheckpoints.contains(point),
              let own = recentRecords[point] else { return nil }
        let group = (point - size + 1 ... point).compactMap { recentRecords[$0] }
        guard group.count == SyaiSpikeFilter.groupSize,
              let chosen = SyaiSpikeFilter.select(from: group, tenths: { Int(($0.glucoseMmol * 10).rounded()) })
        else { return nil }
        return own.checkpointDuplicate(activatedAtMs: activatedAtMs, value: chosen)
    }

    private func handleTransportFailure() {
        consecutiveFailures += 1
        persistQueue(queue, true) // spill so a kill doesn't lose the backlog
        scheduleRetry()
    }

    private func scheduleRetry() {
        retryTask?.cancel()
        let delay = Self.backoffSeconds[min(max(consecutiveFailures - 1, 0), Self.backoffSeconds.count - 1)]
        logger.debug("retrying glucose upload in \(Int(delay))s (failure \(consecutiveFailures))")
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.fireRetry()
        }
    }

    private func fireRetry() {
        retryTask = nil
        guard tier().uploadsGlucose else { return }
        kickDrain()
    }
}

public extension SyaiEnvelopedClient {
    /// `POST cgm/security/data/collect/collect/glucose/v2`. Body is `{deviceId, embeddedSoftVersion,
    /// dataList:[…]}` built from `SyaiUploadRecord`s.
    ///
    /// Returns the envelope `code` (defaults to "OK" when absent). The `data:1` payload is an
    /// opaque success ack, not an accepted count.
    ///
    /// Sent to the account's own region: other hosts don't know its token and answer HTTP 401.
    func uploadGlucose(_ body: [String: Any]) async throws -> String {
        guard backend.isConfigured else { throw TransportError.notConfigured }
        try await ensureAccessToken() // gated call: needs a live Authorization token
        let data = try await envelopedPOST(
            url: backend.glucoseUploadURL,
            bodyJSON: try JSONSerialization.data(withJSONObject: body),
            extraHeaders: [:], includeProductModel: false, authed: true
        )
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (root?["code"] as? String) ?? "OK"
    }

    /// Parsed `GET device/authInfo` result: server `id` (upload body's `deviceId`), server `code`,
    /// and the raw decrypted payload (reused by the calibration provider's keyA handling).
    struct SyaiAuthInfo: Sendable {
        /// Server `code` (`OK` on success; e.g. `USER_NOT_BIND_DEVICE`). Surfaced, not thrown.
        public let code: String
        /// `data.id`: numeric server-side device id; nil when absent.
        public let serverDeviceId: Int?
        /// Full decrypted response body.
        public let raw: Data
    }

    /// GET `device/authInfo`. Enveloped body is `{mac, sign}` (`sign`, not `signature`), signed
    /// with the sandwiched-key md5 (`SyaiBackend.signAuthInfo`), and carries the `productModel` header.
    ///
    /// The CGM-prefixed path is correct: the official SDK composes `/cgm/security/app/server/` +
    /// `/device/authInfo` exactly like this. Not yet exercised by the RU logs (uploads were off),
    /// so it is the first call to confirm when forwarding is enabled; a 404 here would mean the
    /// tenant lacks the controller, not that the URL is malformed.
    func authInfo(mac: String) async throws -> SyaiAuthInfo {
        guard backend.isConfigured else { throw TransportError.notConfigured }
        try await ensureAccessToken() // gated call: needs a live Authorization token
        let ts = SyaiBackend.timestampMillis()
        let signature = backend.signAuthInfo(mac: mac, timestamp: ts)
        let data = try await envelopedGET(
            path: "device/authInfo",
            body: ["mac": mac, "sign": signature],
            extraHeaders: ["timestamp": ts],
            includeProductModel: true // carries productModel like validateMac (python reference)
        )
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TransportError.badResponse("authInfo body not JSON")
        }
        let code = (root["code"] as? String) ?? "OK"
        let dataObj = (root["data"] as? [String: Any]) ?? root
        let serverDeviceId = (dataObj["id"] as? NSNumber)?.intValue
        return SyaiAuthInfo(code: code, serverDeviceId: serverDeviceId, raw: data)
    }
}
