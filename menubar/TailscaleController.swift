import AppKit
import Combine
import SystemConfiguration

// Reads the Tailscale backend and controls only the existing macOS VPN service.
enum TailscaleState: String {
    case connected = "Connected", disconnected = "Disconnected", connecting = "Connecting", disconnecting =
        "Disconnecting", unavailable = "Unavailable"
}
struct TailscaleSnapshot: Equatable {
    var serviceID: String?
    var state: TailscaleState = .unavailable
    var startUptime: TimeInterval?
    var connectedSince: Date?
    var readAt = Date()
    var notice: String?
    var controlsAllowed = true
    var fresh: Bool { let age = Date().timeIntervalSince(readAt); return age >= 0 && age < 45 }
    var canChange: Bool {
        controlsAllowed && fresh && serviceID != nil && (state == .connected || state == .disconnected)
    }
    /// Equal apart from when it was read.
    func sameReading(as other: TailscaleSnapshot) -> Bool {
        var copy = other; copy.readAt = readAt; return copy == self
    }
    func duration(uptime: TimeInterval = ProcessInfo.processInfo.systemUptime, now: Date = Date()) -> String {
        guard fresh, state == .connected else { return "--:--:--" }
        let elapsed: Double?
        if let startUptime {
            elapsed = uptime - startUptime
        } else {
            elapsed = connectedSince.map { now.timeIntervalSince($0) }
        }
        guard let elapsed, elapsed.isFinite, elapsed >= 0, elapsed < 315_576_000 else { return "--:--:--" }
        let seconds = Int(elapsed)
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
    static func reconcile(_ native: TailscaleSnapshot, backendState: String?) -> TailscaleSnapshot {
        var result = native
        let actual: TailscaleState
        switch backendState {
        case "Running": actual = .connected
        case "Stopped", "NeedsLogin", "NeedsMachineAuth": actual = .disconnected
        case "Starting": actual = .connecting
        default: actual = .unavailable
        }
        result.state = actual
        result.controlsAllowed = actual == native.state && actual != .unavailable
        if actual != .connected { result.startUptime = nil; result.connectedSince = nil }
        if actual == .unavailable {
            result.notice = "Tailscale status is unavailable. Open Tailscale to check."
        } else if actual != native.state {
            result.notice =
                "Tailscale and macOS report different states. Use the Tailscale app to change the connection."
        }
        return result
    }
    static func parse(
        id: String, rawStatus: Int32, extended: [String: Any], now: Date = Date(),
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> TailscaleSnapshot {
        let state: TailscaleState =
            [0: .disconnected, 1: .connecting, 2: .connected, 3: .disconnecting][rawStatus] ?? .unavailable
        var snapshot = TailscaleSnapshot(serviceID: id, state: state, readAt: now)
        if state == .connected {
            if let vpn = extended["VPN"] as? [String: Any], let number = vpn["ConnectTime"] as? NSNumber,
                CFGetTypeID(number) != CFBooleanGetTypeID()
            {
                let start = number.doubleValue
                if start.isFinite && start > 0 && start <= uptime { snapshot.startUptime = start }
            }
            if let date = extended["LastStatusChangeTime"] as? Date, date <= now { snapshot.connectedSince = date }
        }
        return snapshot
    }
}
protocol TailscaleBackend {
    func read() -> TailscaleSnapshot
    func change(serviceID: String, connected: Bool) throws
}
struct TailscaleControlError: LocalizedError {
    let errorDescription: String?; init(_ message: String) { errorDescription = message }
}
struct NativeTailscaleBackend: TailscaleBackend {
    static func isTailscale(_ config: [String: Any]) -> Bool {
        guard let interface = config["Interface"] as? [String: Any], interface["Type"] as? String == "VPN" else {
            return false
        }
        let vpn = config["VPN"] as? [String: Any] ?? [:]
        let provider = vpn["NEProviderBundleIdentifier"] as? String ?? interface["SubType"] as? String ?? ""
        return provider.hasPrefix("io.tailscale.")
    }
    private func services() -> [String] {
        guard let preferences = SCPreferencesCreate(nil, "AIUsageBar Tailscale" as CFString, nil),
            let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService],
            let configs = SCPreferencesGetValue(preferences, "NetworkServices" as CFString) as? [String: [String: Any]]
        else { return [] }
        return services.compactMap { service in
            guard SCNetworkServiceGetEnabled(service), let id = SCNetworkServiceGetServiceID(service) as String?,
                let config = configs[id], Self.isTailscale(config)
            else { return nil }
            return id
        }
    }
    private func backendState() -> String? {
        guard
            let executable = [
                "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale",
                "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            ].first(where: {
                FileManager.default.isExecutableFile(atPath: $0)
            })
        else { return nil }
        var environment = ProcessInfo.processInfo.environment
        if environment["HOME"]?.isEmpty != false { environment["HOME"] = NSHomeDirectory() }
        // A pipe can fill before exit or stay open in a descendant.
        guard
            let data = BatteryController.run(
                executable, ["status", "--json", "--peers=false"],
                timeout: 3, environment: environment)
        else { return nil }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["BackendState"] as? String
    }
    func read() -> TailscaleSnapshot {
        let matches = services()
        guard matches.count == 1 else {
            return TailscaleSnapshot(
                notice: matches.isEmpty
                    ? "No enabled Tailscale VPN configuration found. Open Tailscale to set it up."
                    : "Multiple Tailscale VPN configurations found. Open Tailscale to select the connection.")
        }
        let id = matches[0]
        guard let connection = SCNetworkConnectionCreateWithServiceID(nil, id as CFString, nil, nil) else {
            return TailscaleSnapshot(notice: "macOS could not read the Tailscale connection.")
        }
        let status = SCNetworkConnectionGetStatus(connection)
        let extended = SCNetworkConnectionCopyExtendedStatus(connection) as? [String: Any] ?? [:]
        return TailscaleSnapshot.reconcile(
            TailscaleSnapshot.parse(id: id, rawStatus: status.rawValue, extended: extended),
            backendState: backendState())
    }
    func change(serviceID: String, connected: Bool) throws {
        guard services() == [serviceID],
            let connection = SCNetworkConnectionCreateWithServiceID(nil, serviceID as CFString, nil, nil)
        else { throw TailscaleControlError("The Tailscale configuration changed. Refresh and try again.") }
        let state = SCNetworkConnectionGetStatus(connection)
        guard state == .connected || state == .disconnected else {
            throw TailscaleControlError("Tailscale is already changing connection state. Wait for it to finish.")
        }
        if (connected && state == .connected) || (!connected && state == .disconnected) { return }
        let accepted =
            connected ? SCNetworkConnectionStart(connection, nil, true) : SCNetworkConnectionStop(connection, true)
        guard accepted else {
            throw TailscaleControlError(
                "macOS could not \(connected ? "connect" : "disconnect") Tailscale. Open Tailscale or Network Settings to check its access."
            )
        }
    }
}
final class TailscaleController: ObservableObject {
    /// Publishes only when the reading changes or the old one has gone stale.
    /// A same-state reading still renews readAt, which `fresh` and `canChange`
    /// read on demand, so the panel stays honest without a redraw per poll.
    var snapshot = TailscaleSnapshot() {
        willSet { if !snapshot.fresh || !newValue.sameReading(as: snapshot) { objectWillChange.send() } }
    }
    @Published var busy = false
    @Published var error: String?
    private let backend: TailscaleBackend
    private let preview: Bool
    private var timer: Timer?
    private var clockTimer: Timer?
    private var visible = false
    private var panelOpen = false
    private var started = false
    private var reading = false
    private var generation = 0
    private var target: Bool?
    private var deadline: Date?
    private let queue = DispatchQueue(label: "com.aiusagebar.app.tailscale", qos: .utility)
    init(backend: TailscaleBackend = NativeTailscaleBackend(), snapshot: TailscaleSnapshot? = nil) {
        self.backend = backend; preview = snapshot != nil
        if let snapshot { self.snapshot = snapshot }
    }
    deinit { timer?.invalidate(); clockTimer?.invalidate() }
    /// One read at launch; afterwards polling runs only while the panel is
    /// open (its tab badge shows the state), every 2 s on the Tailscale tab or
    /// while a requested change is being confirmed, otherwise every 30 s,
    /// inside the 45 s freshness window. Opening the panel and wake refresh.
    func start() { guard !preview else { return }; started = true; schedule(); refresh() }
    func setPanelOpen(_ open: Bool) {
        guard !preview, open != panelOpen else { return }
        panelOpen = open
        if !open && !busy { generation += 1 }
        if open { refresh() }
        if started { schedule() }
    }
    func setVisible(_ visible: Bool) {
        guard visible != self.visible else { return }
        self.visible = visible; clockTimer?.invalidate(); clockTimer = nil
        guard !preview else { return }
        if visible {
            refresh()
            // Redraws the running VPN active time once a second.
            let clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                self?.objectWillChange.send()
            }
            clock.tolerance = 0.1
            clockTimer = clock
        }
        if started { schedule() }
    }
    private func schedule() {
        timer?.invalidate(); timer = nil
        guard visible || busy || panelOpen else { return }
        let interval: TimeInterval = visible || busy ? 2 : 30
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = interval / 10
        self.timer = timer
    }
    func refresh() {
        guard !preview, !reading else { return }; reading = true
        queue.async { [weak self, generation] in
            guard let self else { return }; let result = self.backend.read()
            DispatchQueue.main.async {
                self.reading = false
                guard self.generation == generation else {
                    if self.panelOpen || self.busy { self.refresh() }
                    return
                }
                self.snapshot = result
                if let target = self.target {
                    let reached = result.state == (target ? .connected : .disconnected)
                    if reached || (self.deadline.map { Date() >= $0 } ?? true) {
                        self.busy = false; self.target = nil; self.deadline = nil
                        if !reached {
                            self.error =
                                "The change has not been confirmed by macOS. Check Tailscale or Network Settings."
                        }
                        if self.started { self.schedule() }
                    }
                }
            }
        }
    }
    func setConnected(_ connected: Bool) {
        guard !preview, !busy, snapshot.canChange, let id = snapshot.serviceID else { return }
        guard snapshot.state != (connected ? .connected : .disconnected) else { return }
        generation += 1  // An earlier poll cannot confirm a new request.
        busy = true; error = nil; target = connected; deadline = Date().addingTimeInterval(20)
        if started { schedule() }
        queue.async { [weak self] in
            guard let self else { return }
            var message: String?
            do { try self.backend.change(serviceID: id, connected: connected) } catch {
                message = error.localizedDescription
            }
            DispatchQueue.main.async {
                if let message {
                    self.error = message; self.busy = false; self.target = nil; self.deadline = nil;
                    if self.started { self.schedule() }
                }
                self.refresh()
            }
        }
    }
    func openTailscale() { NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Tailscale.app")) }
    func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension?VPN") {
            NSWorkspace.shared.open(url)
        }
    }
    var displayState: TailscaleState { snapshot.fresh ? snapshot.state : .unavailable }
    var statusSummary: String {
        "Tailscale: " + displayState.rawValue
            + (displayState == .connected ? "; VPN active time " + snapshot.duration() : "")
    }
    static func badge(_ state: TailscaleState) -> NSImage {
        let color: NSColor =
            state == .connected
            ? .systemGreen : state == .connecting || state == .disconnecting ? .systemOrange : .secondaryLabelColor
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in
            for row in 0..<3 {
                for column in 0..<3 {
                    color.withAlphaComponent(row == 0 && column > 0 || row == 2 && column == 0 ? 0.35 : 1).setFill()
                    NSBezierPath(
                        ovalIn: NSRect(x: CGFloat(column) * 5 + 1, y: CGFloat(row) * 5 + 1, width: 3.5, height: 3.5)
                    ).fill()
                }
            }
            return true
        }; image.isTemplate = false; return image
    }
}
