import AppKit
import SwiftUI

struct BatteryPanel: View {
    @ObservedObject var controller: BatteryController
    @State private var information = false
    @State private var activity = false
    @State private var devices = false
    private let muted = Color(white: 0.57)
    private var level: Int? { controller.snapshot?.fresh == true ? controller.snapshot?.percent : nil }
    private var accent: Color {
        (level ?? 100) <= 10 ? .red : (level ?? 100) <= 25 ? .orange : Color(red: 0.1, green: 0.77, blue: 0.48)
    }
    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text(level.map(String.init) ?? (controller.snapshot?.present == false ? "AC" : "--")).font(
                                .system(size: 54, weight: .bold, design: .rounded))
                            if level != nil { Text("%").font(.system(size: 27, weight: .semibold)) }
                        }.foregroundStyle(accent).monospacedDigit()
                        Spacer()
                        VStack(alignment: .trailing, spacing: 8) {
                            Text(controller.snapshot?.timeLabel ?? "POWER SOURCE").font(
                                .system(size: 10, weight: .semibold)
                            ).foregroundStyle(muted)
                            Text(controller.snapshot?.fresh == true ? controller.snapshot!.timeText : "Unavailable")
                                .font(.system(size: 21, weight: .medium)).monospacedDigit()
                            if controller.snapshot?.minutes != nil {
                                Text("macOS estimate").font(.system(size: 10)).foregroundStyle(muted)
                            }
                        }.padding(.top, 9)
                    }
                    Label(
                        controller.powerError
                            ?? (controller.snapshot?.fresh == false
                                ? "Reading is out of date" : controller.snapshot?.status ?? "Reading battery…"),
                        systemImage: controller.snapshot?.symbol ?? "battery.0percent"
                    ).font(.system(size: 15, weight: .semibold))
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.08))
                            if let level {
                                Capsule().fill(accent).frame(width: geometry.size.width * Double(level) / 100)
                            }
                            HStack(spacing: 0) {
                                ForEach(0..<4, id: \.self) { _ in
                                    Spacer(); Rectangle().fill(Color.white.opacity(0.2)).frame(width: 1)
                                }; Spacer()
                            }
                        }
                    }.frame(height: 9)
                }.padding(18).background(Color(white: 0.08), in: RoundedRectangle(cornerRadius: 18))
                VStack(alignment: .leading, spacing: 7) {
                    Toggle(
                        isOn: Binding(
                            get: { controller.preferences[controller.activeProfile]?.mode == 1 },
                            set: { controller.setLowPower($0) })
                    ) {
                        Label("Low Power Mode", systemImage: "leaf").font(.system(size: 14, weight: .semibold))
                    }.toggleStyle(.switch).disabled(
                        controller.changingMode || controller.preferences[controller.activeProfile] == nil
                            || controller.snapshot?.fresh != true)
                    Text(
                        "\(controller.activeProfile.label) only. Off selects Automatic; the other power-source profile is preserved. macOS may ask for an administrator password."
                    ).font(.system(size: 10)).foregroundStyle(muted)
                    if let message = controller.modeMessage {
                        Text(message).font(.system(size: 11)).foregroundStyle(controller.modeFailed ? .orange : muted)
                    }
                }.padding(15).background(Color(white: 0.07), in: RoundedRectangle(cornerRadius: 15))
                section("Battery information", icon: "info.circle.fill", expanded: $information) {
                    VStack(spacing: 9) {
                        row(
                            "Condition",
                            controller.health?.condition == "Good"
                                ? "Normal" : controller.health?.condition ?? "Unavailable")
                        row("Maximum capacity", controller.health?.capacity.map { "\($0)%" } ?? "Unavailable")
                        row("Cycle count", controller.health?.cycles.map(String.init) ?? "Unavailable")
                        if let value = controller.electrical {
                            row(
                                value.charging ? "Battery charge power" : "Battery discharge power",
                                String(format: "%.1f W", value.watts))
                            row("Battery voltage", String(format: "%.2f V", value.volts))
                        }
                        row("Low Power Mode", controller.lowPower ? "On" : "Off")
                        row("Thermal pressure", controller.thermal)
                        Text(
                            controller.healthAt.map {
                                "Health read at " + $0.formatted(date: .omitted, time: .shortened)
                                    + " · macOS System Information"
                            }
                                ?? (controller.snapshot?.present == false
                                    ? "This Mac has no internal battery."
                                    : controller.refreshingDetails
                                        ? "Reading health from macOS…" : "Health readings are not supplied by macOS.")
                        ).font(.system(size: 10)).foregroundStyle(muted).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                section("Apps using energy", icon: "bolt.circle", expanded: $activity) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Highest CPU energy use").font(.system(size: 12, weight: .semibold)); Spacer();
                            Text("Estimated watts").font(.system(size: 11)).foregroundStyle(muted)
                        }
                        if controller.energy.isEmpty {
                            Text(
                                controller.refreshingDetails
                                    ? "Sampling macOS energy counters…"
                                    : "No measurable CPU energy readings in this sample."
                            ).font(.system(size: 11)).foregroundStyle(muted)
                        }
                        ForEach(controller.energy) { item in
                            HStack {
                                Text(item.name).lineLimit(1);
                                if item.processes > 1 {
                                    Text("\(item.processes) processes").font(.system(size: 9)).foregroundStyle(muted)
                                }; Spacer(); Text(String(format: "%.3f W", item.watts)).monospacedDigit()
                            }.font(.system(size: 12))
                        }
                        Text(
                            "macOS CPU energy estimates over a 1-second sample. App helpers are grouped. \(controller.energyReadable) readable processes; protected processes may be omitted. These exclude display, GPU and other device power, and differ from Activity Monitor’s Energy Impact."
                        ).font(.system(size: 10)).foregroundStyle(muted)
                        if let date = controller.detailsAt {
                            Text("Activity read at " + date.formatted(date: .omitted, time: .shortened)).font(
                                .system(size: 10)
                            ).foregroundStyle(muted)
                        }
                        Button("Open Activity Monitor") {
                            NSWorkspace.shared.openApplication(
                                at: URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"),
                                configuration: NSWorkspace.OpenConfiguration())
                        }.buttonStyle(.plain).foregroundStyle(.mint).font(.system(size: 12))
                    }
                }
                section("Connected devices", icon: "keyboard", expanded: $devices) {
                    // Device reads spawn system_profiler, so they run only while this section is on screen.
                    ConnectedDevicesPanel(controller: controller.accessories)
                        .onAppear { controller.accessories.setVisible(true) }
                        .onDisappear { controller.accessories.setVisible(false) }
                }
                if let error = controller.detailsError { Text(error).font(.system(size: 11)).foregroundStyle(.orange) }
                HStack {
                    Button {
                        controller.refresh(); controller.refreshDetails(force: true);
                        if devices { controller.accessories.refresh() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }.disabled(controller.refreshingDetails)
                    Spacer()
                    Button("Battery settings…") {
                        NSWorkspace.shared.open(
                            URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension")!)
                    }
                }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.mint).padding(.vertical, 5)
                Text(
                    "Battery reads every 30 seconds and when power changes. Health and energy details refresh while this tab is open."
                ).font(.system(size: 10)).foregroundStyle(muted)
            }.padding(.trailing, 4)
        }
    }
    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(muted); Spacer(); Text(value).monospacedDigit()
        }.font(.system(size: 12))
    }
    private func section<Content: View>(
        _ title: String, icon: String, expanded: Binding<Bool>, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.wrappedValue.toggle() }
            } label: {
                HStack {
                    Image(systemName: icon).foregroundStyle(.mint).frame(width: 22);
                    Text(title).font(.system(size: 14, weight: .semibold)); Spacer();
                    Image(systemName: expanded.wrappedValue ? "chevron.up" : "chevron.down").foregroundStyle(muted)
                }.padding(15).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if expanded.wrappedValue { content().padding(.horizontal, 16).padding(.bottom, 15) }
        }.background(Color(white: 0.07), in: RoundedRectangle(cornerRadius: 15)).overlay(
            RoundedRectangle(cornerRadius: 15).stroke(Color.white.opacity(0.06)))
    }
}

struct ConnectedDevicesPanel: View {
    @ObservedObject var controller: ConnectedDevicesController
    private let muted = Color(white: 0.57)
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if controller.devices.isEmpty {
                Text(
                    controller.refreshing
                        ? "Reading connected devices…"
                        : controller.notices.isEmpty
                            ? "No external USB or Bluetooth devices detected."
                            : "Device list is unavailable or incomplete."
                ).font(.system(size: 12)).foregroundStyle(muted)
            }
            ForEach(controller.devices) { item in
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: item.kind.symbol).font(.system(size: 18)).foregroundStyle(.mint).frame(width: 24)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.name).font(.system(size: 12, weight: .medium)).lineLimit(2)
                        Text(item.subtitle).font(.system(size: 10)).foregroundStyle(muted)
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 4) {
                        Label(
                            controller.fresh ? "Connected" : "Last seen",
                            systemImage: controller.fresh ? "checkmark.circle.fill" : "clock"
                        ).font(.system(size: 9)).foregroundStyle(controller.fresh ? .mint : muted)
                        if item.charges.isEmpty {
                            Text("Battery not reported").font(.system(size: 9)).foregroundStyle(muted)
                        } else {
                            Text(
                                item.charges.map { ($0.label == "Battery" ? "" : $0.label + " ") + "\($0.percent)%" }
                                    .joined(separator: " · ")
                            )
                            .font(.system(size: 10, weight: .medium)).monospacedDigit().multilineTextAlignment(
                                .trailing
                            ).foregroundStyle(controller.fresh ? .white : muted)
                        }
                    }.frame(maxWidth: 180, alignment: .trailing)
                }
            }
            ForEach(controller.notices, id: \.self) { notice in
                Text(notice).font(.system(size: 10)).foregroundStyle(.orange)
            }
            Text(
                "USB and Bluetooth devices, including accessories without battery readings. Built-in Mac hardware is hidden. Phone and accessory battery levels appear only when macOS reports them."
            ).font(.system(size: 10)).foregroundStyle(muted)
            HStack {
                if let date = controller.readAt {
                    Text("Checked " + date.formatted(date: .omitted, time: .shortened)).font(.system(size: 10))
                        .foregroundStyle(muted)
                }
                Spacer()
                Button {
                    controller.refresh()
                } label: {
                    Label(controller.refreshing ? "Checking…" : "Refresh devices", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(.mint).disabled(controller.refreshing)
            }
            Text("Refreshes every 15 seconds while Battery is open.").font(.system(size: 9)).foregroundStyle(muted)
        }
    }
}
