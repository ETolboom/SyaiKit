//
//  SyaiSettingsView+Status.swift
//  SyaiKitUI
//
//  Copyright (c) 2026 Nightscout Foundation.
//  Licensed under the MIT License. See LICENSE in the project root.
//

import SwiftUI
import SyaiKit
import TesseraUI

extension SyaiSettingsView {
    /// The status area, assembled by TesseraUI's composite.
    ///
    /// The order is the composite's: hero artwork, the lifecycle slot, the
    /// status row, then the kit's notices and its way out. Syai supplies the
    /// artwork and its required fallback, the lifecycle view as a slot, the
    /// notice copy and the end action; the arrangement is no longer assembled
    /// here. Syai's copy, its thresholds and its severity verdicts stay in
    /// Syai.
    ///
    /// Two rows stay outside the composite because it has no slot for them: the
    /// account-locked-out row carries a Sign In action, and the end-sensor row
    /// in flight is progress rather than an action. Both are still Syai's rows,
    /// in the same section.
    @ViewBuilder var statusSection: some View {
        Section {
            DeviceStatusSection(
                status: viewModel.sensorStatus.deviceStatus,
                deviceImage: Image(imageName: "sensor"),
                deviceFallback: Self.sensorArtworkFallback,
                lifecycle: DeviceSlot { sensorLifecycleRow },
                notices: notices,
                endAction: endAction,
                endActionTitle: String(localized: "End Sensor", comment: "end sensor")
            )

            if viewModel.showingEndSensorButton, viewModel.isEndingSensor {
                endSensorInProgressRow
            }

            if viewModel.accountLockedOutElsewhere {
                accountLockedOutRow
            }
        }
    }

    /// The fallback the composite requires. A symbol, so it resolves whether or
    /// not the bundle carries the artwork; the same one `Image(imageName:)` uses
    /// when the asset is missing.
    private static var sensorArtworkFallback: Image {
        Image(systemName: "sensor.tag.radiowaves.forward")
    }

    // MARK: Notices

    private var notices: [DeviceNotice] {
        var notices: [DeviceNotice] = []

        if viewModel.needsOfficialAppClosed {
            notices.append(
                DeviceNotice(
                    id: "official-app",
                    kind: .warning,
                    title: String(localized: "Close the Syai App", comment: "official app connected title"),
                    message: String(
                        localized: "\(Bundle.main.syaiHostAppName) can't reach this sensor yet. It can only talk to one app at a time, so force-quit the official Syai app (swipe it away in the app switcher) to let \(Bundle.main.syaiHostAppName) connect.",
                        comment: "official app connected message (1: appName)"
                    )
                )
            )
        }

        return notices
    }

    // MARK: Slots

    @ViewBuilder private var sensorLifecycleRow: some View {
        switch viewModel.cgmState {
        case .noSensor:
            HStack {
                Text("No sensor paired.", comment: "no sensor").foregroundColor(.secondary)
                Spacer()
            }
        case .connecting:
            HStack {
                SwiftUI.ProgressView()
                Text("Connecting to sensor…", comment: "connecting")
                    .foregroundColor(.secondary)
                    .padding(.leading, 6)
                Spacer()
            }
        case .warmingUp:
            HStack(alignment: .lastTextBaseline) {
                Text("Warming up:", comment: "warming up").foregroundColor(.secondary)
                Spacer()
                Text(String(format: "%.0f", viewModel.sensorWarmupMinutes))
                    .font(.system(size: 28)).fontWeight(.heavy)
                Text("min remaining", comment: "min remaining").foregroundColor(.secondary)
            }
            SwiftUI.ProgressView(value: viewModel.sensorWarmupProgress)
                .scaleEffect(x: 1, y: 4, anchor: .center).padding(.top, 7)
        case .active:
            HStack(alignment: .lastTextBaseline) {
                Text("Sensor expires in:", comment: "expires in").foregroundColor(.secondary)
                Spacer()
                Text(String(format: "%.0f", viewModel.sensorAgeDays))
                    .font(.system(size: 28)).fontWeight(.heavy)
                Text("days", comment: "days").foregroundColor(.secondary)
                Text(String(format: "%.0f", viewModel.sensorAgeHours))
                    .font(.system(size: 28)).fontWeight(.heavy)
                Text("hrs", comment: "hours").foregroundColor(.secondary)
            }
            SwiftUI.ProgressView(value: viewModel.sensorAgeProgress)
                .scaleEffect(x: 1, y: 4, anchor: .center).padding(.top, 7)
        case .expired:
            HStack {
                Text("Sensor expired!", comment: "expired").foregroundColor(guidanceColors.critical)
                Spacer()
            }
            SwiftUI.ProgressView(value: 1)
                .scaleEffect(x: 1, y: 4, anchor: .center).padding(.top, 7)
                .tint(guidanceColors.critical)
        }
    }

    /// The destructive way out, as the composite's slot. While the end command
    /// is in flight there is no action to offer, so the slot is empty and
    /// `endSensorInProgressRow` shows the progress instead.
    private var endAction: (() -> Void)? {
        guard viewModel.showingEndSensorButton, !viewModel.isEndingSensor else { return nil }
        return { viewModel.activeAlert = .endSensorConfirm }
    }

    // MARK: Exceptional cases

    @ViewBuilder private var endSensorInProgressRow: some View {
        HStack {
            Spacer()
            SwiftUI.ProgressView()
            Text(verbatim: viewModel.endSensorStatusText)
                .foregroundColor(.secondary)
            Spacer()
        }
    }

    @ViewBuilder private var accountLockedOutRow: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(guidanceColors.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text("Account Logged Out", comment: "account locked out title")
                    .fontWeight(.heavy).foregroundStyle(.primary)
                Text(
                    "Your Syai account has been forcibly logged out. Telemetry and glucose uploads are paused. Please ensure that you are not signed in elsewhere (e.g. the official Syai app)",
                    comment: "account locked out message"
                )
                .foregroundStyle(.secondary)
            }
            Spacer()
        }
        Button(action: { viewModel.showLogin() }) {
            HStack {
                Spacer()
                Text("Sign In", comment: "account locked out sign in")
                    .font(.body.weight(.semibold))
                Spacer()
            }
            .contentShape(Rectangle())
        }
    }
}
