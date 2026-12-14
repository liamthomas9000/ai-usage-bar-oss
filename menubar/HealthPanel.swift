import SwiftUI

struct HealthPanel: View {
    @ObservedObject var controller: HealthController
    // Not observed here: SystemOverview observes it, so its 2 s updates do not
    // re-render this whole panel. No default value, which would build and
    // discard a live controller on every view init.
    let system: SystemStatusController
    @State private var systemSection: SystemSection = .overview
    @State private var appsExpanded = true
    @State private var detailsExpanded = false
    @State private var warningsExpanded = false

    init(
        controller: HealthController, system: SystemStatusController = SystemStatusController(),
        initialSection: SystemSection = .overview
    ) {
        self.controller = controller; self.system = system
        self._systemSection = State(initialValue: initialSection)
    }

    private var snapshot: MacHealthSnapshot? { controller.snapshot }
    private var fresh: Bool { snapshot?.fresh == true }
    private var memoryWarning: Bool { fresh && (snapshot?.pressure == .warning || snapshot?.pressure == .critical) }
    private var heatWarning: Bool { fresh && (snapshot?.thermal == .high || snapshot?.thermal == .critical) }
    private var heatElevated: Bool { fresh && snapshot?.thermal == .elevated }

    var body: some View {
        GeometryReader { geometry in
            // The controller republishes every 15 s while this panel is open,
            // which also refreshes the relative times below.
            let now = Date()
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 12) {
                    SystemOverview(system: system, memory: snapshot, selection: $systemSection)
                    if memoryWarning || heatWarning || heatElevated { suggestedActions }
                    if systemSection == .overview || systemSection == .cpu || systemSection == .memory {
                        appActivity(width: geometry.size.width, at: now)
                    }
                    if systemSection == .memory {
                        HStack {
                            Text("Recent swap change").foregroundStyle(PanelStyle.muted)
                            Spacer(minLength: 12)
                            VStack(alignment: .trailing, spacing: 3) {
                                Text(
                                    fresh && snapshot?.swapUsed != nil
                                        ? Self.swapLabel(controller.swapChange) : "Unavailable"
                                ).monospacedDigit()
                                Text(Self.intervalLabel(controller.swapInterval)).font(.system(size: 10))
                                    .foregroundStyle(PanelStyle.muted)
                            }
                        }.font(.system(size: 12)).padding(16).healthCard()
                    }
                    if systemSection == .overview {
                        DisclosureGroup("Memory, swap and heat details", isExpanded: $detailsExpanded) {
                            VStack(spacing: 12) {
                                statusCards(width: geometry.size.width)
                                memoryDetails(at: now)
                            }.padding(.top, 10)
                        }.font(.system(size: 12, weight: .medium)).tint(PanelStyle.muted).padding(14).healthCard()
                    }
                    DisclosureGroup(isExpanded: $warningsExpanded) {
                        notifications(at: now).padding(.top, 10)
                    } label: {
                        HStack {
                            Label("Memory and heat warnings", systemImage: "bell")
                            Spacer()
                            Text(
                                controller.snoozedUntil.map { $0 > now ? "Snoozed" : controller.notificationStatus }
                                    ?? controller.notificationStatus
                            )
                            .font(.system(size: 11)).foregroundStyle(PanelStyle.muted)
                        }
                    }.font(.system(size: 12, weight: .medium)).tint(PanelStyle.muted).padding(14).healthCard()
                    HStack {
                        Button {
                            controller.refresh(); system.refreshDetails()
                        } label: {
                            Label(controller.refreshing ? "Checking…" : "Refresh", systemImage: "arrow.clockwise")
                        }.disabled(controller.refreshing)
                        Spacer()
                        Button("Open Activity Monitor") { controller.openActivityMonitor() }
                    }.font(.system(size: 12)).buttonStyle(.plain).foregroundStyle(PanelStyle.accent).padding(
                        .vertical, 5)
                    Text("Live CPU and network while open. Memory and heat warnings keep running in the background.")
                        .font(.system(size: 10)).foregroundStyle(PanelStyle.muted)
                }.padding(.trailing, 4)
            }
        }
    }

    @ViewBuilder private func statusCards(width: CGFloat) -> some View {
        if width >= 480 {
            HStack(alignment: .top, spacing: 12) {
                memoryStatus.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                thermalStatus.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }.fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(spacing: 12) {
                memoryStatus; thermalStatus
            }
        }
    }

    private var memoryStatus: some View {
        statusCard(
            title: "MEMORY PRESSURE", value: fresh ? snapshot?.pressure.label ?? "Unavailable" : readingState,
            icon: "memorychip", color: pressureColor, explanation: pressureExplanation)
    }
    private var thermalStatus: some View {
        statusCard(
            title: "HEAT", value: fresh ? snapshot?.thermal.label ?? "Unavailable" : readingState,
            icon: "thermometer.medium", color: thermalColor, explanation: thermalExplanation)
    }
    private var readingState: String {
        snapshot != nil ? "Out of date" : controller.refreshing ? "Reading…" : "Unavailable"
    }
    private var pressureColor: Color {
        guard fresh else { return PanelStyle.muted }
        switch snapshot?.pressure {
        case .normal: return PanelStyle.accent
        case .warning: return .yellow
        case .critical: return .red
        default: return PanelStyle.muted
        }
    }
    private var thermalColor: Color {
        guard fresh else { return PanelStyle.muted }
        switch snapshot?.thermal {
        case .normal: return PanelStyle.accent
        case .elevated: return .yellow
        case .high: return .orange
        case .critical: return .red
        default: return PanelStyle.muted
        }
    }
    private var pressureExplanation: String {
        guard fresh else { return "A current macOS reading is unavailable." }
        switch snapshot?.pressure {
        case .normal: return "macOS reports normal memory demand."
        case .warning: return "macOS reports memory strain. Save work and reduce unused apps or tabs."
        case .critical: return "macOS reports critical memory strain. Save work and reduce unused apps or tabs."
        default: return "macOS did not provide a memory-pressure reading."
        }
    }
    private var thermalExplanation: String {
        guard fresh else { return "A current macOS reading is unavailable." }
        switch snapshot?.thermal {
        case .normal: return "macOS reports normal thermal conditions."
        case .elevated: return "macOS reports elevated thermal pressure."
        case .high: return "macOS reports high thermal pressure and may reduce performance."
        case .critical: return "macOS reports critical thermal pressure and may reduce performance."
        default: return "macOS did not provide a thermal-state reading."
        }
    }
    private func statusCard(title: String, value: String, icon: String, color: Color, explanation: String) -> some View
    {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(PanelStyle.muted)
                Spacer(minLength: 8)
                Image(systemName: icon).foregroundStyle(color)
            }
            Text(value).font(.system(size: 26, weight: .semibold, design: .rounded)).foregroundStyle(color)
            Text(explanation).font(.system(size: 11)).foregroundStyle(PanelStyle.muted).fixedSize(
                horizontal: false, vertical: true)
        }.padding(18).frame(maxWidth: .infinity, alignment: .topLeading).healthCard(radius: 17)
    }

    private func memoryDetails(at now: Date) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Label("RAM and swap", systemImage: "chart.bar.xaxis").font(.system(size: 14, weight: .semibold))
            HStack(alignment: .firstTextBaseline) {
                Text("RAM used estimate").foregroundStyle(PanelStyle.muted)
                Spacer(minLength: 12)
                Text(bytes(snapshot?.usedMemory)).font(.system(size: 19, weight: .semibold, design: .rounded))
                if fresh, let total = snapshot?.totalMemory {
                    Text("of " + Self.byteLabel(Double(total))).font(.system(size: 12)).foregroundStyle(
                        PanelStyle.muted)
                }
            }.font(.system(size: 12)).monospacedDigit()
            HStack(spacing: 18) {
                metric("Compressed", value: bytes(snapshot?.compressedMemory))
                Divider().frame(height: 28)
                metric("Swap used", value: bytes(snapshot?.swapUsed))
                Divider().frame(height: 28)
                metric("Swap allocated", value: bytes(snapshot?.swapTotal))
            }
            HStack(alignment: .top) {
                Text("Recent swap change").foregroundStyle(PanelStyle.muted)
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(fresh && snapshot?.swapUsed != nil ? Self.swapLabel(controller.swapChange) : "Unavailable")
                        .monospacedDigit()
                    Text(
                        fresh && snapshot?.swapUsed != nil
                            ? Self.intervalLabel(controller.swapInterval) : "Current reading unavailable"
                    ).font(.system(size: 10)).foregroundStyle(PanelStyle.muted)
                }
            }.font(.system(size: 12))
            Text(
                "RAM includes compressed memory; app footprints are a different measure. Swap alone does not trigger alerts."
            )
            .font(.system(size: 10)).foregroundStyle(PanelStyle.muted).fixedSize(horizontal: false, vertical: true)
            Text(
                snapshot.map {
                    (fresh ? "Read " : "Last read ") + Self.ageLabel($0.readAt, now: now) + " · macOS native readings"
                } ?? "Waiting for a macOS reading."
            )
            .font(.system(size: 10)).foregroundStyle(fresh ? PanelStyle.muted : .orange)
            if let errors = snapshot?.errors, !errors.isEmpty {
                Text(errors.joined(separator: " · ")).font(.system(size: 10)).foregroundStyle(.orange).fixedSize(
                    horizontal: false, vertical: true)
            }
        }.padding(16).healthCard()
    }
    private func metric(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 10)).foregroundStyle(PanelStyle.muted)
            Text(value).font(.system(size: 13, weight: .medium)).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var suggestedActions: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("What you can do", systemImage: "lightbulb").font(.system(size: 14, weight: .semibold))
            if memoryWarning {
                Text(
                    "Save your work, then close unused apps or browser tabs. Inspect the CPU or Memory view before deciding what to close."
                )
                .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            }
            if heatWarning || heatElevated {
                Text("Pause optional heavy work and keep the Mac's vents clear. Low Power Mode can reduce demand.")
                    .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                Button("Open Low Power Mode control") { controller.openBattery() }
                    .font(.system(size: 12)).buttonStyle(.plain).foregroundStyle(PanelStyle.accent)
            }
            if !memoryWarning && !heatWarning && !heatElevated {
                Text(
                    fresh && snapshot?.pressure == .normal && snapshot?.thermal == .normal
                        ? "No macOS memory or heat warning in this reading."
                        : "A complete current reading is needed to assess memory and heat."
                )
                .font(.system(size: 12)).foregroundStyle(PanelStyle.muted).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(16).healthCard()
    }

    private func notifications(at now: Date) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Warnings", systemImage: "bell").font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 12)
                Text(controller.notificationStatus).font(.system(size: 11)).foregroundStyle(PanelStyle.muted)
            }
            if let until = controller.snoozedUntil, until > now {
                Text(
                    "Alerts snoozed until " + until.formatted(date: .omitted, time: .shortened)
                        + ". Toolbar warnings remain visible."
                )
                .font(.system(size: 11)).foregroundStyle(.yellow).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(
                    "Persistent memory strain or high heat can notify once per episode. Critical states notify promptly. Toolbar warnings remain available if macOS blocks notifications."
                )
                .font(.system(size: 10)).foregroundStyle(PanelStyle.muted).fixedSize(horizontal: false, vertical: true)
            }
            if let message = controller.notificationMessage {
                Text(message).font(.system(size: 11)).foregroundStyle(PanelStyle.muted).fixedSize(
                    horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { notificationButtons(at: now) }
                VStack(alignment: .leading, spacing: 10) { notificationButtons(at: now) }
            }.font(.system(size: 12)).buttonStyle(.plain).foregroundStyle(PanelStyle.accent)
        }.padding(16).healthCard()
    }
    @ViewBuilder private func notificationButtons(at now: Date) -> some View {
        if controller.notificationStatus != "Enabled" {
            Button("Enable notifications") { controller.enableNotifications() }
        }
        Button("Test notification") { controller.testNotification() }
        if let until = controller.snoozedUntil, until > now {
            Button("Resume alerts") { controller.resumeAlerts() }
        } else {
            Button("Snooze for 1 hour") { controller.snoozeAlerts() }
        }
    }

    private func appActivity(width: CGFloat, at now: Date) -> some View {
        let current = SystemDashboardPresentation.processSampleFresh(readAt: controller.processReadAt, now: now)
        let title =
            systemSection == .cpu
            ? "Apps using CPU" : systemSection == .memory ? "Apps using memory" : "Apps using memory and CPU"
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { appsExpanded.toggle() }
            } label: {
                HStack {
                    Label(current ? title : "Last app sample", systemImage: "app.badge").font(
                        .system(size: 14, weight: .semibold))
                    Spacer()
                    Image(systemName: appsExpanded ? "chevron.up" : "chevron.down").foregroundStyle(PanelStyle.muted)
                }.padding(16).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if appsExpanded {
                VStack(alignment: .leading, spacing: 12) {
                    if systemSection == .cpu {
                        cpuApps
                    } else if systemSection == .memory {
                        memoryApps
                    } else if width >= 620 {
                        HStack(alignment: .top, spacing: 24) {
                            memoryApps.frame(maxWidth: .infinity, alignment: .leading)
                            cpuApps.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        memoryApps
                        Divider().overlay(Color.white.opacity(0.06))
                        cpuApps
                    }
                    Text(
                        "App helpers are grouped. Memory is the summed physical footprint of readable processes. Large use provides context; it does not prove an app caused the warning. CPU can exceed 100% across cores."
                    )
                    .font(.system(size: 10)).foregroundStyle(PanelStyle.muted).fixedSize(
                        horizontal: false, vertical: true)
                    Text(
                        controller.processReadAt.map {
                            "Apps read " + Self.ageLabel($0, now: now) + (current ? "" : " · Not a current ranking")
                        } ?? "Waiting for an app sample. Protected processes may be omitted."
                    )
                    .font(.system(size: 10)).foregroundStyle(PanelStyle.muted)
                }.padding(.horizontal, 16).padding(.bottom, 16).opacity(current ? 1 : 0.5)
            }
        }.healthCard()
    }
    private var memoryApps: some View {
        let apps = Array(controller.processes.sorted { $0.memoryBytes > $1.memoryBytes }.prefix(5))
        return appList(
            "Largest memory use", apps: apps, value: { Self.byteLabel(Double($0.memoryBytes)) },
            unavailable: "No readable app memory readings yet.")
    }
    private var cpuApps: some View {
        let apps = Array(
            controller.processes.filter { $0.cpuPercent.map { $0.isFinite && $0 >= 0 } == true }.sorted {
                ($0.cpuPercent ?? 0) > ($1.cpuPercent ?? 0)
            }.prefix(5))
        return appList(
            "Highest CPU use", apps: apps, value: { String(format: "%.1f%%", $0.cpuPercent ?? 0) },
            unavailable: "CPU needs two app samples before it is available.")
    }
    private func appList(
        _ title: String, apps: [HealthProcess], value: @escaping (HealthProcess) -> String, unavailable: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 12, weight: .semibold))
            if apps.isEmpty {
                Text(unavailable).font(.system(size: 11)).foregroundStyle(PanelStyle.muted).fixedSize(
                    horizontal: false, vertical: true)
            }
            ForEach(apps) { app in
                HStack(spacing: 8) {
                    Text(app.name).font(.system(size: 12)).lineLimit(1).help(app.name)
                    if app.processes > 1 {
                        Text("\(app.processes) processes").font(.system(size: 9)).foregroundStyle(PanelStyle.muted)
                    }
                    Spacer(minLength: 6)
                    Text(value(app)).font(.system(size: 12, weight: .medium)).monospacedDigit()
                }.frame(minHeight: 19)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func bytes(_ bytes: UInt64?) -> String {
        fresh ? bytes.map { Self.byteLabel(Double($0)) } ?? "Unavailable" : "Unavailable"
    }
    static func byteLabel(_ bytes: Double) -> String {
        guard bytes.isFinite && bytes >= 0 else { return "Unavailable" }
        let units = ["B", "KiB", "MiB", "GiB", "TiB"]
        var value = bytes, index = 0
        while value >= 1024 && index < units.count - 1 { value /= 1024; index += 1 }
        return String(format: index == 0 ? "%.0f %@" : "%.1f %@", value, units[index])
    }
    static func swapLabel(_ bytes: Double?) -> String {
        guard let bytes, bytes.isFinite else { return "Waiting for two readings" }
        return (bytes > 0 ? "+" : bytes < 0 ? "−" : "") + byteLabel(abs(bytes))
    }
    static func intervalLabel(_ interval: TimeInterval?) -> String {
        guard let interval, interval.isFinite && interval > 0 else { return "Over up to 5 minutes" }
        if interval < 60 { return "Over " + String(format: "%.0f seconds", interval) }
        return "Over " + String(format: "%.1f minutes", interval / 60)
    }
    static func ageLabel(_ date: Date, now: Date) -> String {
        let age = now.timeIntervalSince(date)
        guard age >= 0 else { return date.formatted(date: .omitted, time: .shortened) }
        if age < 5 { return "just now" }
        if age < 60 { return "\(Int(age)) seconds ago" }
        if age < 3600 { return "\(Int(age / 60)) minutes ago" }
        return date.formatted(date: .omitted, time: .shortened)
    }
}

private extension View {
    func healthCard(radius: CGFloat = 15) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .background(PanelStyle.card, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).stroke(Color.white.opacity(0.06)))
    }
}
