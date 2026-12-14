import AppKit
import Combine
import IOKit
import IOKit.ps

struct BatterySnapshot {
    let percent: Int?
    let present: Bool
    let onAC: Bool
    let sourceKnown: Bool
    let charging: Bool
    let charged: Bool
    let minutes: Int?
    let readAt: Date
    static func parse(_ sources: [[String: Any]], at date: Date = Date()) -> BatterySnapshot {
        guard
            let d = sources.first(where: {
                ($0[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType && ($0[kIOPSIsPresentKey] as? Bool) != false
            })
        else {
            return BatterySnapshot(
                percent: nil, present: false, onAC: true, sourceKnown: true, charging: false, charged: false,
                minutes: nil, readAt: date)
        }
        let current = (d[kIOPSCurrentCapacityKey] as? NSNumber)?.doubleValue
        let maximum = (d[kIOPSMaxCapacityKey] as? NSNumber)?.doubleValue
        var percent: Int?
        if let current, let maximum, current.isFinite, maximum.isFinite, maximum > 0, current >= 0, current <= maximum {
            percent = Int((current / maximum * 100).rounded())
        }
        let state = d[kIOPSPowerSourceStateKey] as? String
        let ac = state == kIOPSACPowerValue
        let known = ac || state == kIOPSBatteryPowerValue
        let charging = ac && (d[kIOPSIsChargingKey] as? Bool) == true
        let charged =
            ac && ((d[kIOPSIsChargedKey] as? Bool) == true || (!charging && current != nil && current == maximum))
        let raw = (d[charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey] as? NSNumber)?.doubleValue
        let validTime = raw.flatMap { $0.isFinite && $0 > 0 && $0 < 65535 ? Int($0) : nil }
        return BatterySnapshot(
            percent: percent, present: true, onAC: ac, sourceKnown: known, charging: charging, charged: charged,
            minutes: !known || charged || (ac && !charging) ? nil : validTime, readAt: date)
    }
    var status: String {
        !present
            ? "No internal battery"
            : !sourceKnown
                ? "Power source unavailable"
                : charged
                    ? "Fully charged" : charging ? "Charging" : onAC ? "Plugged in · not charging" : "On battery power"
    }
    var timeLabel: String { charging && !charged ? "UNTIL FULL" : onAC ? "POWER SOURCE" : "TIME REMAINING" }
    var timeText: String {
        if !sourceKnown { return "Unavailable" }
        if charged { return "Fully charged" }
        if !present || onAC && !charging { return "Power adapter" }
        guard let minutes else { return "Calculating…" }
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }
    var symbol: String {
        !present
            ? "powerplug"
            : charging
                ? "battery.100percent.bolt"
                : (percent ?? 100) <= 10
                    ? "battery.0percent"
                    : (percent ?? 100) <= 35
                        ? "battery.25percent"
                        : (percent ?? 100) <= 65
                            ? "battery.50percent" : (percent ?? 100) <= 85 ? "battery.75percent" : "battery.100percent"
    }
    var fresh: Bool { let age = Date().timeIntervalSince(readAt); return age >= 0 && age < 90 }
}

struct BatteryHealth {
    var condition: String?
    var capacity: Int?
    var cycles: Int?
    static func parse(_ data: Data) -> BatteryHealth? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let items = root["SPPowerDataType"] as? [[String: Any]],
            let info = items.compactMap({ $0["sppower_battery_health_info"] as? [String: Any] }).first
        else { return nil }
        let text = info["sppower_battery_health_maximum_capacity"] as? String
        let capacity = text.flatMap {
            Int($0.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces))
        }.flatMap { (0...100).contains($0) ? $0 : nil }
        let cycles = (info["sppower_battery_cycle_count"] as? NSNumber)?.intValue
        return BatteryHealth(
            condition: info["sppower_battery_health"] as? String, capacity: capacity,
            cycles: cycles.flatMap { $0 >= 0 ? $0 : nil })
    }
}
struct BatteryElectrical: Equatable {
    let watts: Double
    let volts: Double
    let charging: Bool
    static func parse(_ d: [String: Any]) -> BatteryElectrical? {
        guard let voltage = (d["Voltage"] as? NSNumber)?.doubleValue,
            let current = (d["Amperage"] as? NSNumber)?.doubleValue,
            voltage.isFinite, current.isFinite, (5000...20000).contains(voltage), abs(current) <= 30_000
        else { return nil }
        return BatteryElectrical(
            watts: abs(voltage * current) / 1_000_000, volts: voltage / 1000, charging: current > 0)
    }
}

/// Local power data. The menu bar charge comes from IOKit power-source
/// notifications plus a slow fallback timer; panel-only readings (electrical,
/// pmset profiles, health, process energy) are read only while the Battery tab
/// is visible. No device identifiers or app activity are persisted or sent to
/// the usage collectors. Only the explicit mode switch can request
/// authorization to change a power setting.
final class BatteryController: ObservableObject {
    @Published var snapshot: BatterySnapshot?
    @Published var health: BatteryHealth?
    let accessories: ConnectedDevicesController
    @Published var energy: [ProcessEnergy] = []
    @Published var energyReadable = 0
    @Published var electrical: BatteryElectrical?
    @Published var preferences: [PowerProfile: PowerPreference] = [:]
    @Published var changingMode = false
    @Published var modeMessage: String?
    @Published var modeFailed = false
    @Published var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published var thermal = "Normal"
    @Published var detailsAt: Date?
    @Published var healthAt: Date?
    @Published var detailsError: String?
    @Published var powerError: String?
    @Published var refreshingDetails = false
    var onChange: () -> Void = {}
    private var started = false
    private var visible = false
    private var panelSession: Progress?
    private var modeGeneration = 0
    private var timer: Timer?
    private var source: CFRunLoopSource?
    private var observer: NSObjectProtocol?
    private var reading = false
    private var rereadForPanel = false
    private let queue = DispatchQueue(label: "com.aiusagebar.app.battery", qos: .utility)
    private let detailsQueue = DispatchQueue(label: "com.aiusagebar.app.battery-details", qos: .utility)
    private let modeQueue = DispatchQueue(label: "com.aiusagebar.app.power-mode", qos: .userInitiated)
    var activeProfile: PowerProfile { snapshot?.onAC == true ? .adapter : .battery }

    init(accessories: ConnectedDevicesController = ConnectedDevicesController()) { self.accessories = accessories }

    func start() {
        guard !started else { return }; started = true
        refresh()
        schedule()
        source = IOPSNotificationCreateRunLoopSource(
            { context in
                guard let context else { return }
                Unmanaged<BatteryController>.fromOpaque(context).takeUnretainedValue().refresh()
            }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
        observer = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in self?.refresh() }
    }
    deinit {
        timer?.invalidate(); if let source { CFRunLoopSourceInvalidate(source) };
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
    /// Power-source notifications keep the charge current. The timer only keeps
    /// a quiet source (for example, charged on AC) inside the 90 s freshness
    /// window, and paces the 30 s panel details while the tab is open.
    private func schedule() {
        timer?.invalidate()
        let interval: TimeInterval = visible ? 30 : 60
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = interval / 6
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }
    func setVisible(_ value: Bool) {
        guard visible != value else { return }
        visible = value
        panelSession?.cancel()
        panelSession = value ? Progress(totalUnitCount: 1) : nil
        if !value && refreshingDetails { refreshingDetails = false }
        if started { schedule() }
        if value { refresh(); refreshDetails() }
    }
    func refresh() {
        guard !reading else { rereadForPanel = rereadForPanel || visible; return }
        reading = true
        let panel = panelSession, mode = modeGeneration
        queue.async { [weak self] in
            let snapshot: BatterySnapshot?
            if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
            {
                let sources = list.compactMap {
                    IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any]
                }
                snapshot = BatterySnapshot.parse(sources)
            } else {
                snapshot = nil
            }
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            let thermal: String
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: thermal = "Normal";
            case .fair: thermal = "Elevated";
            case .serious: thermal = "High";
            case .critical: thermal = "Critical";
            @unknown default: thermal = "Unknown"
            }
            // Panel-only readings. pmset is a process spawn, so it never runs
            // while the Battery tab is hidden.
            let electrical = panel?.isCancelled == false ? Self.readElectrical() : nil
            let preferences = panel?.isCancelled == false ? Self.readPreferences() ?? [:] : nil
            DispatchQueue.main.async {
                guard let self else { return }; self.reading = false
                self.snapshot = snapshot
                let powerError = snapshot == nil ? "macOS power reading unavailable" : nil
                if self.powerError != powerError { self.powerError = powerError }
                if self.lowPower != lowPower { self.lowPower = lowPower }
                if self.thermal != thermal { self.thermal = thermal }
                if panel?.isCancelled == false {
                    if mode == self.modeGeneration, let preferences, self.preferences != preferences {
                        self.preferences = preferences
                    }
                    if self.electrical != electrical { self.electrical = electrical }
                }
                self.onChange()
                if self.rereadForPanel { self.rereadForPanel = false; if self.visible { self.refresh() } }
                if self.visible { self.refreshDetails() }
            }
        }
    }
    private static func readElectrical() -> BatteryElectrical? {
        let battery = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard battery != 0 else { return nil }
        defer { IOObjectRelease(battery) }
        // Two properties instead of the whole AppleSmartBattery dictionary.
        func value(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(battery, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        var d: [String: Any] = [:]
        d["Voltage"] = value("Voltage"); d["Amperage"] = value("Amperage")
        return BatteryElectrical.parse(d)
    }
    private static func readPreferences() -> [PowerProfile: PowerPreference]? {
        run("/usr/bin/pmset", ["-g", "custom"], timeout: 3).flatMap { String(data: $0, encoding: .utf8) }.map(
            PowerPreference.parse)
    }
    func refreshDetails(force: Bool = false) {
        guard let session = panelSession, snapshot != nil else { return }  // Wait for the first fast read so health is included.
        guard !refreshingDetails, force || detailsAt == nil || Date().timeIntervalSince(detailsAt!) >= 30 else {
            return
        }
        refreshingDetails = true
        let needHealth =
            snapshot?.present == true && (force || healthAt == nil || Date().timeIntervalSince(healthAt!) >= 300)
        detailsQueue.async { [weak self] in
            guard !session.isCancelled else { return }
            let health =
                needHealth
                ? Self.run("/usr/sbin/system_profiler", ["SPPowerDataType", "-json", "-timeout", "6"], timeout: 8)
                    .flatMap(BatteryHealth.parse) : nil
            guard !session.isCancelled else { return }
            let before = ProcessEnergy.sample()
            // Finish the 1 s energy window without parking a thread.
            self?.detailsQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard !session.isCancelled else { return }
                let after = ProcessEnergy.sample()
                let energy = ProcessEnergy.rank(before: before, after: after)
                DispatchQueue.main.async {
                    guard let self, !session.isCancelled else { return }
                    if needHealth { self.health = health; self.healthAt = health == nil ? nil : Date() }
                    self.energy = energy; self.energyReadable = after.count
                    self.detailsError = after.isEmpty ? "macOS process energy readings are unavailable." : nil
                    if needHealth && health == nil { self.detailsError = "Battery health is unavailable from macOS." }
                    self.detailsAt = Date(); self.refreshingDetails = false
                }
            }
        }
    }
    func setLowPower(_ enabled: Bool) {
        let profile = activeProfile
        guard !changingMode, snapshot?.fresh == true, snapshot?.sourceKnown == true,
            let preference = preferences[profile], let command = preference.command(profile: profile, enabled: enabled)
        else { return }
        changingMode = true; modeFailed = false; modeMessage = "Waiting for macOS authorization…"
        // Only a deliberate switch can request administrator authorization.
        // The command is generated from fixed profiles, keys and 0/1 values.
        modeQueue.async { [weak self] in
            let script = NSAppleScript(source: "do shell script \"\(command)\" with administrator privileges")
            var error: NSDictionary?
            _ = script?.executeAndReturnError(&error)
            let output = Self.readPreferences()
            let cancelled = (error?[NSAppleScript.errorNumber] as? NSNumber)?.intValue == -128
            let success = error == nil && output?[profile]?.mode == (enabled ? 1 : 0)
            DispatchQueue.main.async {
                guard let self else { return }
                self.modeGeneration += 1
                self.changingMode = false; self.modeFailed = !success && !cancelled
                self.modeMessage =
                    success
                    ? "\(profile.label): \(enabled ? "Low Power Mode" : "Automatic") applied."
                    : cancelled
                        ? "Change cancelled. Power settings were not changed."
                        : "macOS could not apply this change. Use Battery settings to select your energy mode."
                if let output { self.preferences = output }
                self.refresh()
            }
        }
    }
    static func run(
        _ executable: String, _ arguments: [String], timeout: TimeInterval, environment: [String: String]? = nil
    ) -> Data? {
        // A temporary, unlinked file prevents pipe saturation on large outputs
        // while leaving no persistent activity/device records.
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("aiusage-power-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600]),
            let output = try? FileHandle(forUpdating: path)
        else { return nil }
        try? FileManager.default.removeItem(at: path); defer { try? output.close() }
        let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardOutput = output; process.standardError = FileHandle.nullDevice;
        process.standardInput = FileHandle.nullDevice
        // Block on exit instead of polling the child's state.
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return nil }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 0.3) == .timedOut {
                kill(process.processIdentifier, SIGKILL); _ = exited.wait(timeout: .now() + 1)
            }
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        try? output.seek(toOffset: 0)
        return try? output.read(upToCount: 2_000_000)
    }
}
