import AppKit
import Combine
import UserNotifications

/// Local, bounded health monitoring. Only episode/snooze preferences persist.
final class HealthController: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published var snapshot: MacHealthSnapshot?
    @Published var processes: [HealthProcess] = []
    @Published var processReadAt: Date?
    @Published var swapChange: Double?
    @Published var swapInterval: TimeInterval?
    @Published var notificationStatus = "Not enabled"
    @Published var notificationMessage: String?
    @Published var snoozedUntil: Date?
    @Published var refreshing = false
    var openBattery: () -> Void = {}
    var openHealth: () -> Void = {}
    var onChange: () -> Void = {}

    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "com.aiusagebar.app.health", qos: .utility)
    private var timer: Timer?
    private var pressureSource: DispatchSourceMemoryPressure?
    private var observers: [NSObjectProtocol] = []
    private var policy = HealthAlertPolicy()
    private var bootIdentifier: String?
    private var visible = false
    private var sleeping = false
    private var generation = 0
    private var refreshPending = false
    private var before: [HealthProcessPoint] = []
    private var lastProcessUptime: TimeInterval?
    private var swapSamples: [(TimeInterval, UInt64)] = []
    private var requestInProgress = false
    private var started = false
    private var episodeStored = false
    private var center: UNUserNotificationCenter { .current() }

    init(startImmediately: Bool = false, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init()
        let uptime = ProcessInfo.processInfo.systemUptime
        if let until = defaults.object(forKey: "healthSnoozedUntil") as? Date, until > Date() {
            snoozedUntil = until
            policy.snooze(until: uptime + min(3600, until.timeIntervalSinceNow))
        }
        if startImmediately { start() }
    }

    var hasWarning: Bool {
        guard let snapshot, snapshot.fresh else { return false }
        return snapshot.pressure == .warning || snapshot.pressure == .critical || snapshot.thermal == .high
            || snapshot.thermal == .critical
    }
    var severity: HealthSeverity {
        guard let snapshot, snapshot.fresh else { return .unknown }
        if snapshot.pressure == .critical || snapshot.thermal == .critical { return .critical }
        if hasWarning { return .warning }
        return snapshot.pressure == .unknown || snapshot.thermal == .unknown ? .unknown : .normal
    }
    var statusSummary: String {
        guard let snapshot, snapshot.fresh else { return "Mac health: readings unavailable or out of date" }
        return "Mac health: memory \(snapshot.pressure.label), heat \(snapshot.thermal.label)"
    }

    func start() {
        guard !started else { return }; started = true
        bootIdentifier = HealthEpisodePersistence.currentBootIdentifier()
        let uptime = ProcessInfo.processInfo.systemUptime
        for (condition, severity) in HealthEpisodePersistence.restore(
            from: defaults.data(forKey: "healthDeliveredEpisode"), bootIdentifier: bootIdentifier,
            now: Date(), uptime: uptime)
        {
            policy.restoreDelivered(condition: condition, severity: severity, uptime: uptime)
        }
        // One-time cleanup instead of per-sample defaults traffic: legacy
        // unbounded records cannot establish continuity, and an expired snooze
        // key is never consulted again.
        for condition in [HealthCondition.memory, .heat] {
            defaults.removeObject(forKey: "healthDelivered-" + condition.rawValue)
        }
        if snoozedUntil == nil { defaults.removeObject(forKey: "healthSnoozedUntil") }
        episodeStored = defaults.object(forKey: "healthDeliveredEpisode") != nil
        center.delegate = self
        let snooze = UNNotificationAction(identifier: "health-snooze", title: "Snooze 1 hour", options: [])
        let view = UNNotificationAction(identifier: "health-open", title: "Open Health", options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: "mac-health", actions: [view, snooze], intentIdentifiers: [], options: [])
        ])
        updateNotificationSettings()
        refresh()
        // 15 s keeps the toolbar memory readout and the alert policy's 45 s
        // continuity window; tolerance lets macOS coalesce the wakeup.
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = 1.5
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: queue)
        pressure.setEventHandler { [weak self] in DispatchQueue.main.async { self?.refresh() } }
        pressure.resume(); pressureSource = pressure
        observers.append(
            NotificationCenter.default.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.refresh() })
        observers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self else { return }; self.sleeping = true; self.generation += 1
                self.before = []; self.lastProcessUptime = nil; self.swapSamples = []; self.swapChange = nil;
                self.swapInterval = nil
            })
        observers.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self else { return }; self.sleeping = false
                self.policy.resetAfterWake(uptime: ProcessInfo.processInfo.systemUptime)
                self.updateNotificationSettings(); self.refresh()
            })
    }
    deinit {
        timer?.invalidate(); pressureSource?.cancel()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer);
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }
    func setVisible(_ value: Bool) { visible = value; if value { updateNotificationSettings(); refresh() } }

    func refresh() {
        guard !sleeping else { return }
        if refreshing { refreshPending = true; return }
        refreshing = true
        let readGeneration = generation
        let readProcesses = visible || hasWarning
        let processDue = lastProcessUptime.map { ProcessInfo.processInfo.systemUptime - $0 >= 12 } ?? true
        let prior = before
        queue.async { [weak self] in
            let sample = HealthMetrics.read()
            let warning =
                sample.pressure == .warning || sample.pressure == .critical || sample.thermal == .high
                || sample.thermal == .critical
            let wantsProcesses = readProcesses || warning
            let points: [HealthProcessPoint]? = wantsProcesses && processDue ? HealthMetrics.processSample() : nil
            let groups = points.map { HealthMetrics.processGroups(before: prior, after: $0) }
            DispatchQueue.main.async {
                guard let self else { return }; self.refreshing = false
                let pending = self.refreshPending; self.refreshPending = false
                guard !self.sleeping, self.generation == readGeneration else {
                    if !self.sleeping { self.refresh() }; return
                }
                self.snapshot = sample
                self.updateSwap(sample)
                if let points, self.visible || warning || self.hasWarning {
                    self.before = points; self.lastProcessUptime = sample.uptime
                    self.processes = groups ?? []; self.processReadAt = points.isEmpty ? nil : sample.readAt
                } else if !wantsProcesses {
                    self.before = []; self.lastProcessUptime = nil
                    if !self.processes.isEmpty { self.processes = [] }
                    if self.processReadAt != nil { self.processReadAt = nil }
                }
                let memory: HealthSeverity =
                    !sample.fresh
                    ? .unknown
                    : sample.pressure == .critical
                        ? .critical
                        : sample.pressure == .warning ? .warning : sample.pressure == .normal ? .normal : .unknown
                let heat: HealthSeverity =
                    !sample.fresh
                    ? .unknown
                    : sample.thermal == .critical
                        ? .critical
                        : sample.thermal == .high ? .warning : sample.thermal == .unknown ? .unknown : .normal
                let alerts = self.policy.evaluate(memory: memory, heat: heat, uptime: sample.uptime)
                if let deadline = self.policy.snoozedUntil, deadline > sample.uptime {
                    let until = Date().addingTimeInterval(deadline - sample.uptime)
                    if self.snoozedUntil.map({ abs($0.timeIntervalSince(until)) > 1 }) ?? true {
                        self.snoozedUntil = until; self.defaults.set(until, forKey: "healthSnoozedUntil")
                    }
                } else if self.snoozedUntil != nil {
                    self.snoozedUntil = nil; self.defaults.removeObject(forKey: "healthSnoozedUntil")
                }
                self.persistEpisodes()
                if self.notificationStatus == "Enabled" { for alert in alerts { self.sendAlert(alert) } }
                self.onChange()
                if pending { self.refresh() }
            }
        }
    }

    private func updateSwap(_ sample: MacHealthSnapshot) {
        guard sample.fresh, let used = sample.swapUsed else {
            swapSamples = []; swapChange = nil; swapInterval = nil; return
        }
        if let last = swapSamples.last, sample.uptime <= last.0 || sample.uptime - last.0 > 45 { swapSamples = [] }
        // Keep the five-minute trend small even if native events arrive in bursts.
        if swapSamples.last.map({ sample.uptime - $0.0 >= 5 }) ?? true { swapSamples.append((sample.uptime, used)) }
        swapSamples.removeAll { sample.uptime - $0.0 > 300 }
        if let first = swapSamples.first, sample.uptime - first.0 >= 10 {
            swapChange = Double(used) - Double(first.1); swapInterval = sample.uptime - first.0
        } else {
            swapChange = nil; swapInterval = nil
        }
    }

    func enableNotifications() {
        center.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                if settings.authorizationStatus == .denied {
                    self.notificationMessage =
                        "Allow AI Usage in System Settings > Notifications. Toolbar warnings stay visible."
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                } else {
                    self.requestNotificationPermission()
                }
            }
        }
    }
    private func updateNotificationSettings() {
        center.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                let wasEnabled = self.notificationStatus == "Enabled"
                switch settings.authorizationStatus {
                case .authorized, .provisional:
                    self.notificationStatus = "Enabled"
                    if !wasEnabled {
                        self.notificationMessage =
                            "Warnings are enabled. macOS Focus and notification settings control pop-ups."
                    }
                case .denied: self.notificationStatus = "Blocked in macOS"
                case .notDetermined: self.notificationStatus = "Not enabled"
                @unknown default: self.notificationStatus = "Unavailable"
                }
                if self.notificationStatus == "Enabled" && !wasEnabled {
                    self.policy.resetAfterWake(uptime: ProcessInfo.processInfo.systemUptime); self.refresh()
                }
            }
        }
    }
    private func requestNotificationPermission() {
        guard !requestInProgress else { return }; requestInProgress = true
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            DispatchQueue.main.async {
                guard let self else { return }; self.requestInProgress = false
                self.notificationMessage =
                    error == nil
                    ? granted
                        ? "Warnings are enabled. macOS Focus and notification settings control pop-ups."
                        : "Allow notifications in System Settings to receive pop-up warnings."
                    : "macOS could not enable notifications. Toolbar warnings remain available."
                self.updateNotificationSettings()
            }
        }
    }

    private func sendAlert(_ alert: HealthAlert) {
        let content = UNMutableNotificationContent()
        content.title =
            alert.condition == .memory
            ? alert.severity == .critical ? "Mac memory pressure is critical" : "Mac memory is under pressure"
            : alert.severity == .critical ? "Your Mac needs to cool down" : "Your Mac is running hot"
        content.body =
            alert.condition == .memory
            ? "Save work, close unused apps or tabs, and pause optional heavy jobs. Open Health to review memory-heavy apps."
            : "Pause optional heavy work, keep ventilation clear, or consider Low Power Mode. Open Health to review CPU-heavy apps."
        content.categoryIdentifier = "mac-health"; content.sound = .default
        content.threadIdentifier = "mac-health"
        let request = UNNotificationRequest(
            identifier: "health-" + alert.condition.rawValue, content: content, trigger: nil)
        center.add(request) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                if error == nil {
                    self.policy.markDelivered(alert, uptime: ProcessInfo.processInfo.systemUptime);
                    self.persistEpisodes()
                    self.notificationMessage = "Warning sent to macOS. Open Health for suggested fixes."
                } else {
                    self.notificationMessage = "macOS could not deliver the warning. Use the toolbar Health button."
                }
            }
        }
    }
    func testNotification() {
        guard notificationStatus == "Enabled" else {
            notificationMessage = "Enable notifications first to send a test warning."; enableNotifications(); return
        }
        let content = UNMutableNotificationContent(); content.title = "AI Usage health warning test"
        content.body = "Notifications are working. Real warnings open Health and show suggested fixes."
        content.categoryIdentifier = "mac-health"; content.sound = .default
        center.add(UNNotificationRequest(identifier: "health-test", content: content, trigger: nil)) {
            [weak self] error in
            DispatchQueue.main.async {
                self?.notificationMessage =
                    error == nil
                    ? "Test sent to macOS. Check its banner or Notification Centre."
                    : "macOS could not send the test. Check notification settings."
            }
        }
    }
    func snoozeAlerts() {
        let until = Date().addingTimeInterval(3600); snoozedUntil = until
        policy.snooze(until: ProcessInfo.processInfo.systemUptime + 3600);
        defaults.set(until, forKey: "healthSnoozedUntil")
        center.removePendingNotificationRequests(withIdentifiers: ["health-memory", "health-heat"])
        notificationMessage = "Pop-up warnings are snoozed for one hour. Toolbar status stays visible."; onChange()
    }
    func resumeAlerts() {
        snoozedUntil = nil; defaults.removeObject(forKey: "healthSnoozedUntil");
        policy.snooze(until: ProcessInfo.processInfo.systemUptime); notificationMessage = "Pop-up warnings resumed.";
        refresh()
    }
    func openActivityMonitor() {
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"),
            configuration: NSWorkspace.OpenConfiguration())
    }

    private func persistEpisodes() {
        var delivered: [HealthCondition: HealthSeverity] = [:]
        for condition in [HealthCondition.memory, .heat] {
            if let severity = policy.deliveredSeverity(for: condition) { delivered[condition] = severity }
        }
        // Nothing is written outside a delivered episode. During one the stamp
        // is refreshed each sample, because restore only trusts records under
        // 45 s old.
        if let sample = snapshot, sample.fresh,
            let record = HealthEpisodePersistence.encode(
                delivered: delivered,
                bootIdentifier: bootIdentifier, observedAt: sample.readAt, uptime: sample.uptime)
        {
            defaults.set(record, forKey: "healthDeliveredEpisode"); episodeStored = true
        } else if episodeStored {
            defaults.removeObject(forKey: "healthDeliveredEpisode"); episodeStored = false
        }
    }
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) { completionHandler([.banner, .list, .sound]) }
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            if response.actionIdentifier == "health-snooze" {
                self?.snoozeAlerts()
            } else if response.actionIdentifier != UNNotificationDismissActionIdentifier {
                self?.openHealth()
            }
            completionHandler()
        }
    }
}
