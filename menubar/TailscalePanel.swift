import SwiftUI
struct TailscalePanel: View {
    @ObservedObject var controller: TailscaleController
    var body: some View {
        let state = controller.displayState
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 12) {
                        Image(nsImage: TailscaleController.badge(state)).resizable().frame(width: 28, height: 28)
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Tailscale").font(.system(size: 21, weight: .semibold))
                            Text(state.rawValue).foregroundStyle(
                                state == .connected ? PanelStyle.accent : PanelStyle.muted)
                        }
                        Spacer()
                        if controller.busy || state == .connecting || state == .disconnecting {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: state == .connected ? "checkmark.circle.fill" : "network")
                                .foregroundStyle(state == .connected ? PanelStyle.accent : PanelStyle.muted).font(
                                    .system(size: 25))
                        }
                    }
                    Divider().overlay(Color.white.opacity(0.06))
                    VStack(alignment: .leading, spacing: 7) {
                        Text(controller.snapshot.startUptime != nil ? "VPN ACTIVE TIME" : "TIME CONNECTED").font(
                            .system(size: 11, weight: .semibold)
                        ).foregroundStyle(PanelStyle.muted)
                        Text(controller.snapshot.duration()).font(
                            .system(size: 43, weight: .semibold, design: .rounded)
                        ).monospacedDigit().foregroundStyle(state == .connected ? Color.white : PanelStyle.muted)
                        if state == .connected {
                            Text(
                                controller.snapshot.startUptime != nil
                                    ? "Uses macOS's connection counter; time asleep is excluded."
                                    : "Elapsed time from the connection time reported by macOS."
                            )
                            .font(.system(size: 11)).foregroundStyle(PanelStyle.muted)
                        }
                    }
                    HStack {
                        Button {
                            controller.setConnected(state != .connected)
                        } label: {
                            Label(
                                controller.busy
                                    ? "Updating connection…" : state == .connected ? "Disconnect" : "Connect",
                                systemImage: state == .connected ? "power" : "link"
                            )
                            .font(.system(size: 13, weight: .semibold)).padding(.horizontal, 10).padding(.vertical, 7)
                        }.disabled(controller.busy || !controller.snapshot.canChange)
                        Spacer()
                        if controller.snapshot.fresh && state != .unavailable {
                            Text("Tailscale status verified").font(.system(size: 11)).foregroundStyle(PanelStyle.muted)
                        } else {
                            Label(
                                state == .unavailable ? "Status unavailable" : "Reading out of date",
                                systemImage: "exclamationmark.circle"
                            ).font(.system(size: 11)).foregroundStyle(.orange)
                        }
                    }
                }.padding(22).background(PanelStyle.card, in: RoundedRectangle(cornerRadius: 17))
                if let error = controller.error ?? controller.snapshot.notice {
                    Label(error, systemImage: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 11) {
                    Label("Your existing connection", systemImage: "lock.shield").font(
                        .system(size: 14, weight: .semibold))
                    Text(
                        "Connect and Disconnect use the Tailscale VPN already configured on this Mac. Disconnecting interrupts access to devices on this network."
                    ).font(.system(size: 12)).foregroundStyle(PanelStyle.muted)
                    Text(
                        "The timer reflects the macOS VPN session, which can differ from Tailscale connection time. Remote device availability can vary."
                    ).font(.system(size: 12)).foregroundStyle(PanelStyle.muted)
                }.padding(18).background(PanelStyle.card, in: RoundedRectangle(cornerRadius: 14))
                HStack {
                    Button {
                        controller.refresh()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    Spacer()
                    Button("Open Tailscale") { controller.openTailscale() }
                    Button("Network settings…") { controller.openSettings() }
                }.font(.system(size: 12)).buttonStyle(.plain).foregroundStyle(PanelStyle.accent)
            }
        }
    }
}
struct TailscaleTabBadge: View {
    @ObservedObject var controller: TailscaleController
    var body: some View {
        Image(nsImage: TailscaleController.badge(controller.displayState)).accessibilityLabel(controller.statusSummary)
    }
}
