import AppKit
import Combine
import Foundation

protocol SystemTimerCancelling: AnyObject { func cancel() }

private final class SystemTimerToken: SystemTimerCancelling {
    let timer: Timer
    init(_ timer: Timer) { self.timer = timer }
    func cancel() { timer.invalidate() }
    deinit { timer.invalidate() }
}

private final class SystemDetailGate {
    private let lock = NSLock()
    private var allowed = false
    private var generation = 0
    func set(_ value: Bool, generation: Int) {
        lock.lock(); allowed = value; self.generation = generation; lock.unlock()
    }
    func get(for generation: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return allowed && self.generation == generation
    }
}

// No hidden timer or subprocesses. The owning app calls refresh() from its
// existing health cadence; only the visible System panel requests fast detail.
final class SystemStatusController: ObservableObject {
    @Published private(set) var snapshot: SystemStatusSnapshot?
    @Published private(set) var history: [SystemCPUHistoryPoint] = []
    @Published private(set) var networkHistory: [SystemNetworkHistoryPoint] = []
    @Published private(set) var memoryHistory: [SystemMemoryHistoryPoint] = []
    /// Status item hook: fires only when the CPU figure it shows changes.
    var onChange: () -> Void = {}
    /// The CPU figure last handed to that hook; nil is the "--" placeholder.
    private var statusCPU: Int?
    private(set) var isVisible = false
    private(set) var isReading = false

    private let sampler: SystemMetricsSampling
    private let clock: () -> TimeInterval
    private let timerFactory: (TimeInterval, @escaping () -> Void) -> SystemTimerCancelling
    private let queue: DispatchQueue
    private let detailGate = SystemDetailGate()
    private var timer: SystemTimerCancelling?
    private var observers: [NSObjectProtocol] = []
    private var sleeping = false
    private var generation = 0
    private var pendingCPU = false
    private var pendingDetails = false
    private var pendingForceDisk = false
    private var previousCPU: SystemMetricSample?
    private var previousNetwork: SystemMetricSample?
    private var cachedDisk: SystemDiskSnapshot?
    private var lastDiskAttempt: TimeInterval?
    static let historyLimit = 60

    init(
        sampler: SystemMetricsSampling = NativeSystemMetricsSampler(),
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        timerFactory: @escaping (TimeInterval, @escaping () -> Void) -> SystemTimerCancelling = SystemStatusController
            .schedule,
        queue: DispatchQueue = DispatchQueue(label: "com.aiusagebar.app.system", qos: .utility),
        observeSystemEvents: Bool = true, initialSnapshot: SystemStatusSnapshot? = nil
    ) {
        self.sampler = sampler; self.clock = clock; self.timerFactory = timerFactory
        self.queue = queue; self.snapshot = initialSnapshot; self.cachedDisk = initialSnapshot?.disk
        if observeSystemEvents {
            observers.append(
                NSWorkspace.shared.notificationCenter.addObserver(
                    forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
                ) { [weak self] _ in self?.systemWillSleep() })
            observers.append(
                NSWorkspace.shared.notificationCenter.addObserver(
                    forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
                ) { [weak self] _ in self?.systemDidWake() })
        }
    }
    convenience init(
        snapshot: SystemStatusSnapshot, history: [SystemCPUHistoryPoint] = [],
        networkHistory: [SystemNetworkHistoryPoint] = [], memoryHistory: [SystemMemoryHistoryPoint] = []
    ) {
        self.init(observeSystemEvents: false, initialSnapshot: snapshot)
        self.history = Array(history.suffix(Self.historyLimit))
        self.networkHistory = Array(networkHistory.suffix(Self.historyLimit))
        self.memoryHistory = Array(memoryHistory.suffix(Self.historyLimit))
    }
    deinit {
        timer?.cancel()
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    static func schedule(_ interval: TimeInterval, action: @escaping () -> Void) -> SystemTimerCancelling {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in action() }
        timer.tolerance = interval / 10
        RunLoop.main.add(timer, forMode: .common)
        return SystemTimerToken(timer)
    }

    // Intentionally CPU-only even while visible. This does not duplicate the
    // visible timer's network/disk probes when Health publishes an update.
    func refresh() {
        if let previousCPU,
            SystemMetrics.validInterval(from: previousCPU.uptime, to: clock(), maximum: 0.999, minimum: 0)
        {
            return
        }
        request(details: false)
    }

    // A deliberate refresh updates the visible network and storage readings,
    // including storage that is still inside its automatic cache deadline.
    func refreshDetails() {
        guard isVisible, !sleeping else { return }
        request(details: true, forceDisk: true)
    }

    func setVisible(_ value: Bool) {
        guard isVisible != value else { return }
        isVisible = value
        generation += 1
        detailGate.set(value && !sleeping, generation: generation)
        if value, !sleeping {
            // History records only this visible session. Reopening never draws
            // a continuous line across a period when history was paused.
            history = []; networkHistory = []; memoryHistory = []
            startVisibleTimer()
            request(details: true)
        } else {
            timer?.cancel(); timer = nil; pendingDetails = false; pendingForceDisk = false
            previousNetwork = nil
            clearNetwork()
        }
    }

    func systemWillSleep() {
        guard !sleeping else { return }
        sleeping = true; generation += 1; detailGate.set(false, generation: generation)
        timer?.cancel(); timer = nil
        previousCPU = nil; previousNetwork = nil
        pendingCPU = false; pendingDetails = false; pendingForceDisk = false
        history = []; networkHistory = []; memoryHistory = []; clearRates()
    }
    func systemDidWake() {
        guard sleeping else { return }
        sleeping = false; generation += 1
        previousCPU = nil; previousNetwork = nil; lastDiskAttempt = nil
        detailGate.set(isVisible, generation: generation)
        if isVisible { startVisibleTimer() }
        request(details: isVisible)
    }

    // Consume the owning Health reader's sample. No additional native read or
    // timer is needed, and hidden/duplicate callbacks never grow this history.
    func recordMemory(usedBytes: UInt64?, totalBytes: UInt64?, sampleUptime: TimeInterval) {
        guard isVisible, !sleeping else { return }
        let now = clock()
        guard SystemMetrics.validInterval(from: sampleUptime, to: now, maximum: 45, minimum: 0),
            let usedBytes, let totalBytes, totalBytes > 0, usedBytes <= totalBytes
        else {
            memoryHistory = []
            return
        }
        if let last = memoryHistory.last {
            if now < last.uptime || totalBytes != last.totalBytes || sampleUptime - last.uptime > 45 {
                memoryHistory = []
            } else if sampleUptime <= last.uptime {
                return
            }
        }
        memoryHistory.append(
            SystemMemoryHistoryPoint(uptime: sampleUptime, usedBytes: usedBytes, totalBytes: totalBytes))
        if memoryHistory.count > Self.historyLimit { memoryHistory = Array(memoryHistory.suffix(Self.historyLimit)) }
    }

    private func startVisibleTimer() {
        guard timer == nil else { return }
        let timerGeneration = generation
        timer = timerFactory(2) { [weak self] in
            guard let self, self.isVisible, !self.sleeping, self.generation == timerGeneration else { return }
            self.request(details: true)
        }
    }

    private func request(details: Bool, forceDisk: Bool = false) {
        guard !sleeping else { return }
        if isReading {
            pendingCPU = true; pendingDetails = pendingDetails || (details && isVisible)
            pendingForceDisk = pendingForceDisk || (forceDisk && details && isVisible)
            return
        }
        isReading = true
        let readGeneration = generation
        let now = clock()
        let diskDue = forceDisk || (lastDiskAttempt.map { now < $0 || now - $0 >= 30 } ?? true)
        let sampler = self.sampler, gate = detailGate
        queue.async { [weak self] in
            // A detailed read queued just before close must not start network
            // or disk work after close. Already running native calls finish.
            let network = details && gate.get(for: readGeneration)
            let disk = network && diskDue
            let sample = sampler.read(includeNetwork: network, includeDisk: disk)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isReading = false
                if !self.sleeping, self.generation == readGeneration {
                    self.publish(sample, readNetwork: network, readDisk: disk)
                }
                let details = self.pendingDetails && self.isVisible
                let forceDisk = self.pendingForceDisk && details
                let pending = self.pendingCPU || details
                self.pendingCPU = false; self.pendingDetails = false; self.pendingForceDisk = false
                if pending, !self.sleeping { self.request(details: details, forceDisk: forceDisk) }
            }
        }
    }

    private func publish(_ sample: SystemMetricSample, readNetwork: Bool, readDisk: Bool) {
        let tooSoon: Bool = {
            guard let previousCPU, let a = previousCPU.cpu, let b = sample.cpu,
                SystemMetrics.validInterval(from: previousCPU.uptime, to: sample.uptime, maximum: 0.999, minimum: 0)
            else { return false }
            return b.user >= a.user && b.system >= a.system && b.idle >= a.idle && b.nice >= a.nice
        }()
        // A detail read immediately after a background update still needs its
        // network/disk values, but should not erase a valid CPU delta.
        let cpu = tooSoon ? snapshot?.cpuPercent : SystemMetrics.cpuPercent(before: previousCPU, after: sample)
        let cpuBreakdown =
            tooSoon ? snapshot?.cpuBreakdown : SystemMetrics.cpuBreakdown(before: previousCPU, after: sample)
        let clockReset =
            !sample.uptime.isFinite
            || snapshot.map { sample.uptime < $0.uptime } == true
            || (!tooSoon && previousCPU.map { sample.uptime <= $0.uptime } == true)
        if clockReset, isVisible {
            history = []; networkHistory = []; memoryHistory = []; previousNetwork = nil
        }
        if !tooSoon {
            previousCPU = sample.cpu == nil ? nil : sample
        }
        if isVisible, sample.uptime.isFinite, sample.uptime >= 0,
            (!tooSoon || history.isEmpty), history.last.map({ sample.uptime > $0.uptime }) ?? true
        {
            history.append(SystemCPUHistoryPoint(uptime: sample.uptime, cpuPercent: cpu))
            if history.count > Self.historyLimit { history = Array(history.suffix(Self.historyLimit)) }
        }
        if readDisk {
            lastDiskAttempt = sample.uptime.isFinite ? sample.uptime : clock()
            cachedDisk = sample.disk
        }
        var received = snapshot?.receiveBytesPerSecond
        var sent = snapshot?.sendBytesPerSecond
        var networkInterface = snapshot?.networkInterface
        var networkDate = snapshot?.networkReadAt
        var networkUptime = snapshot?.networkUptime
        if readNetwork, isVisible {
            let rates = SystemMetrics.networkRates(before: previousNetwork, after: sample)
            received = rates?.received; sent = rates?.sent
            networkInterface = sample.network?.interface
            networkDate = sample.network == nil ? nil : sample.readAt
            networkUptime = sample.network == nil ? nil : sample.uptime
            previousNetwork = sample.network == nil ? nil : sample
            if sample.uptime.isFinite, sample.uptime >= 0,
                networkHistory.last.map({ sample.uptime > $0.uptime }) ?? true
            {
                networkHistory.append(
                    SystemNetworkHistoryPoint(
                        uptime: sample.uptime,
                        receiveBytesPerSecond: received, sendBytesPerSecond: sent, interface: networkInterface))
                if networkHistory.count > Self.historyLimit {
                    networkHistory = Array(networkHistory.suffix(Self.historyLimit))
                }
            }
        } else if !isVisible {
            received = nil; sent = nil; networkInterface = nil; networkDate = nil; networkUptime = nil
            previousNetwork = nil
        }
        let now = clock()
        let next = SystemStatusSnapshot(
            cpuPercent: cpu, cpuBreakdown: cpuBreakdown, receiveBytesPerSecond: received,
            sendBytesPerSecond: sent, networkInterface: networkInterface,
            networkReadAt: networkDate, networkUptime: networkUptime, disk: cachedDisk,
            hardware: sample.hardware, readAt: sample.readAt, uptime: sample.uptime)
        snapshot = next
        showStatusCPU(SystemStatusPresentation.cpuLabel(cpu, fresh: next.isFresh(at: now)))
    }

    private func clearNetwork() { clearRates(clearCPU: false) }
    private func clearRates(clearCPU: Bool = true) {
        guard let old = snapshot else { return }
        snapshot = SystemStatusSnapshot(
            cpuPercent: clearCPU ? nil : old.cpuPercent,
            cpuBreakdown: clearCPU ? nil : old.cpuBreakdown,
            disk: old.disk, hardware: old.hardware, readAt: old.readAt, uptime: old.uptime)
        if clearCPU { showStatusCPU(nil) }
    }

    private func showStatusCPU(_ label: Int?) {
        guard label != statusCPU else { return }
        statusCPU = label; onChange()
    }
}
