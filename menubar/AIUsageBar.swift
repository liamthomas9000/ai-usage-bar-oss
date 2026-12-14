import AppKit
import Foundation
import SwiftUI

// MARK: - Config (~/.config/aiusagebar/config.json)

struct MenubarItem {
    let accountId: String
    let icon: String
    let label: String
    let show: Bool
    /// Optional `hide_after`: a cancelled plan leaves the bar once it lapses.
    var hideAfter: Date? = nil
    var visible: Bool { show && Date() < (hideAfter ?? .distantFuture) }
}

final class MenubarConfig {
    static let path: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/aiusagebar/config.json")
    }()

    static let defaultJSON: [String: Any] = ["accounts": [], "refresh_seconds": 120]
    let python: String
    let invalid: Bool
    private(set) var displayMode: String
    private(set) var colour: Bool
    private(set) var template: Bool
    private(set) var refreshSeconds: Int
    private(set) var items: [MenubarItem]
    static let io = DispatchQueue(label: "com.aiusagebar.app.config", qos: .utility)

    init(_ dict: [String: Any] = MenubarConfig.defaultJSON) {
        let rows = dict["accounts"] as? [[String: Any]]
        self.invalid =
            rows == nil
            || rows?.contains(where: { row in
                row["enabled"] as? Bool != false
                    && (row["id"] as? String == nil || row["path"] as? String == nil
                        || !IconStore.bundledNames.contains(row["provider"] as? String ?? ""))
            }) == true
        self.python = ((dict["python"] as? NSString) ?? "/usr/bin/python3").expandingTildeInPath
        self.displayMode = (dict["display_mode"] as? String) == "used" ? "used" : "remaining"
        self.colour = (dict["colour"] as? Bool) ?? true
        self.template = (dict["template"] as? Bool) ?? true
        self.refreshSeconds = min(3600, max(30, (dict["refresh_seconds"] as? Int) ?? 120))
        self.items = MenubarConfig.parseItems(dict["accounts"])
    }

    static func parseItems(_ value: Any?) -> [MenubarItem] {
        guard let array = value as? [[String: Any]] else { return [] }
        return array.compactMap { entry in
            guard let id = entry["id"] as? String, entry["enabled"] as? Bool != false else { return nil }
            let icon = (entry["provider"] as? String) ?? "?"
            // Hand-written configs may lack `label`; fall back to the id.
            let label = (entry["label"] as? String) ?? id
            let show = (entry["show"] as? Bool) ?? true
            return MenubarItem(
                accountId: id, icon: icon, label: label, show: show,
                hideAfter: Timestamps.parse(entry["hide_after"] as? String))
        }
    }

    static func loadOrCreate(
        at path: URL = MenubarConfig.path, resources: URL? = Bundle.main.resourceURL
    ) -> [String: Any]? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let fm = FileManager.default
        let folder = path.deletingLastPathComponent()
        do {
            try fm.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard (try fm.attributesOfItem(atPath: folder.path))[.type] as? FileAttributeType == .typeDirectory else {
                return nil
            }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            let sample = "config.example.json"
            if let source = resources?.appendingPathComponent(sample),
                !fm.fileExists(atPath: folder.appendingPathComponent(sample).path),
                let data = try? Data(contentsOf: source)
            {
                let destination = folder.appendingPathComponent(sample)
                try data.write(to: destination, options: .withoutOverwriting)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            }
            if !fm.fileExists(atPath: path.path) {
                let data = try JSONSerialization.data(withJSONObject: defaultJSON, options: [.prettyPrinted])
                try data.write(to: path, options: .withoutOverwriting)
            }
            let attrs = try fm.attributesOfItem(atPath: path.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                (attrs[.referenceCount] as? NSNumber)?.intValue == 1,
                (attrs[.size] as? NSNumber)?.intValue ?? Int.max <= 1048576
            else { return nil }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
            return try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any]
        } catch { return nil }
    }

    func toggleColour() {
        colour.toggle()
        Self.io.async { [colour] in
            guard var latest = Self.loadOrCreate() else { return }
            latest["colour"] = colour
            if let data = try? JSONSerialization.data(withJSONObject: latest, options: [.prettyPrinted]) {
                try? data.write(to: Self.path, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.path.path)
            }
        }
    }
}

// MARK: - CLI runner

enum CLIResult {
    case success(Data)
    case failure(reason: String, logLine: String)
}

enum CLIRunner {
    static let maxOutputBytes = 8_000_000

    static func run(
        python: String, force: Bool,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        resources: URL? = Bundle.main.resourceURL,
        completion: @escaping (CLIResult) -> Void
    ) {
        DispatchQueue.global(qos: .utility).async {
            launch(python: python, command: force ? "refresh" : "poll", home: home, resources: resources,
                   timeoutSeconds: 45, completion: completion)
        }
    }

    private static func launch(
        python: String, command: String, home: URL, resources: URL?, timeoutSeconds: TimeInterval, completion: @escaping (CLIResult) -> Void
    ) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        guard let resources, python.hasPrefix("/") else {
            completion(.failure(reason: "Check the Python path and app installation", logLine: "Invalid paths"))
            return
        }
        process.currentDirectoryURL = resources
        process.arguments = ["-E", "-s", "-B", "-m", "aiusage.cli", command]
        process.environment = [
            "HOME": home.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8",
        ]
        let stdout = Pipe()
        let reader = stdout.fileHandleForReading
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let lock = NSLock()
        var didFinish = false
        var output = Data()
        var overflow = false
        let eof = DispatchSemaphore(value: 0)
        func finishOnce(_ result: CLIResult) {
            lock.lock()
            let alreadyDone = didFinish
            didFinish = true
            lock.unlock()
            if !alreadyDone { completion(result) }
        }

        reader.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; eof.signal(); return }
            lock.lock()
            if output.count + chunk.count <= maxOutputBytes { output.append(chunk) } else { overflow = true }
            lock.unlock()
        }
        process.terminationHandler = { process in
            // Give the pipe a moment to drain after exit. After EOF the
            // handler has already detached itself, so closing is race-free;
            // if a grandchild still holds the write end, just detach and let
            // the Pipe close its descriptors when it is released.
            if eof.wait(timeout: .now() + 2) == .success {
                try? reader.close()
            } else {
                reader.readabilityHandler = nil
            }
            lock.lock()
            let data = output, tooLarge = overflow
            output = Data()
            lock.unlock()
            if process.terminationStatus != 0 {
                finishOnce(
                    .failure(
                        reason: "Check config.json and the Python installation",
                        logLine: "aiusage \(command) exited \(process.terminationStatus)"))
            } else if tooLarge {
                finishOnce(
                    .failure(
                        reason: "aiusage \(command) output was too large",
                        logLine: "aiusage \(command) output was too large"))
            } else {
                finishOnce(.success(data))
            }
        }

        do {
            try process.run()
        } catch {
            reader.readabilityHandler = nil
            finishOnce(
                .failure(
                    reason: "Check the Python path in config.json",
                    logLine: "could not launch aiusage"))
            return
        }

        // A wedged child must not block the next refresh: report the timeout
        // now, then escalate SIGTERM to SIGKILL so the process is reaped.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) {
            guard process.isRunning else { return }
            finishOnce(
                .failure(
                    reason: "aiusage \(command) timed out after \(Int(timeoutSeconds))s",
                    logLine: "aiusage \(command) timed out after \(Int(timeoutSeconds))s"))
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }
}

// MARK: - Provider logos

final class IconStore {
    static let shared = IconStore()

    static let bundledNames: Set<String> = ["claude", "chatgpt", "gemini"]

    private static var iconsDir: URL {
        (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appendingPathComponent("icons")
    }

    static func readLogos() -> [String: Data] {
        let directory = iconsDir
        return Dictionary(
            uniqueKeysWithValues: bundledNames.compactMap { name in
                guard let data = try? Data(contentsOf: directory.appendingPathComponent(name + ".svg")) else {
                    return nil
                }
                return (name, data)
            })
    }

    var logos = [String: Data]()

    // Bounded by bundledNames x the handful of point sizes used (16/18).
    private var cache: [String: NSImage] = [:]

    /// Returns the named bundled logo at `pointSize` (square), or nil if
    /// `name` isn't one of the bundled logos.
    func image(named name: String, template: Bool, pointSize: CGFloat) -> NSImage? {
        guard IconStore.bundledNames.contains(name) else { return nil }
        let key = "\(name)|\(template)|\(pointSize)"
        if let cached = cache[key] { return cached }
        guard let data = logos[name], let image = NSImage(data: data) else { return nil }
        image.size = NSSize(width: pointSize, height: pointSize)
        image.isTemplate = template
        cache[key] = image
        return image
    }
}

/// Wraps a bundled logo as an inline attachment at the standard ~18pt
/// status-item icon size; the negative y origin centres it optically on the
/// text (tuned by eye).
func iconAttachmentString(image: NSImage) -> NSAttributedString {
    let attachment = NSTextAttachment()
    attachment.image = image
    let size = MenuBarIconMetrics.pointSize
    attachment.bounds = CGRect(x: 0, y: MenuBarIconMetrics.yOrigin, width: size, height: size)
    return NSAttributedString(attachment: attachment)
}

enum MenuBarIconMetrics {
    static let pointSize: CGFloat = 18
    static let yOrigin: CGFloat = -4.5
}

func logLine(_ message: String) {
    print("\(Timestamps.utcString()) aiusagebar: \(message)")
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    // New items grow leftwards from the native status area. Create AI last
    // so its default location is left of the utilities. Stable names let
    // macOS remember subsequent Command-drag arrangements.
    private static func makeStatusItem(_ name: String, length: CGFloat = NSStatusItem.variableLength) -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: length)
        item.autosaveName = name
        return item
    }
    let batteryItem = AppDelegate.makeStatusItem("AIUsageBarBattery")
    let healthItem = AppDelegate.makeStatusItem("AIUsageBarHealth")
    let statusItem = AppDelegate.makeStatusItem("AIUsageBarAI")
    private(set) var config = MenubarConfig()
    private var forcePending = false

    let hub = HubModel()
    let popover = NSPopover()
    private var panelController: PanelPopoverController<HubPanel>?
    private var panelClosing = false
    private var panelRequestID = 0
    private var pendingPanel: (button: NSStatusBarButton, tab: Int, requestID: Int)?
    private let batteryImages = StatusPresentationCache<BatteryStatusImageKey, NSImage>()
    private let systemImages = StatusPresentationCache<SystemStatusImageKey, NSImage>()
    private var systemLayoutKey: SystemStatusLayoutKey?
    // Retain the compact default while following larger native menu fonts
    // (computed, so a menu bar font change applies without a restart).
    private var systemStatusFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: max(11, NSFont.menuBarFont(ofSize: 0).pointSize - 2), weight: .medium)
    }
    let legacyMenu = NSMenu()
    var refreshTimer: Timer?
    /// One-shot timer for the next instant the provider title changes by itself.
    private var titleDeadline: Timer?
    private var appearanceObservations: [NSKeyValueObservation] = []

    var lastReport: Report?
    var lastSuccessAt: Date?
    /// Time of the last completed display update.
    var lastDataCycleAt: Date?
    var lastErrorReason: String?
    var isRefreshing = false
    // Consecutive failed refresh cycles, so the log gets one line
    // when a failure streak starts (or its category changes) and one when
    // it ends -- not one per minute while it lasts.
    var failureStreak = 0
    var lastLoggedFailure: String?

    func applicationWillTerminate(_ notification: Notification) {
        hub.clipboard.stop()
        MenubarConfig.io.sync {}
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button?.title = "AI …"
        Self.beginLaunch(clipboard: hub.clipboard) { [weak self] settings, logos in
            guard let self else { return }
            self.config = settings
            IconStore.shared.logos = logos
            self.start()
        }
    }

    static func beginLaunch(
        clipboard: ClipboardStore,
        load: @escaping () -> (MenubarConfig, [String: Data]) = {
            (
                MenubarConfig(MenubarConfig.loadOrCreate() ?? [:]),
                IconStore.readLogos()
            )
        },
        ready: @escaping (MenubarConfig, [String: Data]) -> Void
    ) {
        // The store buffers captures until history is merged. Start its timer
        // before any settings or logo I/O can delay the first observation.
        clipboard.start()
        MenubarConfig.io.async {
            let (settings, logos) = load()
            DispatchQueue.main.async { ready(settings, logos) }
        }
    }

    private func start() {
        // stdout is a file under launchd, which Swift's print() would
        // fully buffer -- line-buffer it so each log line lands at once.
        setvbuf(stdout, nil, _IOLBF, 0)
        statusItem.button?.title = "AI \u{2026}"  // "AI …" while the first read is in flight
        statusItem.button?.setAccessibilityLabel("AI usage")

        legacyMenu.delegate = self
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        batteryItem.button?.target = self
        batteryItem.button?.action = #selector(openBatteryPanel)
        batteryItem.button?.title = "Battery…"
        batteryItem.button?.setAccessibilityLabel("Battery")
        healthItem.button?.target = self
        healthItem.button?.action = #selector(openHealthPanel)
        healthItem.button?.title = "System…"
        healthItem.button?.setAccessibilityLabel("System")
        reserveSystemStatusWidth(font: systemStatusFont)
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        hub.items = config.items
        hub.refreshAction = { [weak self] in self?.refreshProviders() }
        hub.closeAction = { [weak self] in self?.closePanel() }
        hub.pinAction = { [weak self] pinned in self?.popover.behavior = pinned ? .applicationDefined : .transient }
        hub.battery.onChange = { [weak self] in self?.renderBatteryTitle() }
        hub.battery.start()
        hub.tailscale.start()
        hub.system.onChange = { [weak self] in self?.renderHealthTitle() }
        hub.health.onChange = { [weak self] in
            guard let self else { return }
            // Reuse the existing Health cadence for the inexpensive CPU read.
            // Detailed system polling belongs to the visible System panel.
            self.hub.system.refresh()
            self.renderHealthTitle()
        }
        hub.health.openHealth = { [weak self] in self?.openHealthPanel() }
        hub.health.openBattery = { [weak self] in self?.openBatteryPanel() }
        hub.health.start()
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(openHealthPanel), name: Notification.Name("com.aiusagebar.app.open-health"),
            object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(testHealthNotification),
            name: Notification.Name("com.aiusagebar.app.test-health-notification"), object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(openPanelRequest), name: Notification.Name("com.aiusagebar.app.open-panel"),
            object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(openBatteryPanel), name: Notification.Name("com.aiusagebar.app.open-battery"),
            object: nil)

        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(openSoundPanel), name: Notification.Name("com.aiusagebar.app.open-sound"),
            object: nil)

        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(openTailscalePanel), name: Notification.Name("com.aiusagebar.app.open-tailscale"),
            object: nil)

        refresh()
        refreshTimer = Timer.scheduledTimer(
            withTimeInterval: TimeInterval(config.refreshSeconds), repeats: true
        ) { [weak self] _ in self?.refresh() }
        // Up to a tenth of a cycle late is invisible, and lets macOS fire this
        // timer together with the system's other wakeups.
        refreshTimer?.tolerance = TimeInterval(config.refreshSeconds) / 10

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        // The battery and system images are drawn for one menu bar
        // appearance; redraw them the moment it or the contrast setting
        // changes rather than polling for it.
        appearanceObservations = [batteryItem, healthItem].compactMap { $0.button }.map {
            $0.observe(\.effectiveAppearance) { [weak self] _, _ in
                DispatchQueue.main.async { self?.renderTitle() }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsDidChange),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    @objc func displayOptionsDidChange() {
        renderTitle()
    }

    @objc func openPanelRequest() {
        guard let button = statusItem.button else { return }
        hub.selectedTab = 0
        showPanel(at: button)
    }

    @objc func togglePanel() {
        if NSApp.currentEvent?.type == .rightMouseUp, let button = statusItem.button {
            legacyMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: 0), in: button); return
        }
        guard let button = statusItem.button else { return }
        if popover.isShown && hub.selectedTab == 0 {
            closePanel()
            return
        }
        hub.selectedTab = 0
        showPanel(at: button)
    }

    @objc func openBatteryPanel() {
        guard let button = batteryItem.button else { return }
        if popover.isShown && hub.selectedTab == 3 { closePanel(); return }
        hub.selectedTab = 3
        showPanel(at: button)
    }

    @objc func openSoundPanel() {
        guard let button = healthItem.button else { return }
        hub.selectedTab = 5
        showPanel(at: button)
    }

    @objc func openTailscalePanel() {
        guard let button = healthItem.button else { return }
        hub.selectedTab = 6
        showPanel(at: button)
    }

    @objc func openHealthPanel() {
        guard let button = healthItem.button else { return }
        hub.selectedTab = 7
        showPanel(at: button)
    }

    @objc func testHealthNotification() { hub.health.testNotification() }

    private func closePanel() {
        panelRequestID += 1
        pendingPanel = nil
        popover.performClose(nil)
    }

    private func showPanel(at button: NSStatusBarButton) {
        panelRequestID += 1
        if panelClosing {
            pendingPanel = (button, hub.selectedTab, panelRequestID)
            return
        }
        pendingPanel = nil
        if !hub.panelVisible { hub.panelVisible = true }
        let visible =
            button.window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1200, height: 800)
        let batteryLaunch = button === batteryItem.button
        let width = min(batteryLaunch ? 580 : 780, max(480, visible.width - 40))
        let height = min(batteryLaunch ? 760 : 650, max(380, visible.height - 70))
        let size = NSSize(width: width, height: height)
        let content = HubPanel(hub: hub, width: width, height: height)
        if panelController == nil { panelController = PanelPopoverController(rootView: content, size: size) }
        panelController?.present(in: popover, rootView: content, size: size, relativeTo: button.bounds, of: button)
        NSApp.activate(ignoringOtherApps: true)
        if hub.panelVisible != popover.isShown { hub.panelVisible = popover.isShown }
        hub.updateVisibleControllers()
    }

    @objc func systemDidWake() {
        hub.battery.refresh()
        hub.tailscale.refresh()
        refreshProviders()
    }

    func refresh(force: Bool = false) {
        if isRefreshing { forcePending = forcePending || force; return }
        if config.invalid || config.items.isEmpty {
            lastErrorReason = config.invalid ? "Check config.json and reopen the app." : nil
            lastReport = Report(accounts: [])
            finishRefreshCycle()
            return
        }
        isRefreshing = true
        hub.refreshing = true
        CLIRunner.run(python: config.python, force: force) { [weak self] result in
            let report: Report?
            if case .success(let data) = result { report = Report.parse(data) } else { report = nil }
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshing = false
                self.lastReport = report
                if report != nil {
                    self.lastErrorReason = nil
                    self.lastSuccessAt = Date()
                    self.noteRefreshSucceeded()
                } else {
                    if case .failure(let reason, _) = result {
                        self.lastErrorReason = reason
                    } else {
                        self.lastErrorReason = "Invalid usage report"
                    }
                    self.noteRefreshFailed("Check settings and Python installation")
                }
                self.finishRefreshCycle()
                if self.forcePending {
                    self.forcePending = false
                    self.refresh(force: true)
                }
            }
        }
    }

    private func finishRefreshCycle() {
        lastDataCycleAt = Date()
        hub.update(report: lastReport, error: lastErrorReason, refreshing: false)
        renderTitle()
    }

    func noteRefreshFailed(_ summary: String) {
        failureStreak += 1
        if failureStreak == 1 || summary != lastLoggedFailure {
            logLine("refresh failed: \(summary)")
            lastLoggedFailure = summary
        }
    }

    func noteRefreshSucceeded() {
        if failureStreak > 0 {
            logLine("refresh recovered after \(failureStreak) failed cycle(s)")
        }
        failureStreak = 0
        lastLoggedFailure = nil
    }

    // MARK: Title rendering

    func renderTitle() {
        renderBatteryTitle()
        renderHealthTitle()
        renderProviderTitle()
    }

    private func renderProviderTitle() {
        guard let button = statusItem.button else { return }

        let unavailable = NSAttributedString(
            string: "AI \u{2014}",  // "AI -"
            attributes: [.foregroundColor: NSColor.secondaryLabelColor])
        let unavailableTooltip =
            "AI usage unavailable. Open for connection details. Command-drag to move this AI group."
        guard let report = lastReport, lastErrorReason == nil else {
            if button.attributedTitle.string != unavailable.string { button.attributedTitle = unavailable }
            if button.toolTip != unavailableTooltip { button.toolTip = unavailableTooltip }
            titleDeadline?.invalidate()
            return
        }

        let shownItems = config.items.filter { $0.visible }
        let result = NSMutableAttributedString()
        let byId = Dictionary(report.accounts.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })

        let now = Date()
        // The status item's own font, so the icon's cap-height sizing
        // (IconStore/iconAttachmentString) and every text run in this
        // title line up on one baseline.
        let font = button.font ?? NSFont.menuBarFont(ofSize: 0)
        let baseAttrs: [NSAttributedString.Key: Any] = [.font: font]
        let numberFont = NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .medium)
        let ownDataStale = lastDataCycleAt.map { now.timeIntervalSince($0) > ownDataStaleAfter } ?? true

        let groups = UsagePresentation.providerGroups(shownItems.map { $0.icon })
        var tooltip = [
            "Weekly allowance remaining. * = last verified reading, not live. Accounts appear in the order listed below."
        ]
        for (groupIndex, group) in groups.enumerated() {
            let first = shownItems[group[0]]
            if let image = IconStore.shared.image(
                named: first.icon, template: config.template,
                pointSize: MenuBarIconMetrics.pointSize)
            {
                result.append(iconAttachmentString(image: image))
            } else {
                result.append(NSAttributedString(string: first.icon, attributes: baseAttrs))
            }
            result.append(NSAttributedString(string: " ", attributes: baseAttrs))
            for (accountIndex, itemIndex) in group.enumerated() {
                let item = shownItems[itemIndex]
                let account = byId[item.accountId]
                let window = account?.window("weekly")
                let value = UsagePresentation.menuText(
                    window: window, reportFresh: !ownDataStale, accountError: account?.quotaError)
                let available = value != "--"
                let lastKnown = value.hasSuffix("*")
                var attrs = baseAttrs
                attrs[.font] = numberFont
                if available, let window {
                    if lastKnown {
                        attrs[.foregroundColor] = NSColor.secondaryLabelColor
                    } else if config.colour {
                        attrs[.foregroundColor] =
                            UsagePresentation.pace(
                                window: window, now: now, reportFresh: !ownDataStale,
                                accountError: account?.quotaError
                            ).color
                    }
                } else {
                    attrs[.foregroundColor] = NSColor.secondaryLabelColor
                }
                result.append(NSAttributedString(string: value, attributes: attrs))
                let observed = window?.lastReadingAt.map { Timestamps.display($0) } ?? "unknown time"
                tooltip.append(
                    "\(first.icon.capitalized) / \(item.label): \(available ? value + " remaining" + (lastKnown ? "; last verified " + observed : "; read " + observed) : "unavailable; open for connection details")"
                )
                if available && !lastKnown {
                    tooltip.append(
                        UsagePresentation.paceSummary(
                            window: window, now: now, reportFresh: !ownDataStale,
                            accountError: account?.quotaError))
                }
                if accountIndex < group.count - 1 {
                    result.append(
                        NSAttributedString(
                            string: "/",
                            attributes: baseAttrs.merging([.foregroundColor: NSColor.tertiaryLabelColor]) { _, new in
                                new
                            }))
                }
            }
            if groupIndex < groups.count - 1 {
                result.append(
                    NSAttributedString(
                        string: " | ",
                        attributes: baseAttrs.merging([.foregroundColor: NSColor.tertiaryLabelColor]) { _, new in new })
                )
            }
        }

        if shownItems.isEmpty {
            result.append(
                NSAttributedString(
                    string: "AI Setup",
                    attributes: [.foregroundColor: NSColor.secondaryLabelColor]))
        }

        if ownDataStale {
            result.append(
                NSAttributedString(
                    string: " \u{26A0}",  // " ⚠"
                    attributes: [.foregroundColor: NSColor.tertiaryLabelColor]))
        }

        tooltip.append("Command-drag to move this AI group independently of the system controls.")
        let joinedTooltip = tooltip.joined(separator: "\n")
        // Reassigning either one makes AppKit lay the status item out again.
        if button.toolTip != joinedTooltip { button.toolTip = joinedTooltip }
        if !button.attributedTitle.isEqual(to: result) { button.attributedTitle = result }
        scheduleTitleDeadline()
    }

    /// After this long without a completed cycle the numbers are hidden: a
    /// stalled UI must not keep showing them as current.
    private var ownDataStaleAfter: TimeInterval { Double(config.refreshSeconds) * 3 }

    /// The provider title changes by itself at only a few instants: a reading
    /// leaving its forecast age, a weekly window resetting, the staleness
    /// threshold above, or a row reaching its hide date. One one-shot timer for the
    /// nearest of them replaces re-rendering on a periodic tick.
    private func scheduleTitleDeadline() {
        titleDeadline?.invalidate()
        let now = Date()
        var earliest: Date?
        func consider(_ candidate: Date?) {
            guard let candidate, candidate > now, candidate < (earliest ?? .distantFuture) else { return }
            earliest = candidate
        }
        if lastErrorReason == nil {
            consider(lastDataCycleAt?.addingTimeInterval(ownDataStaleAfter))
            let byId = Dictionary(
                (lastReport?.accounts ?? []).map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            for item in config.items where item.visible {
                for window in byId[item.accountId]?.windows ?? [] {
                    if let observed = Timestamps.parse(window.lastReadingAt) {
                        consider(observed.addingTimeInterval(window.currentFor))
                    }
                    consider(Timestamps.parse(window.resetsAt))
                }
                consider(item.hideAfter)
            }
        }
        guard let earliest else { return }
        // Re-evaluate the report at reset and expiry boundaries.
        // +1 s: the backend compares with a strict ">".
        let timer = Timer(timeInterval: earliest.timeIntervalSince(now) + 1, repeats: false) { [weak self] _ in
            self?.renderProviderTitle()
            self?.refresh()
        }
        titleDeadline = timer
        RunLoop.main.add(timer, forMode: .default)
    }

    private func statusAppearance(_ button: NSStatusBarButton) -> String {
        button.effectiveAppearance.name.rawValue + "|contrast:"
            + String(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }

    @discardableResult private func reserveSystemStatusWidth(font: NSFont) -> Bool {
        let memory = ProcessInfo.processInfo.physicalMemory
        let key = SystemStatusLayoutKey(memoryBytes: memory, fontName: font.fontName, pointSize: font.pointSize)
        guard systemLayoutKey != key else { return false }
        healthItem.length = SystemStatusLayout.reservedWidth(totalMemoryBytes: memory, font: font)
        systemLayoutKey = key
        return true
    }

    private func renderHealthTitle() {
        guard let button = healthItem.button else { return }
        let severity = hub.health.severity
        let color: NSColor =
            severity == .critical
            ? .systemRed
            : severity == .warning ? .systemOrange : severity == .unknown ? .secondaryLabelColor : .labelColor
        let key = SystemStatusImageKey(severity: severity.rawValue, appearance: statusAppearance(button))
        let image = systemImages.value(for: key) {
            var result = NSImage()
            button.effectiveAppearance.performAsCurrentDrawingAppearance {
                result = NSImage(size: NSSize(width: 20, height: 18), flipped: false) { bounds in
                    let symbol = NSImage(
                        systemSymbolName: severity > .normal
                            ? "exclamationmark.triangle.fill" : "gauge.with.dots.needle.67percent",
                        accessibilityDescription: "System status")?
                        .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))?
                        .withSymbolConfiguration(.init(paletteColors: [color]))
                    symbol?.draw(in: bounds.insetBy(dx: 1, dy: 1)); return true
                }
            }
            result.isTemplate = false
            return result
        }
        if button.image !== image { button.image = image }
        let system = hub.system.snapshot
        let health = hub.health.snapshot
        let text = SystemStatusPresentation.text(
            cpuPercent: system?.cpuPercent, cpuFresh: system?.fresh == true,
            usedMemoryBytes: health?.usedMemory, totalMemoryBytes: health?.totalMemory,
            memoryFresh: health?.fresh == true)
        let font = systemStatusFont
        let layoutChanged = reserveSystemStatusWidth(font: font)
        if button.title != text.compactTitle || layoutChanged {
            button.attributedTitle = NSAttributedString(
                string: text.compactTitle,
                attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        }
        if button.imagePosition != .imageLeading { button.imagePosition = .imageLeading }
        let tooltip = [
            text.cpuDescription, text.memoryDescription, hub.health.statusSummary,
            "Click for System: CPU, memory, disk, network, heat and suggested fixes.",
        ].joined(separator: "\n")
        if button.toolTip != tooltip {
            button.toolTip = tooltip
            button.setAccessibilityLabel("System status. " + tooltip)
        }
    }

    private func renderBatteryTitle() {
        guard let button = batteryItem.button else { return }
        let battery = hub.battery.snapshot
        let fresh = battery?.fresh == true
        let percent = fresh ? battery?.percent : nil
        let text = fresh && battery?.present == false ? "AC" : percent.map(String.init) ?? "--"
        let charging = fresh && battery?.charging == true && battery?.charged != true
        let key = BatteryStatusImageKey(
            text: text, percent: percent, charging: charging,
            charged: fresh && battery?.charged == true, appearance: statusAppearance(button))
        let image = batteryImages.value(for: key) {
            var result = NSImage()
            button.effectiveAppearance.performAsCurrentDrawingAppearance {
                result = BatteryBadge.image(text: text, percent: percent, charging: charging)
            }
            return result
        }
        if button.image !== image { button.image = image }
        if button.imagePosition != .imageOnly { button.imagePosition = .imageOnly }
        if !button.title.isEmpty { button.attributedTitle = NSAttributedString(string: "") }
        let tooltip =
            "AIUsageBar Battery · \(percent.map { "\($0)% charge" } ?? text) · \(fresh ? battery?.status ?? "Reading unavailable" : "Reading unavailable or out of date"). Click for health, energy use and Low Power Mode."
        if button.toolTip != tooltip {
            button.toolTip = tooltip
            button.setAccessibilityLabel(tooltip)
        }
    }
}

// MARK: - Dropdown menu

extension AppDelegate: NSMenuDelegate, NSPopoverDelegate {
    func popoverWillClose(_ notification: Notification) {
        panelClosing = true
        if hub.panelVisible { hub.panelVisible = false }
        hub.updateVisibleControllers()
    }
    func popoverDidClose(_ notification: Notification) {
        panelClosing = false
        if hub.panelVisible { hub.panelVisible = false }
        hub.updateVisibleControllers()
        guard let pending = pendingPanel else { return }
        pendingPanel = nil
        // Let AppKit finish removing the old window before a queued reopen.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panelRequestID == pending.requestID else { return }
            self.hub.selectedTab = pending.tab
            self.showPanel(at: pending.button)
        }
    }
    /// Right-click menu: the actions with no panel equivalent (settings,
    /// colour toggle, Quit) plus a plain-text fallback readout of the
    /// configured accounts, useful when the SwiftUI panel itself misbehaves.
    func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()
        func info(_ title: String, image: NSImage? = nil) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.image = image
            menu.addItem(item)
        }

        if let reason = lastErrorReason {
            info("Error: \(reason)")
            menu.addItem(NSMenuItem.separator())
        }
        info(
            lastSuccessAt.map {
                "Display read: " + DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .medium)
            }
                ?? "No successful read yet")
        menu.addItem(NSMenuItem.separator())

        // Only the configured accounts, in configured order -- never every
        // account the report happens to contain.
        if let report = lastReport, lastErrorReason == nil {
            let byId = Dictionary(report.accounts.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            for item in config.items where item.visible {
                let account = byId[item.accountId]
                let image = IconStore.shared.image(named: item.icon, template: config.template, pointSize: 16)
                info((image == nil ? item.icon + " " : "") + (account?.label ?? item.label), image: image)
                guard let account else { info("    No reading in the report"); continue }
                if let error = account.quotaError { info("    Unavailable: " + error) }
                for window in account.windows {
                    let pctText =
                        window.measurable
                        ? UsagePresentation.text(
                            fraction: window.usedFraction, mode: config.displayMode, estimated: window.estimated)
                            + " (\(Int((window.usedFraction * 100).rounded()))% used)"
                        : "\u{2014}"  // no reading yet
                    let resetText = window.resetsAt.map { Timestamps.display($0) } ?? "no reset known"
                    let staleTag: String
                    if window.stale, window.staleReason == "reading_age", let readAt = window.lastReadingAt {
                        staleTag = "  (not live, as of \(Timestamps.display(readAt)))"
                    } else {
                        staleTag = window.stale ? "  (data stale)" : ""
                    }
                    info("    \(window.displayName): \(pctText), resets \(resetText)\(staleTag)")
                }
            }
        } else {
            info("No data yet")
        }
        menu.addItem(NSMenuItem.separator())

        let openSettingsFolder = NSMenuItem(
            title: "Open settings folder", action: #selector(openSettingsFolder), keyEquivalent: "")
        openSettingsFolder.target = self
        menu.addItem(openSettingsFolder)

        let refreshNow = NSMenuItem(
            title: isRefreshing ? "Updating providers..." : "Refresh provider usage now",
            action: #selector(refreshNow), keyEquivalent: "r")
        refreshNow.isEnabled = !isRefreshing
        refreshNow.target = self
        menu.addItem(refreshNow)

        let toggleColour = NSMenuItem(title: "Colour", action: #selector(toggleColourAction), keyEquivalent: "")
        toggleColour.target = self
        toggleColour.state = config.colour ? .on : .off
        menu.addItem(toggleColour)

        menu.addItem(NSMenuItem.separator())

        let quit = NSMenuItem(title: "Quit", action: #selector(quitAction), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    @objc func openSettingsFolder() {
        NSWorkspace.shared.open(MenubarConfig.path.deletingLastPathComponent())
    }

    func refreshProviders() { refresh(force: true) }

    @objc func refreshNow() {
        refreshProviders()
    }

    @objc func toggleColourAction() {
        config.toggleColour()
        renderTitle()
    }

    @objc func quitAction() {
        NSApplication.shared.terminate(nil)
    }
}

// MARK: - main

#if !PANEL_PREVIEW
    @main
    struct AIUsageBarMain {
        static func main() {
            umask(0o077)
            if CommandLine.arguments.contains("--open-panel") || CommandLine.arguments.contains("--open-battery")
                || CommandLine.arguments.contains("--open-sound") || CommandLine.arguments.contains("--open-tailscale")
                || CommandLine.arguments.contains("--open-health")
                || CommandLine.arguments.contains("--test-health-notification")
            {
                let name =
                    CommandLine.arguments.contains("--test-health-notification")
                    ? "com.aiusagebar.app.test-health-notification"
                    : CommandLine.arguments.contains("--open-health")
                        ? "com.aiusagebar.app.open-health"
                        : CommandLine.arguments.contains("--open-tailscale")
                            ? "com.aiusagebar.app.open-tailscale"
                            : CommandLine.arguments.contains("--open-sound")
                                ? "com.aiusagebar.app.open-sound"
                                : CommandLine.arguments.contains("--open-battery")
                                    ? "com.aiusagebar.app.open-battery" : "com.aiusagebar.app.open-panel"
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name(name), object: nil, userInfo: nil, deliverImmediately: true)
                return
            }
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            app.run()
        }
    }

#endif
