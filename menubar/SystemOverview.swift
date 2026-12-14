import SwiftUI

// Presentation only. All readings and bounded histories reuse existing readers.
struct SystemOverview: View {
    @ObservedObject var system: SystemStatusController
    let memory: MacHealthSnapshot?
    @Binding var selection: SystemSection
    init(
        system: SystemStatusController, memory: MacHealthSnapshot?,
        selection: Binding<SystemSection> = .constant(.overview)
    ) {
        self.system = system; self.memory = memory; self._selection = selection
    }
    private var snapshot: SystemStatusSnapshot? { system.snapshot }
    private var fresh: Bool { snapshot?.fresh == true }
    private var memoryFresh: Bool { memory?.fresh == true }
    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
    private let wiredColor = Color(red: 0.48, green: 0.65, blue: 0.96)
    private let compressedColor = Color(red: 0.77, green: 0.61, blue: 0.96)
    private var cpuPoints: [SystemTrendSample] {
        fresh ? system.history.map { .init(time: $0.uptime, value: $0.cpuPercent) } : []
    }
    private var memoryPoints: [SystemTrendSample] {
        memoryFresh
            ? system.memoryHistory.map {
                .init(time: $0.uptime, value: Double($0.usedBytes) / Double($0.totalBytes) * 100)
            } : []
    }
    private func networkPoints(received: Bool) -> [SystemTrendSample] {
        guard snapshot?.networkFresh == true else { return [] }
        return system.networkHistory.map {
            .init(time: $0.uptime, value: received ? $0.receiveBytesPerSecond : $0.sendBytesPerSecond)
        }
    }
    // Built once per render: both directions share one chart scale.
    private var networkSeries: (received: [SystemTrendSample], sent: [SystemTrendSample], ceiling: Double) {
        let received = networkPoints(received: true), sent = networkPoints(received: false)
        return (
            received, sent, max(1, SystemDashboardPresentation.statistics((received + sent).map(\.value))?.peak ?? 1)
        )
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(snapshot?.hardware.chip ?? "Mac status").font(.system(size: 14, weight: .semibold)).lineLimit(
                        1)
                    Text(
                        snapshot.map { "\($0.hardware.logicalCores) CPU cores · \($0.hardware.model)" }
                            ?? "Waiting for native readings"
                    )
                    .font(.system(size: 10)).foregroundStyle(PanelStyle.muted).lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(fresh ? "Up " + Self.uptime(snapshot?.uptime ?? 0) : "Reading…")
                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(PanelStyle.muted)
            }
            HStack(spacing: 3) {
                ForEach(SystemSection.allCases) { section in
                    Button {
                        selection = section
                    } label: {
                        Text(section.title).font(.system(size: 11, weight: .medium)).frame(maxWidth: .infinity).padding(
                            .vertical, 8
                        )
                        .foregroundStyle(selection == section ? .white : PanelStyle.muted)
                        .background(
                            selection == section ? Color.white.opacity(0.10) : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
                    }.buttonStyle(.plain).accessibilityLabel("System " + section.title)
                        .accessibilityValue(selection == section ? "Selected" : "")
                }
            }.padding(3).background(PanelStyle.card, in: RoundedRectangle(cornerRadius: 11))
            switch selection {
            case .overview:
                LazyVGrid(columns: columns, spacing: 12) {
                    cpuCard; memoryCard; diskCard; networkCard
                }
            case .cpu: cpuDetail
            case .memory: memoryDetail
            case .storage: storageDetail
            case .network: networkDetail
            }
            HStack(spacing: 7) {
                Circle().fill(thermalColor).frame(width: 5, height: 5)
                Text("Heat: " + (memoryFresh ? memory?.thermal.label ?? "Unknown" : "Unavailable"))
                Text("·").foregroundStyle(PanelStyle.muted)
                Text("Pressure: " + (memoryFresh ? memory?.pressure.label ?? "Unknown" : "Unavailable"))
            }.font(.system(size: 10)).foregroundStyle(PanelStyle.muted)
        }.onAppear(perform: recordMemory).onChange(of: memory?.uptime) { _ in recordMemory() }
            .onChange(of: system.isVisible) { visible in if visible { recordMemory() } }
    }
    private func recordMemory() {
        system.recordMemory(
            usedBytes: memory?.usedMemory, totalBytes: memory?.totalMemory,
            sampleUptime: memory?.uptime ?? ProcessInfo.processInfo.systemUptime)
    }
    private var cpuCard: some View {
        let value = fresh ? snapshot?.cpuPercent : nil
        return metricCard(.cpu, title: "CPU", icon: "cpu") {
            headline(value.map { String(format: "%.0f%%", $0) } ?? "--")
            caption(value == nil ? "Waiting for two readings" : "Total processor capacity")
            chart(cpuPoints, maximum: 100, color: PanelStyle.accent, height: 24)
            HStack {
                caption("User " + percent(fresh ? snapshot?.cpuBreakdown?.userPercent : nil)); Spacer()
                caption("System " + percent(fresh ? snapshot?.cpuBreakdown?.systemPercent : nil))
            }
        }
    }
    private var memoryCard: some View {
        metricCard(.memory, title: "MEMORY", icon: "memorychip") {
            headline(bytes(memoryFresh ? memory?.usedMemory : nil))
            caption(
                "of " + bytes(memoryFresh ? memory?.totalMemory : nil) + " · "
                    + (memoryFresh ? memory?.pressure.label ?? "Unknown" : "Unavailable"))
            memoryMeter
            memoryLegend(compact: true)
            caption("Swap " + bytes(memoryFresh ? memory?.swapUsed : nil))
        }
    }
    private var diskFresh: Bool {
        guard let disk = snapshot?.disk else { return false }
        return SystemMetrics.validInterval(
            from: disk.uptime, to: ProcessInfo.processInfo.systemUptime, maximum: 65, minimum: 0)
            && disk.availableFraction != nil
    }
    private var diskCard: some View {
        metricCard(.storage, title: "STORAGE", icon: "internaldrive") {
            headline(bytes(diskFresh ? snapshot?.disk?.availableBytes : nil))
            caption(diskFresh ? "Available on startup disk" : "Current reading unavailable")
            meter(diskFresh ? snapshot?.disk?.availableFraction.map { 1 - $0 } : nil, color: PanelStyle.accent)
            caption(bytes(diskFresh ? snapshot?.disk?.usedBytes : nil) + " used")
            caption(bytes(diskFresh ? snapshot?.disk?.totalBytes : nil) + " total")
        }
    }
    private var networkCard: some View {
        let current = snapshot?.networkFresh == true
        return metricCard(.network, title: "NETWORK", icon: "network") {
            Text("↓ " + Self.rate(current ? snapshot?.receiveBytesPerSecond : nil))
                .font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit().lineLimit(1)
                .minimumScaleFactor(0.75)
            Text("↑ " + Self.rate(current ? snapshot?.sendBytesPerSecond : nil))
                .font(.system(size: 13, weight: .medium)).monospacedDigit().foregroundStyle(wiredColor)
            networkChart(networkSeries, height: 24)
            caption(
                current
                    ? (snapshot?.networkInterface ?? "Interface") + " · interface traffic"
                    : "Waiting for an active interface")
        }
    }
    private var cpuDetail: some View {
        detailCard("Processor", icon: "cpu") {
            headline(percent(fresh ? snapshot?.cpuPercent : nil), size: 36)
            caption("100% means the whole machine, across all cores.")
            chart(cpuPoints, maximum: 100, color: PanelStyle.accent, height: 100)
            HStack {
                metric(
                    "User", value: percent(fresh ? snapshot?.cpuBreakdown?.userPercent : nil), color: PanelStyle.accent)
                metric("System", value: percent(fresh ? snapshot?.cpuBreakdown?.systemPercent : nil), color: wiredColor)
                metric(
                    "Idle", value: percent(fresh ? snapshot?.cpuBreakdown?.idlePercent : nil), color: PanelStyle.muted)
            }
            historySummary(cpuPoints, maximum: 100, rates: false)
            caption("Recent visible samples. Recording pauses when System closes.")
        }
    }
    private var memoryDetail: some View {
        detailCard("Memory", icon: "memorychip") {
            HStack(alignment: .firstTextBaseline) {
                headline(bytes(memoryFresh ? memory?.usedMemory : nil), size: 32); Spacer()
                Text(memoryFresh ? memory?.pressure.label ?? "Unknown" : "Unavailable")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(pressureColor)
            }
            caption("Used estimate of " + bytes(memoryFresh ? memory?.totalMemory : nil) + " physical RAM")
            memoryMeter
            memoryLegend(compact: false)
            chart(memoryPoints, maximum: 100, color: pressureColor, height: 82)
            HStack {
                metric("Swap used", value: bytes(memoryFresh ? memory?.swapUsed : nil), color: .white)
                metric("Swap allocated", value: bytes(memoryFresh ? memory?.swapTotal : nil), color: PanelStyle.muted)
            }
            caption(
                "RAM samples follow the existing 15-second health check. macOS pressure determines strain; swap alone is not a warning."
            )
        }
    }
    private var storageDetail: some View {
        detailCard("Startup storage", icon: "internaldrive") {
            headline(bytes(diskFresh ? snapshot?.disk?.availableBytes : nil), size: 34)
            caption("Available for important files")
            meter(diskFresh ? snapshot?.disk?.availableFraction.map { 1 - $0 } : nil, color: PanelStyle.accent)
            HStack {
                metric("Used", value: bytes(diskFresh ? snapshot?.disk?.usedBytes : nil), color: .white)
                metric("Total", value: bytes(diskFresh ? snapshot?.disk?.totalBytes : nil), color: PanelStyle.muted)
                metric(
                    "Available", value: percent(diskFresh ? snapshot?.disk?.availableFraction.map { $0 * 100 } : nil),
                    color: PanelStyle.accent)
            }
            caption(
                "macOS includes reclaimable capacity in this available estimate. This is storage capacity, not disk read/write speed."
            )
            caption("Updated at most every 30 seconds while open. Refresh requests a new reading.")
        }
    }
    private var networkDetail: some View {
        let current = snapshot?.networkFresh == true, series = networkSeries
        return detailCard("Network", icon: "network") {
            HStack {
                metric(
                    "↓ Download", value: Self.rate(current ? snapshot?.receiveBytesPerSecond : nil),
                    color: PanelStyle.accent)
                metric("↑ Upload", value: Self.rate(current ? snapshot?.sendBytesPerSecond : nil), color: wiredColor)
            }
            networkChart(series, height: 110)
            caption("Shared scale: 0 to " + Self.rate(series.ceiling) + ". Green downloads; blue uploads.")
            historySummary(series.received, rates: true)
            caption(
                (current ? snapshot?.networkInterface ?? "Interface" : "No current interface")
                    + " · physical-interface traffic, including local network activity.")
            caption(
                "History is limited to this open view. Interface changes or unavailable samples break the graph; no daily totals are inferred."
            )
        }
    }
    private func networkChart(
        _ series: (received: [SystemTrendSample], sent: [SystemTrendSample], ceiling: Double),
        height: CGFloat
    ) -> some View {
        ZStack {
            chart(series.received, maximum: series.ceiling, color: PanelStyle.accent, height: height)
            chart(series.sent, maximum: series.ceiling, color: wiredColor, height: height, grid: false)
        }
    }
    private var memoryMeter: some View {
        let fractions =
            memoryFresh
            ? SystemDashboardPresentation.memoryFractions(
                app: memory?.appMemory,
                wired: memory?.wiredMemory, compressed: memory?.compressedMemory, used: memory?.usedMemory,
                total: memory?.totalMemory) : nil
        return GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.08))
                if let fractions {
                    HStack(spacing: 0) {
                        ForEach(Array(fractions.enumerated()), id: \.offset) { index, fraction in
                            Rectangle().fill([PanelStyle.accent, wiredColor, compressedColor][index]).frame(
                                width: geometry.size.width * fraction)
                        }
                    }.clipShape(Capsule())
                }
            }
        }.frame(height: 5).padding(.vertical, 3)
            .accessibilityLabel("Estimated app, wired and compressed RAM as portions of physical memory")
    }
    private func memoryLegend(compact: Bool) -> some View {
        HStack(alignment: .top, spacing: compact ? 4 : 16) {
            metric(
                "App", value: bytes(memoryFresh ? memory?.appMemory : nil), color: PanelStyle.accent, compact: compact)
            metric("Wired", value: bytes(memoryFresh ? memory?.wiredMemory : nil), color: wiredColor, compact: compact)
            metric(
                "Compressed", value: bytes(memoryFresh ? memory?.compressedMemory : nil), color: compressedColor,
                compact: compact)
        }.help(
            "App is non-purgeable anonymous memory. App, wired and compressor bytes sum to the used estimate; process footprints are a different measure."
        )
    }
    private func historySummary(_ points: [SystemTrendSample], maximum: Double? = nil, rates: Bool) -> some View {
        let stats = SystemDashboardPresentation.statistics(points.map(\.value), maximum: maximum)
        return HStack {
            metric(
                rates ? "Recent avg download" : "Recent average",
                value: rates ? Self.rate(stats?.average) : percent(stats?.average), color: PanelStyle.muted)
            metric(
                rates ? "Recent peak download" : "Recent peak",
                value: rates ? Self.rate(stats?.peak) : percent(stats?.peak), color: .white)
        }.help(
            "Mean and maximum of available points in the bounded recent history; not a time-weighted, whole-session or daily total."
        )
    }
    private func metric(_ title: String, value: String, color: Color, compact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: compact ? 9 : 10)).foregroundStyle(PanelStyle.muted).lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(value).font(.system(size: compact ? 10 : 16, weight: .medium)).monospacedDigit().foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func metricCard<Content: View>(
        _ section: SystemSection, title: String, icon: String, @ViewBuilder content: () -> Content
    ) -> some View {
        Button {
            selection = section
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                cardTitle(title, icon: icon); content()
            }
            .padding(16).frame(maxWidth: .infinity, minHeight: 174, maxHeight: 174, alignment: .topLeading)
            .dashboardCard()
        }.buttonStyle(.plain).accessibilityLabel("Open " + section.title + " details")
    }
    private func detailCard<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content)
        -> some View
    {
        VStack(alignment: .leading, spacing: 15) {
            cardTitle(title.uppercased(), icon: icon); content()
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading).dashboardCard()
    }
    private func cardTitle(_ title: String, icon: String) -> some View {
        HStack {
            Text(title).font(.system(size: 10, weight: .semibold)).tracking(0.6).foregroundStyle(PanelStyle.muted)
            Spacer(); Image(systemName: icon).font(.system(size: 12)).foregroundStyle(PanelStyle.muted)
        }
    }
    private func headline(_ value: String, size: CGFloat = 27) -> some View {
        Text(value).font(.system(size: size, weight: .semibold, design: .rounded)).monospacedDigit().minimumScaleFactor(
            0.7
        ).lineLimit(1)
    }
    private func caption(_ text: String) -> some View {
        Text(text).font(.system(size: 10)).foregroundStyle(PanelStyle.muted).fixedSize(
            horizontal: false, vertical: true)
    }
    private func bytes(_ value: UInt64?) -> String { value.map { HealthPanel.byteLabel(Double($0)) } ?? "--" }
    private func percent(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "--" }
        return String(format: "%.0f%%", value)
    }
    private func chart(
        _ points: [SystemTrendSample], maximum: Double?, color: Color, height: CGFloat, grid: Bool = true
    ) -> some View {
        ZStack {
            if grid {
                VStack {
                    ForEach(0..<3, id: \.self) { _ in
                        Rectangle().fill(Color.white.opacity(0.045)).frame(height: 1); Spacer(minLength: 0)
                    }
                }
            }
            SystemTrendLine(points: points, maximum: maximum).stroke(color, lineWidth: 1.5)
        }.frame(height: height).clipped().accessibilityLabel("Recent history, recording while System is open")
    }
    private func meter(_ fraction: Double?, color: Color) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.08))
                if let fraction, fraction.isFinite {
                    Capsule().fill(color).frame(width: geometry.size.width * min(1, max(0, fraction)))
                }
            }
        }.frame(height: 5).padding(.vertical, 3)
    }
    private var pressureColor: Color {
        guard memoryFresh else { return PanelStyle.muted }
        switch memory?.pressure {
        case .normal: return PanelStyle.accent;
        case .warning: return .yellow;
        case .critical: return .red;
        default: return PanelStyle.muted
        }
    }
    private var thermalColor: Color {
        guard memoryFresh else { return PanelStyle.muted }
        switch memory?.thermal {
        case .normal: return PanelStyle.accent;
        case .elevated: return .yellow;
        case .high: return .orange;
        case .critical: return .red;
        default: return PanelStyle.muted
        }
    }
    static func rate(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "--" }
        return HealthPanel.byteLabel(value) + "/s"
    }
    static func uptime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "--" }
        let total = Int(seconds / 60), days = total / 1440, hours = total / 60 % 24
        return days > 0 ? "\(days)d \(hours)h" : hours > 0 ? "\(hours)h \(total % 60)m" : "\(total)m"
    }
}

private struct SystemTrendLine: Shape {
    let points: [SystemTrendSample]
    let maximum: Double?
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for point in SystemDashboardPresentation.vertices(points, maximum: maximum) {
            let position = CGPoint(
                x: rect.minX + rect.width * point.x, y: rect.minY + 1 + max(0, rect.height - 2) * point.y)
            if point.startsSegment { path.move(to: position) } else { path.addLine(to: position) }
        }
        return path
    }
}
private extension View {
    func dashboardCard() -> some View {
        background(PanelStyle.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.06)))
    }
}
