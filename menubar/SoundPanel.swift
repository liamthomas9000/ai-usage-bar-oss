import SwiftUI
import AVFoundation

struct SoundPanel: View {
    @ObservedObject var controller: SoundController
    var keepOpen: () -> Void = {}
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let error = controller.error {
                    Label(error, systemImage: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        Label("Sound output", systemImage: "speaker.wave.2.fill").font(
                            .system(size: 15, weight: .semibold));
                        Spacer()
                        if let muted = controller.snapshot.muted {
                            Button {
                                controller.mute()
                            } label: {
                                Label(
                                    muted ? "Unmute" : "Mute",
                                    systemImage: muted ? "speaker.slash.fill" : "speaker.slash")
                            }.disabled(!controller.snapshot.muteWritable)
                        }
                    }
                    Picker(
                        "Play through",
                        selection: Binding(
                            get: { controller.snapshot.output }, set: { controller.select($0, input: false) })
                    ) {
                        if controller.snapshot.output == 0 { Text("No output available").tag(UInt32(0)) }
                        ForEach(controller.snapshot.devices.filter(\.output)) { Text($0.name).tag($0.id) }
                    }.pickerStyle(.menu)
                    SoundVolume(
                        value: controller.snapshot.volume, writable: controller.snapshot.outputWritable,
                        title: "Volume", symbol: "speaker.wave.2", set: { controller.volume($0, input: false) })
                    if !controller.snapshot.noiseModes.isEmpty {
                        Divider().overlay(Color.white.opacity(0.05))
                        HStack {
                            Text("AirPods listening mode").fontWeight(.medium); Spacer();
                            if controller.changingMode { ProgressView().controlSize(.small) }
                        }
                        ViewThatFits(in: .horizontal) {
                            noiseButtons(horizontal: true)
                            noiseButtons(horizontal: false)
                        }
                        Text(
                            controller.snapshot.noiseMode.map { "macOS reports: " + $0.title }
                                ?? "Current mode unavailable"
                        )
                        .font(.system(size: 11)).foregroundStyle(PanelStyle.muted)
                    } else {
                        Text("Select compatible connected AirPods as the output to see their listening modes.").font(
                            .system(size: 11)
                        ).foregroundStyle(PanelStyle.muted)
                    }
                }.font(.system(size: 12)).padding(17).background(
                    PanelStyle.card, in: RoundedRectangle(cornerRadius: 15))
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        Label("Microphone input", systemImage: "mic.fill").font(.system(size: 15, weight: .semibold))
                        Spacer()
                        if controller.metering {
                            Label("Live", systemImage: "circle.fill").font(.system(size: 11)).foregroundStyle(
                                PanelStyle.accent)
                        }
                    }
                    Picker(
                        "Record from",
                        selection: Binding(
                            get: { controller.snapshot.input }, set: { controller.select($0, input: true) })
                    ) {
                        if controller.snapshot.input == 0 { Text("No input available").tag(UInt32(0)) }
                        ForEach(controller.snapshot.devices.filter(\.input)) { Text($0.name).tag($0.id) }
                    }.pickerStyle(.menu)
                    HStack {
                        Button {
                            if controller.metering || controller.meterPending {
                                controller.stopMeter()
                            } else {
                                keepOpen(); controller.startMeter()
                            }
                        } label: {
                            Label(
                                controller.metering
                                    ? "Stop meter" : controller.meterPending ? "Cancel" : "Test microphone",
                                systemImage: controller.metering ? "stop.fill" : "waveform")
                        }.disabled(controller.snapshot.input == 0)
                        if controller.permission == .denied || controller.permission == .restricted {
                            Button("Microphone permission…") { controller.openSettings(microphone: true) }
                        }
                        Spacer()
                        Text(
                            "Peak "
                                + (controller.metering && controller.receivingAudio
                                    ? String(format: "%.0f dBFS", controller.level.peakDB) : "--")
                        ).foregroundStyle(PanelStyle.muted).monospacedDigit()
                    }
                    if controller.snapshot.gain != nil {
                        SoundVolume(
                            value: controller.snapshot.gain, writable: controller.snapshot.gainWritable,
                            title: "Input gain", symbol: "mic", set: { controller.volume($0, input: true) })
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Input level").fontWeight(.medium)
                            Spacer()
                            Text(
                                controller.metering && controller.receivingAudio
                                    ? String(format: "%.0f dBFS", controller.level.rmsDB)
                                    : controller.metering ? "Waiting for audio…" : "Meter off"
                            )
                            .monospacedDigit().foregroundStyle(PanelStyle.muted)
                        }
                        InputLevelBar(level: controller.level, active: controller.metering && controller.receivingAudio)
                        HStack {
                            Text("Quiet"); Spacer();
                            Text(
                                controller.level.clipping && controller.metering
                                    ? "Clipping · lower input gain" : "Loud")
                        }
                        .font(.system(size: 10)).foregroundStyle(
                            controller.level.clipping && controller.metering ? .orange : PanelStyle.muted)
                    }
                    Text(
                        "Test microphone asks for access the first time. Audio is measured on this Mac, never recorded or uploaded. The meter stops when you leave this tab. Using an AirPods microphone can reduce playback quality."
                    )
                    .font(.system(size: 11)).foregroundStyle(PanelStyle.muted)
                    Divider().overlay(Color.white.opacity(0.05))
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Voice Isolation").fontWeight(.medium)
                            Text("Mic processing is separate from AirPods noise cancellation.").font(.system(size: 11))
                                .foregroundStyle(PanelStyle.muted)
                        }
                        Spacer()
                        Button("Microphone modes…") {
                            keepOpen(); controller.microphoneModes()
                        }
                    }
                    Text(
                        "Choose supported microphone modes in macOS's panel while the meter is active. Availability depends on your input and macOS."
                    ).font(.system(size: 11)).foregroundStyle(PanelStyle.muted)
                }.font(.system(size: 12)).padding(17).background(
                    PanelStyle.card, in: RoundedRectangle(cornerRadius: 15))
                HStack {
                    Button {
                        controller.refresh()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    Spacer()
                    Button("Sound settings…") { controller.openSettings() }
                }.font(.system(size: 12)).buttonStyle(.plain).foregroundStyle(PanelStyle.accent)
                Text(
                    "Input and output selections change this Mac's default audio devices. Controls follow system changes while this tab is open."
                ).font(.system(size: 11)).foregroundStyle(PanelStyle.muted)
            }
        }
    }
    @ViewBuilder private func noiseButtons(horizontal: Bool) -> some View {
        let layout =
            horizontal ? AnyLayout(HStackLayout(spacing: 7)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 7))
        layout {
            ForEach(controller.snapshot.noiseModes) { mode in
                Button {
                    controller.noise(mode)
                } label: {
                    HStack(spacing: 5) {
                        if controller.snapshot.noiseMode == mode { Image(systemName: "checkmark") }
                        Text(mode.title).fixedSize()
                    }.padding(.horizontal, 10).padding(.vertical, 8)
                        .background(
                            controller.snapshot.noiseMode == mode
                                ? PanelStyle.accent.opacity(0.16) : Color.white.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                        .foregroundStyle(controller.snapshot.noiseMode == mode ? PanelStyle.accent : .white)
                }.buttonStyle(.plain).disabled(controller.changingMode || !controller.snapshot.noiseWritable)
                    .help(
                        mode == .off
                            ? "Off may require enabling Off Listening Mode in your AirPods settings." : mode.title
                    )
                    .accessibilityLabel(mode.title + (controller.snapshot.noiseMode == mode ? ", selected" : ""))
            }
        }
    }
}
private struct SoundVolume: View {
    let value: Double?
    let writable: Bool
    let title: String
    let symbol: String
    let set: (Double) -> Void
    @State private var draft = 0.0
    @State private var editing = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(title, systemImage: symbol); Spacer();
                Text(value.map { "\(Int(((editing ? draft : $0) * 100).rounded()))%" } ?? "Device controlled")
                    .monospacedDigit().foregroundStyle(PanelStyle.muted)
            }
            if value != nil {
                Slider(
                    value: $draft, in: 0...1,
                    onEditingChanged: { editing in
                        self.editing = editing
                        if !editing { set(draft) }
                    }
                ).disabled(!writable).tint(PanelStyle.accent).accessibilityLabel(title)
                    .onAppear { draft = value ?? 0 }
                    .onChange(of: value) { new in if !editing { draft = new ?? 0 } }
                    .onChange(of: draft) { new in
                        if !editing, writable, let value, abs(new - value) > 0.0001 { set(new) }
                    }
            }
            if !writable {
                Text("Adjust this on the device if macOS does not expose a volume control.").font(.system(size: 11))
                    .foregroundStyle(PanelStyle.muted)
            }
        }
    }
}
struct InputLevelBar: View {
    let level: InputLevel
    let active: Bool
    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 3) {
                ForEach(0..<40, id: \.self) { index in
                    let on = active && Double(index) / 40 < level.fraction
                    RoundedRectangle(cornerRadius: 2).fill(
                        on
                            ? (index >= 36 ? Color.red : index >= 30 ? .orange : PanelStyle.accent)
                            : Color.white.opacity(0.08)
                    )
                    .frame(width: max(1, (proxy.size.width - 117) / 40))
                }
            }
        }.frame(height: 19).accessibilityLabel(
            active ? "Input level \(Int(level.rmsDB)) decibels relative to full scale" : "Microphone meter off")
    }
}
