//
//  CGMManager+Ingest.swift
//  SyaiKit
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import Foundation
@preconcurrency import LoopKit

extension SyaiCGMManager {
    @MainActor func ingest(_ sample: GlucoseSample) {
        if state.sensorNeedsReplacement {
            logger.debug("sensor marked for replacement; dropping seq=\(sample.sequence) (\(Int(sample.valueMgDL)) mg/dL)")
            return
        }

        let statusBefore = hostStatus
        defer { saveIfDue(after: sample, statusBefore: statusBefore) }

        var sample = sample
        // The frame's arrival instant, captured before `date` is replaced by
        // sensor time. The only thing it is ever used for is spanning the
        // silence since the sensor last spoke; it never dates a reading.
        let receivedAt = sample.date

        // `activatedAt` is normally exact already: captured once, at the
        // moment the activation write reset the sensor's RTC to 0
        // (`SyaiPairingService.swift`), and persisted from then on — nothing
        // needs to re-derive it in the common case. This only fills it in if
        // it's somehow missing, using a realtime frame's own wall-clock
        // receipt time and elapsed-seconds field; backfilled frames' receipt
        // time is "when we requested history", not "when the reading was
        // taken", so it must never feed this.
        var activatedAt = state.activatedAt
        if activatedAt == nil, sample.source == .realtime, let elapsedSeconds = sample.elapsedSeconds {
            activatedAt = sample.date.addingTimeInterval(-elapsedSeconds)
        }

        if let elapsedSeconds = sample.elapsedSeconds, let activatedAt {
            let trueDate = activatedAt.addingTimeInterval(elapsedSeconds)
            sample = GlucoseSample(
                date: trueDate, valueMgDL: sample.valueMgDL, trend: sample.trend,
                rateOfChangeMgDLPerMinute: sample.rateOfChangeMgDLPerMinute,
                sequence: sample.sequence, rawBaseMgDL: sample.rawBaseMgDL,
                rawCurrent: sample.rawCurrent, elapsedSeconds: sample.elapsedSeconds,
                condition: sample.condition, hasBlockingIssue: sample.hasBlockingIssue,
                source: sample.source
            )
        }

        let isWarmupReading = Self.isWarmup(
            elapsedSeconds: sample.elapsedSeconds,
            preheatDuration: state.preheatDuration
        )
        let isExpiredReading = Self.isPastWear(
            elapsedSeconds: sample.elapsedSeconds,
            activeDuration: state.activeDuration
        )
        if !isWarmupReading, !isExpiredReading { recordSample(sample) }

        if sample.source == .realtime {
            hasReadingSinceLaunch = true
            firePendingBackfill(newest: sample.sequence)
        }

        var updated = state

        // Never move the freshness marker backwards for an old backfilled
        // record. Ordered by the sensor's elapsed field rather than by the
        // dates themselves, so nothing here depends on the phone's clock or on
        // `activatedAt` being right.
        // Only a live record can be the newest one, and it updates both halves
        // of the pair together: an elapsed value paired with a receipt instant
        // from a different frame would misstate the age by the difference.
        if sample.source == .realtime,
           let elapsedSeconds = sample.elapsedSeconds,
           elapsedSeconds >= (updated.latestElapsedSeconds ?? -1)
        {
            updated.latestReadingTimestamp = sample.date
            updated.latestElapsedSeconds = elapsedSeconds
            updated.latestElapsedReceivedAt = receivedAt
        }

        // Tracks the newest record we hold *on the grid*, not the newest record
        // full stop: recovery is expressed in the same terms as forwarding, so
        // a grid record we failed to fetch stays inside the request range until
        // it actually arrives. Because it's the newest grid record rather than
        // the oldest missing one, a record the sensor can't produce is dropped
        // as soon as any later grid record lands — the retry is bounded by
        // itself and needs no attempt counter.
        if Self.isOnForwardGrid(sequence: sample.sequence),
           sample.sequence > (updated.lastGridSequence ?? 0)
        {
            updated.lastGridSequence = sample.sequence
        }

        if state.activatedAt == nil, let activatedAt {
            updated.sensors.setActivatedAt(activatedAt)
        }
        setState(updated, save: false)

        updateStatusDetail(nil)

        if isWarmupReading {
            logger.debug("preheat: \(Int(sample.valueMgDL)) mg/dL seq=\(sample.sequence); not forwarding")
            return
        }

        // The sensor keeps streaming past the end of its wear window; those
        // records are beyond what the calibration covers, so like warmup they
        // are dropped here rather than shown or dosed on. The freshness
        // markers above still advance, so a chatty dead sensor doesn't read
        // as signal loss.
        if isExpiredReading {
            logger.debug("past wear: \(Int(sample.valueMgDL)) mg/dL seq=\(sample.sequence); not forwarding")
            return
        }

        if sample.hasBlockingIssue {
            logger.debug("blocking issue: \(Int(sample.valueMgDL)) mg/dL seq=\(sample.sequence); not forwarding")
            holdBack(sample)
            recordForwardingOutcome(
                forSequence: sample.sequence,
                wasForwarded: false,
                skipReason: String(localized: "Sensor reported fault", comment: "sample detail: not-forwarded reason, sensor flagged the reading")
            )
            return
        }

        // Data-plausibility guard (fed post-warmup samples only). `attention`
        // suppresses forwarding while it holds; `broken` latches the sensor as
        // failed, persisted, with no destructive action.
        if let rawCurrent = sample.rawCurrent {
            if let event = plausibilityGuard.record(
                sequence: sample.sequence,
                current: rawCurrent,
                glucoseMmolL: sample.rawBaseMgDL / SyaiGlucoseDecoder.mmolToMgDL
            ) {
                switch event.level {
                case .attention:
                    logger
                        .warning(
                            "implausible data streak (\(event.reason.rawValue)) at seq=\(sample.sequence); suppressing forwarding while it holds"
                        )
                case .broken:
                    logger
                        .error(
                            "implausible data broken tier (\(event.reason.rawValue)) at seq=\(sample.sequence); declaring sensor failed"
                        )
                    markSensorFailed(SyaiSensorFault(kind: .signalImplausible, raw: Data(), receivedAt: sample.date))
                }
            }
        }
        if state.sensorFault != nil {
            holdBack(sample)
            recordForwardingOutcome(
                forSequence: sample.sequence,
                wasForwarded: false,
                skipReason: String(localized: "Sensor declared failed (implausible data)", comment: "sample detail: not-forwarded reason, sensor marked failed")
            )
            return
        }
        if plausibilityGuard.attentionActive {
            updateStatusDetail(String(
                localized: "Sensor data looks wrong, readings paused — if this persists, replace the sensor",
                comment: "Status: implausible data streak"
            ))
            holdBack(sample)
            recordForwardingOutcome(
                forSequence: sample.sequence,
                wasForwarded: false,
                skipReason: String(localized: "Implausible data streak", comment: "sample detail: not-forwarded reason, readings paused")
            )
            return
        }

        // A finished point stays as it is, so a record delivered again can't
        // replace the outcome it already has.
        if let point = SyaiSpikeFilter.point(for: sample.sequence), spikeFilter.isClosed(point) {
            let known = recentSamples.first { $0.sequence == sample.sequence }
            if known?.wasForwarded == false, known?.forwardSkipReason == nil {
                if sample.source == .realtime { reportSensorIssue(at: sample.sequence) }
                recordForwardingOutcome(
                    forSequence: sample.sequence,
                    wasForwarded: false,
                    skipReason: String(localized: "No usable reading", comment: "sample detail: not-forwarded reason, no reading around this point could be used")
                )
            }
            return
        }

        forwardPoint(completedBy: sample)

        // Not picked for its point, or the point isn't complete yet.
        guard let known = recentSamples.first(where: { $0.sequence == sample.sequence }),
              !known.wasForwarded, known.forwardSkipReason == nil
        else { return }
        recordForwardingOutcome(
            forSequence: sample.sequence,
            wasForwarded: false,
            skipReason: Self.isOnForwardGrid(sequence: sample.sequence)
                ? String(localized: "Waiting for nearby readings", comment: "sample detail: not-forwarded reason, the readings needed to check for a spike are not all in yet")
                : String(localized: "Off the 5-min grid", comment: "sample detail: not-forwarded reason, only every 5th reading is sent")
        )
    }

    /// The longest that readings stay in memory only.
    static let maxUnsavedInterval = TimeInterval(forwardGridStep) * 60

    /// What the host shows about the sensor. It only looks again after a save.
    private var hostStatus: [String] {
        [sensorLifecycle.displayName, hasSensorIssue ? "issue" : ""]
    }

    /// Saves once per 5-minute point, as soon as it is sent or held back.
    /// Counting records covers warmup and points that never complete.
    @MainActor private func saveIfDue(after sample: GlucoseSample, statusBefore: [String]) {
        if sample.source == .realtime { unsavedRecords += 1 }
        let pointIsDone = sample.source == .realtime
            && Self.isOnForwardGrid(sequence: sample.sequence)
            && spikeFilter.isClosed(sample.sequence)
        guard pointIsDone || unsavedRecords >= Self.forwardGridStep || hostStatus != statusBefore else { return }
        setState(state)
    }

    /// Drops the 5-minute point of a reading that can't be trusted. Not sent as
    /// display-only, because a host AID may still dose on that.
    @MainActor private func holdBack(_ sample: GlucoseSample) {
        spikeFilter.withhold(pointFor: sample.sequence)
        if sample.source == .realtime { reportSensorIssue(at: sample.sequence) }
    }

    /// Shows the sensor issue, and tells the host AID once per 5-minute point
    /// that there is no usable reading.
    @MainActor private func reportSensorIssue(at sequence: UInt16) {
        hasSensorIssue = true
        guard Self.isOnForwardGrid(sequence: sequence) else { return }
        delegateQueue?.async { [weak self] in
            guard let self else { return }
            self.cgmManagerDelegate?.cgmManager(self, hasNew: .unreliableData)
        }
    }

    /// Forwards the 5-minute point `sample` belongs to, once all five of its
    /// records are in. Points follow the sensor's own counter, not the clock.
    @MainActor private func forwardPoint(completedBy sample: GlucoseSample) {
        guard let point = SyaiSpikeFilter.point(for: sample.sequence),
              let own = recentSamples.first(where: { $0.sequence == point }),
              state.sensorFault == nil, !plausibilityGuard.attentionActive
        else { return }

        let forwarded: GlucoseSample
        switch spikeFilter.resolve(point, from: recentSamples) {
        case .incomplete:
            logger.debug("holding seq=\(point): not all of its five records are in")
            return
        case .unusable:
            logger.warning("no usable record for seq=\(point); not forwarding")
            if own.source == .realtime { reportSensorIssue(at: point) }
            recordForwardingOutcome(
                forSequence: point,
                wasForwarded: false,
                skipReason: String(localized: "No usable reading", comment: "sample detail: not-forwarded reason, no reading around this point could be used")
            )
            return
        case let .value(value, source):
            if let event = plausibilityGuard.recordPoint(
                sequence: point, glucoseMmolL: value.rawBaseMgDL / SyaiGlucoseDecoder.mmolToMgDL
            ) {
                logger.error(
                    "implausible data broken tier (\(event.reason.rawValue)) at seq=\(point); declaring sensor failed"
                )
                markSensorFailed(SyaiSensorFault(kind: .signalImplausible, raw: Data(), receivedAt: own.date))
                if own.source == .realtime { reportSensorIssue(at: point) }
                recordForwardingOutcome(
                    forSequence: point,
                    wasForwarded: false,
                    skipReason: String(localized: "Sensor declared failed (implausible data)", comment: "sample detail: not-forwarded reason, sensor marked failed")
                )
                return
            }
            forwarded = value
            if source != point {
                logger.info(
                    "spike filter: seq=\(point) \(Int(own.valueMgDL)) mg/dL replaced by seq=\(source) \(Int(value.valueMgDL)) mg/dL"
                )
                recordForwardingOutcome(
                    forSequence: point,
                    wasForwarded: false,
                    skipReason: String(localized: "Spike, an earlier reading was sent instead", comment: "sample detail: not-forwarded reason, the reading jumped away from the ones around it")
                )
            }
            recordForwardingOutcome(forSequence: source, wasForwarded: true, skipReason: nil)
        }

        let loopCondition: GlucoseCondition?
        switch forwarded.condition {
        case .belowRange?: loopCondition = .belowRange
        case .aboveRange?: loopCondition = .aboveRange
        case nil: loopCondition = nil
        }

        let newSample = NewGlucoseSample(
            date: forwarded.date,
            quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: forwarded.valueMgDL),
            condition: loopCondition,
            trend: Self.mapTrend(forwarded.trend),
            trendRate: forwarded.rateOfChangeMgDLPerMinute.map {
                LoopQuantity(unit: .milligramsPerDeciliterPerMinute, doubleValue: $0)
            },
            isDisplayOnly: false,
            wasUserEntered: false,
            syncIdentifier: "syai-\(state.mac ?? "unknown")-\(forwarded.sequence)",
            syncVersion: 1,
            device: device
        )

        logger.debug("forwarding to Loop: \(Int(forwarded.valueMgDL)) mg/dL seq=\(forwarded.sequence)")
        var stamped = state

        // Diagnostic only — nothing reads this to make a decision — but kept in
        // sensor order like everything else.
        if forwarded.date > (stamped.latestForwardedToLoopAt ?? .distantPast) {
            stamped.latestForwardedToLoopAt = forwarded.date
        }
        // A live point can be completed by backfill after a newer one went out.
        if forwarded.source != .historicalBackfill,
           forwarded.date > (stamped.latestSample?.date ?? .distantPast)
        {
            stamped.latestSample = forwarded.withForwardingOutcome(wasForwarded: true, skipReason: nil)
            hasSensorIssue = false
        }
        setState(stamped, save: false)

        // Batched by the record that completed the point: the rest of a
        // backfill is still arriving, and goes out with it.
        if sample.source == .historicalBackfill {
            pendingBackfillSamples.append(newSample)
        } else {
            flushPendingBackfill()
            delegateQueue?.async { [weak self] in
                guard let self else { return }
                self.cgmManagerDelegate?.cgmManager(self, hasNew: .newData([newSample]))
            }
        }
    }

    /// Whether a sample sits on the 5-minute forwarding grid (LibreLoop's
    /// `lifeCount % 5` pattern, so no Trio-side patch is needed). The sequence
    /// ticks exactly 1/min from activation, so `% 5` is a 5-min grid fixed by
    /// the sensor itself — the same grid for live and backfilled readings,
    /// which is what keeps the two sources from interleaving. Stock Trio
    /// dedupes incoming backfill against any stored point within 3.5 min, and
    /// every point on this grid clears that window.
    static func isOnForwardGrid(sequence: UInt16) -> Bool {
        sequence % forwardGridStep == 0
    }

    /// One forwarded reading per this many sensor records (1 record = 1 min).
    static let forwardGridStep: UInt16 = 5

    /// Whether a reading was taken during warmup, judged by the sensor's own
    /// elapsed-seconds field rather than `date - activatedAt`: same answer when
    /// the anchor is right, independent of it when it isn't.
    ///
    /// Deliberately not expressed as a sequence range. The record index ticks
    /// from 0 at activation at exactly 60 s on both firmwares, but index 0 is
    /// not at the same offset — measured `60·idx + 60` on V1.6 and
    /// `60·idx + 62` on V1.7 — so a 30-minute preheat ends after index 29 on
    /// one and index 28 on the other. Testing elapsed seconds is right on both
    /// without knowing which. A sensor with no known preheat isn't in warmup:
    /// the durations arrive together with the rest of `DeviceInfo`.
    static func isWarmup(elapsedSeconds: TimeInterval?, preheatDuration: TimeInterval?) -> Bool {
        guard let elapsedSeconds, let preheatDuration else { return false }
        return elapsedSeconds <= preheatDuration
    }

    static func isPastWear(elapsedSeconds: TimeInterval?, activeDuration: TimeInterval?) -> Bool {
        guard let elapsedSeconds, let activeDuration else { return false }
        return elapsedSeconds >= activeDuration
    }

    /// First sequence index worth requesting in a historical backfill.
    /// Warmup-era records do exist on the sensor (idx 0 of a fresh activation
    /// is a real, stored, wildly-wrong ~31 mmol/L record) and are technically
    /// backfillable, but the ingest preheat gate always drops them, so
    /// requesting them just buys airtime for guaranteed-dropped records.
    ///
    /// Index 0 is emitted ~1 min after activation, so `preheatMinutes` is the
    /// first index safely past preheat on either firmware mapping (see
    /// `isWarmup`: the exact boundary is index 29 on V1.6 and 28 on V1.7). One
    /// index conservative on V1.7, which costs nothing: the first point with five
    /// records after warmup is 35 regardless.
    static func firstBackfillableSequence(preheatDuration: TimeInterval) -> UInt16 {
        let first = max(0, preheatDuration / 60)
        return UInt16(min(first, Double(UInt16.max)))
    }

    @MainActor func flushPendingBackfill() {
        guard !pendingBackfillSamples.isEmpty else { return }
        let batch = pendingBackfillSamples
        pendingBackfillSamples.removeAll()
        logger.debug("backfill: flushing \(batch.count) sample(s) to Loop in one batch")
        delegateQueue?.async { [weak self] in
            guard let self else { return }
            self.cgmManagerDelegate?.cgmManager(self, hasNew: .newData(batch))
        }
        setState(state)
    }

    private static func mapTrend(_ trend: GlucoseSample.Trend) -> GlucoseTrend? {
        SyaiGlucoseDisplay.mapTrend(trend)
    }

    /// Records that fit in one history notify packet, which is the largest
    /// request the sensor is trusted to serve. Asking for more makes it page,
    /// and one V1.7 build mis-serves paged responses: the packet headers count
    /// correctly while the bodies replay earlier records, so the readings are
    /// real but attributed to the wrong minutes. Paging is sound by protocol
    /// and works on V1.6, so this is a firmware workaround, not a limit.
    ///
    /// A packet is an 8-byte header plus fixed-width records, capped at 176 B
    /// by the ATT MTU: 18 records on V1.7, 20 on V1.6. Both observed on the
    /// wire. Only a confirmed V1.6 gets the larger count, since 18 fits one
    /// packet at either record width.
    ///
    /// A smaller MTU would invalidate these; `SyaiSensorMonitor` warns if a
    /// request ever pages, and its per-record clock check stops a mis-served
    /// batch from being believed.
    static func maxBackfillRequestCount(parseVersion: String) -> UInt16 {
        parseVersion == "V1.6" ? 20 : 18
    }

    /// The missing records between `have` and `newest`, both excluded.
    /// Off-grid records count too, because the spike filter needs all five.
    /// `remaining` is where the next request continues if one isn't enough.
    static func backfillRange(
        have: UInt16,
        newest: UInt16,
        firstRequestable: UInt16,
        maxCount: UInt16,
        isHeld: (UInt16) -> Bool = { _ in false }
    ) -> (start: UInt16, count: UInt16, remaining: UInt16?)? {
        let step = Int(forwardGridStep)
        guard maxCount >= forwardGridStep else { return nil }
        let first = max(Int(have) + 1, Int(firstRequestable))
        guard first < Int(newest) else { return nil }
        let missing = (first ..< Int(newest)).filter { !isHeld(UInt16($0)) }
        guard let start = missing.first, let last = missing.last else { return nil }
        guard last - start + 1 > Int(maxCount) else {
            return (UInt16(start), UInt16(last - start + 1), nil)
        }
        // Stop on a grid index, so each request completes whole points.
        let end = (start + Int(maxCount) - 1) / step * step
        return (UInt16(start), UInt16(end - start + 1), UInt16(end))
    }

    /// Requests whatever is missing between the newest record we hold and the
    /// live one that just arrived. Returns whether a request went out, so the
    /// caller knows older readings are still inbound.
    @MainActor private func firePendingBackfill(newest: UInt16) {
        // A gap opens two ways — a reconnect, or a frame lost mid-stream — and
        // both look identical from here. `pendingBackfillFrom` only carries the
        // tail of a gap too wide for one request; otherwise the ingest
        // watermark is the newest record we hold.
        // Without one, only the current point's own records are fetched.
        let have = pendingBackfillFrom ?? state.lastGridSequence
            ?? (max(newest, 1) - 1) / Self.forwardGridStep * Self.forwardGridStep
        pendingBackfillFrom = nil
        guard let monitor else {
            logger.debug("backfill: skipped, no live monitor (have=\(have), seq=\(newest))")
            return
        }
        guard let preheat = state.preheatDuration else {
            logger.debug("backfill: skipped, no preheat duration for the current sensor (have=\(have), seq=\(newest))")
            return
        }
        let parseVersion = SyaiFrameParser.parseVersion(
            forDeviceVersion: state.sensors.current()?.deviceInfo.deviceVersion ?? ""
        )
        let held = Set(recentSamples.map(\.sequence))
        guard let range = Self.backfillRange(
            have: have,
            newest: newest,
            firstRequestable: Self.firstBackfillableSequence(preheatDuration: preheat),
            maxCount: Self.maxBackfillRequestCount(parseVersion: parseVersion),
            isHeld: { held.contains($0) || (SyaiSpikeFilter.point(for: $0).map(self.spikeFilter.isClosed) ?? false) }
        ) else {
            logger.debug("backfill: nothing missing at seq=\(newest) (have=\(have))")
            return
        }
        pendingBackfillFrom = range.remaining
        let end = range.start + range.count - 1
        if let remaining = range.remaining {
            logger.debug("backfill: requesting records \(range.start)…\(end) (of \(newest - 1); more queued from \(remaining))")
        } else {
            logger.debug("backfill: requesting records \(range.start)…\(end)")
        }
        Task { [weak self] in
            do {
                try await monitor.requestHistoricalBackfill(fromSequence: range.start, count: range.count)
            } catch {
                self?.logger.debug("historical backfill request failed: \(String(describing: error)); hole stays queued")

                Task { @MainActor in
                    guard let self, self.pendingBackfillFrom == range.remaining else { return }
                    self.pendingBackfillFrom = have
                }
            }
        }
    }
}
