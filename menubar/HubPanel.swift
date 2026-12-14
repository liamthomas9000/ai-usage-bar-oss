import AppKit
import SwiftUI
import Combine

final class ClipboardPanelState: ObservableObject {
    @Published var search = ""
    @Published var category: ClipKind?
}

final class HubModel: ObservableObject {
    @Published var report: Report?
    @Published var items: [MenubarItem] = []
    @Published var error: String?
    @Published var refreshing = false
    @Published var pinned = false
    @Published var selectedTab = 0
    @Published var panelVisible = false
    let clipboardPanelState = ClipboardPanelState()
    var refreshAction: () -> Void = {}
    var closeAction: () -> Void = {}
    var pinAction: (Bool) -> Void = { _ in }
    let clipboard: ClipboardStore
    let battery = BatteryController()
    let health: HealthController
    let system: SystemStatusController
    private let controllerUpdatesEnabled: Bool
    let tailscale: TailscaleController
    let sound: SoundController
    let fluidVoice: FluidVoiceStore
    init(
        clipboard: ClipboardStore? = nil, fluidVoice: FluidVoiceStore? = nil, sound: SoundController? = nil,
        tailscale: TailscaleController? = nil, health: HealthController? = nil, system: SystemStatusController? = nil,
        controllerUpdatesEnabled: Bool = true
    ) {
        self.controllerUpdatesEnabled = controllerUpdatesEnabled
        self.health = health ?? HealthController()
        self.system = system ?? SystemStatusController()
        self.tailscale = tailscale ?? TailscaleController()
        self.sound = sound ?? SoundController()
        self.fluidVoice = fluidVoice ?? FluidVoiceStore()
        let mode = UserDefaults.standard.string(forKey: "clipboardRetention") ?? "session"
        self.clipboard =
            clipboard
            ?? ClipboardStore(
                storage: mode == "session"
                    ? nil
                    : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
                        ".config/aiusagebar/clipboard/history.json"),
                retention: mode == "session" ? .greatestFiniteMagnitude : mode == "week" ? 604800 : 86400,
                maxItems: mode == "week" ? 500 : 200)
        if clipboard == nil { self.clipboard.paused = !UserDefaults.standard.bool(forKey: "captureClipboard") }
    }
    var cards: [(MenubarItem, ReportAccount?)] {
        let accounts = Dictionary(
            (report?.accounts ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var seen = Set<String>()
        return items.filter { $0.visible && seen.insert($0.accountId).inserted }.map { ($0, accounts[$0.accountId]) }
    }
    /// Publishes only what changed, so an unchanged refresh re-renders nothing.
    func update(report: Report?, error: String?, refreshing: Bool) {
        if self.report != report { self.report = report }
        if self.error != error { self.error = error }
        if self.refreshing != refreshing { self.refreshing = refreshing }
    }
    func updateVisibleControllers() {
        // Native geometry fixtures render the real views with inert readers.
        // The running toolbar always uses the default live lifecycle.
        guard controllerUpdatesEnabled else { return }
        battery.setVisible(panelVisible && selectedTab == 3)
        fluidVoice.setVisible(panelVisible && selectedTab == 4)
        sound.setVisible(panelVisible && selectedTab == 5)
        tailscale.setVisible(panelVisible && selectedTab == 6)
        tailscale.setPanelOpen(panelVisible)
        health.setVisible(panelVisible && selectedTab == 7)
        system.setVisible(panelVisible && selectedTab == 7)
    }
}
enum PanelStyle {
    static let card = Color(white: 0.075)
    static let muted = Color(white: 0.57)
    static let accent = Color(red: 0.44, green: 0.83, blue: 0.67)
    static func usageColor(_ window: ReportWindow?, accountError: String? = nil) -> Color {
        let pace = UsagePresentation.pace(window: window, accountError: accountError)
        return pace == .neutral ? muted : Color(nsColor: pace.color)
    }
    static func date(_ raw: String?) -> String { raw.map(Timestamps.display) ?? "No reset reported" }
}
struct HubPanel: View {
    @ObservedObject var hub: HubModel
    let width: CGFloat
    let height: CGFloat
    // Keep command/notification IDs stable when a tab is removed.
    static let tabs: [(id: Int, title: String, icon: String)] = [
        (0, "AI Usage", "chart.bar.fill"), (1, "Clipboard", "doc.on.clipboard"),
        (3, "Battery", "battery.100percent"), (4, "FluidVoice", "waveform"),
        (5, "Sound", "speaker.wave.2.fill"), (6, "Tailscale", "network"),
        (7, "System", "gauge.with.dots.needle.50percent"),
    ]
    private var selectedTab: (id: Int, title: String, icon: String) {
        Self.tabs.first { $0.id == hub.selectedTab } ?? Self.tabs[0]
    }
    var body: some View {
        // The hosting view outlives a closed popover. Mounting nothing while
        // closed stops every subview, the tab badges included, from
        // observing its controller and re-rendering in the background.
        Group {
            if hub.panelVisible { panel }
        }.frame(width: width, height: height).background(Color(white: 0.025)).foregroundStyle(.white)
            .preferredColorScheme(.dark)
            .onExitCommand(perform: hub.closeAction)
            .onChange(of: hub.selectedTab) { _ in hub.updateVisibleControllers() }
    }
    private var panel: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                HStack(spacing: 9) {
                    Image(systemName: selectedTab.icon).foregroundStyle(PanelStyle.accent);
                    Text(selectedTab.title).font(.system(size: 21, weight: .semibold)).foregroundStyle(.white)
                }
                Spacer()
                if hub.selectedTab == 0 {
                    Button(action: hub.refreshAction) {
                        Image(systemName: "arrow.clockwise").rotationEffect(.degrees(hub.refreshing ? 180 : 0))
                    }.disabled(hub.refreshing).help("Refresh provider usage")
                }
                Button {
                    hub.pinned.toggle(); hub.pinAction(hub.pinned)
                } label: {
                    Image(systemName: hub.pinned ? "pin.fill" : "pin")
                }.help("Keep panel open")
                Button(action: hub.closeAction) { Image(systemName: "xmark") }.help("Close panel")
            }.buttonStyle(.plain).foregroundStyle(PanelStyle.muted)
            Group {
                switch hub.selectedTab {
                case 1: ClipboardPanel(store: hub.clipboard, state: hub.clipboardPanelState)
                case 3: BatteryPanel(controller: hub.battery)
                case 4: FluidVoicePanel(store: hub.fluidVoice)
                case 5:
                    SoundPanel(
                        controller: hub.sound,
                        keepOpen: {
                            hub.pinned = true; hub.pinAction(true)
                        })
                case 6: TailscalePanel(controller: hub.tailscale)
                case 7: HealthPanel(controller: hub.health, system: hub.system)
                default: UsagePanel(hub: hub)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
            HStack(spacing: width >= 760 ? 3 : 5) {
                Spacer()
                ForEach(Self.tabs, id: \.id) { tab in
                    Button {
                        hub.selectedTab = tab.id
                    } label: {
                        HStack(spacing: width >= 760 ? 5 : 6) {
                            if tab.id == 3 {
                                BatteryTabBadge(controller: hub.battery)
                            } else if tab.id == 6 {
                                TailscaleTabBadge(controller: hub.tailscale)
                            } else {
                                Image(systemName: tab.icon)
                            }
                            if width >= 760 || hub.selectedTab == tab.id {
                                Text(tab.title).fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .font(.system(size: width >= 760 ? 11 : 12, weight: .medium)).padding(
                            .horizontal, width >= 760 ? 6 : 8
                        ).padding(.vertical, 10)
                        .foregroundStyle(hub.selectedTab == tab.id ? Color.white : PanelStyle.muted)
                        .background(
                            hub.selectedTab == tab.id ? Color.white.opacity(0.12) : .clear,
                            in: RoundedRectangle(cornerRadius: 11))
                    }.buttonStyle(.plain).help(tab.title).accessibilityLabel(tab.title)
                }
                Spacer()
            }
        }.padding(22)
    }
}
private struct BatteryTabBadge: View {
    @ObservedObject var controller: BatteryController
    var body: some View {
        let snapshot = controller.snapshot
        let percent = snapshot?.fresh == true ? snapshot?.percent : nil
        let text = snapshot?.fresh == true && snapshot?.present == false ? "AC" : percent.map(String.init) ?? "--"
        Image(
            nsImage: BatteryBadge.image(
                text: text, percent: percent,
                charging: snapshot?.fresh == true && snapshot?.charging == true && snapshot?.charged != true)
        )
        .frame(width: 34, height: 18)
        .accessibilityLabel(percent.map { "Battery charge \($0) percent" } ?? "Battery charge unavailable")
    }
}
private struct UsagePanel: View {
    @ObservedObject var hub: HubModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("\(hub.cards.count) accounts").fontWeight(.medium)
                Text("·").foregroundStyle(PanelStyle.muted)
                Text("Percentage remaining").foregroundStyle(PanelStyle.muted)
                Spacer()
                if hub.refreshing {
                    ProgressView().controlSize(.small); Text("Updating").foregroundStyle(PanelStyle.muted)
                }
            }.font(.system(size: 12))
            if let error = hub.error {
                Text("Display unavailable: " + error).font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
            if hub.cards.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "chart.bar").font(.largeTitle).foregroundStyle(PanelStyle.accent)
                    Text("Add your first account").font(.headline)
                    Text(
                        "Copy a provider from config.example.json to config.json, set enabled to true, then reopen AIUsageBar."
                    )
                    .foregroundStyle(PanelStyle.muted).multilineTextAlignment(.center)
                    Button("Open settings folder") {
                        NSWorkspace.shared.open(MenubarConfig.path.deletingLastPathComponent())
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 16) {
                    Text("Account").frame(width: 180, alignment: .leading)
                    Text("Session left").frame(width: 116, alignment: .leading)
                    Text("Weekly left").frame(width: 116, alignment: .leading)
                    Text("Connection / reading").frame(maxWidth: .infinity, alignment: .leading)
                }.font(.system(size: 10, weight: .medium)).foregroundStyle(PanelStyle.muted).padding(.horizontal, 14)
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 7) {
                        ForEach(hub.cards, id: \.0.accountId) { item, account in
                            UsageAccountRow(item: item, account: account)
                        }
                    }
                }

                Text(
                    "Top bar shows weekly remaining. At the current pace: blue means under 90% used by reset; green 90 to 100%; yellow runs out up to 30 hours early; red over 30 hours early or 0% remaining. Grey * readings are not live."
                ).font(.system(size: 11)).foregroundStyle(PanelStyle.muted)
            }
        }
    }
}
private struct UsageAccountRow: View {
    let item: MenubarItem
    let account: ReportAccount?
    @State private var details = false
    private var provider: String {
        ["claude": "Claude", "chatgpt": "ChatGPT", "gemini": "Gemini"][item.icon] ?? item.icon.capitalized
    }
    private var weekly: ReportWindow? { account?.window("weekly") }
    private var latest: ReportWindow? { weekly ?? account?.window("rolling_5h") }
    private var fresh: Bool { latest?.measurable == true && latest?.stale == false && account?.quotaError == nil }
    private var lastKnown: Bool {
        UsagePresentation.menuText(window: latest, accountError: account?.quotaError).hasSuffix("*")
    }
    private var recovery: String {
        if let error = account?.quotaError { return error }
        if weekly?.measurable == true && weekly?.stale == true { return "Last reading is old" }
        return "Waiting for a provider reading"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                HStack(spacing: 9) {
                    if let image = IconStore.shared.image(named: item.icon, template: true, pointSize: 18) {
                        Image(nsImage: image).resizable().frame(width: 18, height: 18)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(provider).font(.system(size: 13, weight: .semibold))
                        Text(
                            item.label
                                + (account?.resets.map { " · \($0.available) reset" + ($0.available == 1 ? "" : "s") }
                                    ?? "")
                        ).font(.system(size: 10)).foregroundStyle(PanelStyle.muted)
                        if let next = account?.resets?.expiresAt.first {
                            Text("1 ends " + PanelStyle.date(next)).font(.system(size: 9)).foregroundStyle(.orange)
                        }
                    }
                }.frame(width: 180, alignment: .leading)
                limit(account?.window("rolling_5h"), missing: "Unavailable").frame(width: 116, alignment: .leading)
                limit(weekly).frame(width: 116, alignment: .leading)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Circle().fill(fresh ? PanelStyle.accent : lastKnown ? PanelStyle.muted : Color.orange).frame(
                            width: 5, height: 5)
                        Text(fresh ? "Current reading" : lastKnown ? "Last verified reading" : "Needs attention").font(
                            .system(size: 10, weight: .medium))
                        Spacer(minLength: 0)
                        Button {
                            details.toggle()
                        } label: {
                            Image(systemName: details ? "chevron.up" : "chevron.down")
                        }.buttonStyle(.plain).help("More limits and connection details")
                    }
                    Text(fresh || lastKnown ? PanelStyle.date(latest?.lastReadingAt) : recovery).font(.system(size: 9))
                        .foregroundStyle(PanelStyle.muted).fixedSize(horizontal: false, vertical: true)
                    if let error = account?.refreshError {
                        Text("Retrying automatically").font(.system(size: 9)).foregroundStyle(PanelStyle.muted).help(
                            error)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if details {
                Divider().overlay(Color.white.opacity(0.08))
                if let error = account?.quotaError {
                    Text(error).font(.system(size: 10)).foregroundStyle(.orange).textSelection(.enabled)
                }
                if let error = account?.refreshError { Text(error).font(.system(size: 10)).foregroundStyle(.orange) }
                ForEach(account?.windows ?? [], id: \.type) { window in
                    HStack {
                        Text(window.displayName).font(.system(size: 10, weight: .medium))
                        Spacer()
                        Text(
                            window.measurable
                                ? UsagePresentation.text(
                                    fraction: window.usedFraction, mode: "remaining", estimated: window.estimated)
                                : "Unavailable"
                        ).font(.system(size: 10)).monospacedDigit()
                            .foregroundStyle(PanelStyle.usageColor(window, accountError: account?.quotaError))
                            .help(UsagePresentation.paceSummary(window: window, accountError: account?.quotaError))
                        Text(UsagePresentation.paceSummary(window: window, accountError: account?.quotaError))
                            .font(.system(size: 10)).foregroundStyle(PanelStyle.muted)
                        Text((window.stale ? "Last known: " : "Read: ") + PanelStyle.date(window.lastReadingAt)).font(
                            .system(size: 9)
                        ).foregroundStyle(PanelStyle.muted)
                    }
                }
                ForEach(account?.resets?.expiresAt ?? [], id: \.self) { expiry in
                    Text("Banked full reset, use by " + PanelStyle.date(expiry)).font(.system(size: 10))
                        .foregroundStyle(PanelStyle.muted)
                }

            }
        }.padding(14).background(PanelStyle.card, in: RoundedRectangle(cornerRadius: 12)).overlay(
            RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.08)))
    }
    @ViewBuilder private func limit(_ window: ReportWindow?, missing: String = "Unavailable") -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(
                window?.measurable == true
                    ? UsagePresentation.compact(fraction: window?.usedFraction, estimated: window?.estimated == true)
                    : "--"
            )
            .font(.system(size: 15, weight: .semibold)).monospacedDigit()
            .foregroundStyle(PanelStyle.usageColor(window, accountError: account?.quotaError))
            .help(UsagePresentation.paceSummary(window: window, accountError: account?.quotaError))
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.09))
                    if let remaining = window?.remaining {
                        Capsule().fill(PanelStyle.usageColor(window, accountError: account?.quotaError)).frame(
                            width: max(0, geo.size.width * remaining))
                    }
                }
            }.frame(height: 4)
            let now = Date()
            if let reset = Timestamps.parse(window?.resetsAt), reset > now, window?.measurable == true {
                Text(timerInterval: now...reset, countsDown: true).font(.system(size: 10)).monospacedDigit()
                    .foregroundStyle(PanelStyle.muted).help(PanelStyle.date(window?.resetsAt))
            } else {
                Text(missing).font(.system(size: 9)).foregroundStyle(PanelStyle.muted)
            }
        }
    }
}
private struct ClipboardThumbnail: View {
    let store: ClipboardStore
    let entry: ClipEntry
    @State private var image: NSImage?

    var body: some View {
        Color.clear.frame(height: 110)
            .overlay {
                if let image { Image(nsImage: image).resizable().scaledToFit() }
            }
            .task(id: entry.id) {
                let result = await store.loadThumbnail(for: entry)
                if !Task.isCancelled { image = result }
            }
    }
}

private struct ClipboardPanel: View {
    @ObservedObject var store: ClipboardStore
    @ObservedObject var state: ClipboardPanelState
    @State private var confirmClear = false
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 10) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(PanelStyle.muted);
                    TextField("Search history", text: $state.search).textFieldStyle(.plain)
                }.padding(9).frame(maxWidth: 220).background(
                    Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10)
                ).overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.1)))
                Spacer()
                Button {
                    store.paused.toggle(); UserDefaults.standard.set(!store.paused, forKey: "captureClipboard")
                } label: {
                    Image(systemName: store.paused ? "play.fill" : "pause.fill")
                }.help(store.paused ? "Resume clipboard history" : "Pause clipboard history")
                Button {
                    confirmClear = true
                } label: {
                    Image(systemName: "trash")
                }.help("Clear history").disabled(store.entries.isEmpty)
            }.buttonStyle(.plain)
            HStack(spacing: 6) {
                filter("All", kind: nil)
                ForEach(ClipKind.allCases, id: \.self) { kind in filter(kind.rawValue.capitalized, kind: kind) }
            }
            let entries = store.filtered(kind: state.category, search: state.search)
            if entries.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "doc.on.clipboard").font(.system(size: 30)).foregroundStyle(PanelStyle.muted);
                    Text(
                        store.paused
                            ? "Press play to start clipboard history"
                            : state.search.isEmpty ? "Copy something to start your history" : "No matching copies"
                    ).font(.system(size: 14, weight: .medium));
                    Text("Sensitive copy filtering is best effort. History stays on this Mac.").font(.caption)
                        .foregroundStyle(PanelStyle.muted)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(entries) { entry in
                            Button {
                                store.copy(entry)
                            } label: {
                                VStack(alignment: .leading, spacing: 12) {
                                    HStack {
                                        Image(systemName: icon(entry.kind)).foregroundStyle(PanelStyle.accent);
                                        Text(entry.copiedAt, style: .relative).font(.system(size: 10)).foregroundStyle(
                                            PanelStyle.muted);
                                        Spacer()
                                    }
                                    if entry.kind == .images { ClipboardThumbnail(store: store, entry: entry) }
                                    Text(entry.title).font(.system(size: 12, weight: .medium)).lineLimit(
                                        entry.kind == .images ? 2 : 8
                                    ).multilineTextAlignment(.leading)
                                    Spacer(minLength: 0)
                                    Text("Click to copy").font(.system(size: 10)).foregroundStyle(PanelStyle.muted)
                                }.padding(14).frame(width: 176, height: 204, alignment: .topLeading).background(
                                    PanelStyle.card, in: RoundedRectangle(cornerRadius: 14)
                                ).overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.08)))
                            }.buttonStyle(.plain).contextMenu {
                                Button("Copy") { store.copy(entry) };
                                Button("Delete", role: .destructive) { store.delete(entry.id) }
                            }
                        }
                    }
                }
            }
            HStack {
                Text(store.paused ? "History paused" : store.status); Spacer(); Text(store.retentionDescription)
            }.font(.system(size: 10)).foregroundStyle(PanelStyle.muted)
        }.alert("Clear clipboard history?", isPresented: $confirmClear) {
            Button("Cancel", role: .cancel) {}; Button("Clear", role: .destructive) { store.clear() }
        } message: {
            Text("This deletes saved history. Your current clipboard is kept.")
        }
    }
    func filter(_ title: String, kind: ClipKind?) -> some View {
        Button {
            state.category = kind
        } label: {
            Text(title).font(.system(size: 11, weight: .medium)).padding(.horizontal, 11).padding(.vertical, 6)
                .foregroundStyle(state.category == kind ? .white : PanelStyle.muted).background(
                    state.category == kind ? Color.white.opacity(0.13) : .clear, in: Capsule())
        }.buttonStyle(.plain)
    }
    func icon(_ kind: ClipKind) -> String {
        switch kind {
        case .text: return "text.alignleft";
        case .links: return "link";
        case .images: return "photo";
        case .files: return "doc"
        }
    }
}
