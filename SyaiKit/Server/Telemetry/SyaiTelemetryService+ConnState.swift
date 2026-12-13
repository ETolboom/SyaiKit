//
//  SyaiTelemetryService+ConnState.swift
//  SyaiKit
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import Foundation

public extension SyaiTelemetryService {
    /// Report one link transition via `GET device/updateDeviceConnState`. Body is exactly
    /// `{"mac": …}` with no state field; the transition is conveyed by the endpoint itself.
    /// Also buffers a `cgm_connect`/`cgm_disconnect` event. Fire-and-forget: no-op when opted
    /// out or there is no active sensor; failures are log-only.
    ///
    /// Known deployment gap (2026-12-13, RU tenant): the beacon is expected to fail with HTTP 404
    /// and should not be treated as a regression:
    /// - `ru.syai.com/cgm/security/app/server/device/updateDeviceConnState` accepts the route
    ///   (401 without a token) but returns Spring's `{"status":404,"path":"/device/updateDeviceConnState"}`
    ///   once authenticated — the controller is not deployed in this tenant.
    /// - The root path `ru.syai.com/device/updateDeviceConnState` is 503 (Aliyun ALB, no target
    ///   group), so there is no alternate route on the same host.
    /// - The official RU app lists `https://api1.ru.syai.com` as its only host, which currently
    ///   resolves to a dead Yandex ALB (nginx 404 on every path, 503 on `/cgm/...`) behind a
    ///   certificate issued for `ru.syai.com`.
    ///
    /// The companion `cgm_connect`/`cgm_disconnect` tracking events still succeed (200 on
    /// `tracking.syai.com`), so connectivity is not lost. `TODO(ru-v15)`: once Syai deploys the
    /// endpoint, verify it with a real token, then drop this beacon or demote its warning to debug.
    func reportConnState(connected: Bool) {
        guard tier().reportsSensorHealth else { return }
        guard let mac = sensorContext()?.mac else { return }
        if let account = accountContext() {
            bufferEvent(
                eventType: "flutter_cgm_event",
                eventName: connected ? "cgm_connect" : "cgm_disconnect",
                eventInfo: Self.connEventInfo(mac: mac, connected: connected),
                account: account
            )
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.sendConnState(mac)
                self.logger.debug("conn-state reported (mac=\(SyaiRedact.mac(mac)))")
            } catch {
                self.logger.warning("conn-state report failed (ignored): \(String(describing: error))")
            }
            // Re-persist any token rotation the send triggered, same
            // contract as the uploader, success or failure.
            await self.forwardSessionRotation()
        }
    }
}

public extension SyaiEnvelopedClient {
    /// GET `device/updateDeviceConnState`, the conn-state beacon. Body is exactly `{"mac": …}`;
    /// the transition is conveyed by the endpoint, not the payload. It's a GET, not a POST:
    /// a POST returns `{"code":"Error","data":"MethodNotAllowed"}`.
    ///
    /// Currently a no-op on the RU tenant, which answers 404 for this path (see
    /// `reportConnState(connected:)` for the full picture); callers there should treat failures
    /// as expected and log-only.
    func updateDeviceConnState(mac: String) async throws {
        guard backend.isConfigured else { throw TransportError.notConfigured }
        try await ensureAccessToken() // gated call: needs a live Authorization token
        _ = try await envelopedGET(path: "device/updateDeviceConnState", body: ["mac": mac])
    }
}
