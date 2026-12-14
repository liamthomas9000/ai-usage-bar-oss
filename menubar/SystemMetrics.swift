import Darwin
import Foundation
import SystemConfiguration

struct SystemHardwareInfo: Equatable {
    let chip: String
    let model: String
    let logicalCores: Int
    let physicalCores: Int
    let memoryBytes: UInt64

    static let current = SystemHardwareInfo(
        chip: SystemMetrics.sysctlString("machdep.cpu.brand_string") ?? "Apple Silicon",
        model: SystemMetrics.sysctlString("hw.model") ?? "Mac",
        logicalCores: max(1, ProcessInfo.processInfo.processorCount),
        physicalCores: max(1, Int(SystemMetrics.sysctlUInt32("hw.physicalcpu") ?? 1)),
        memoryBytes: ProcessInfo.processInfo.physicalMemory)
}

struct SystemDiskSnapshot: Equatable {
    let totalBytes: UInt64
    // Includes space macOS can make available for important usage.
    let availableBytes: UInt64
    let readAt: Date
    let uptime: TimeInterval

    init(
        totalBytes: UInt64, availableBytes: UInt64, readAt: Date = Date(),
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.totalBytes = totalBytes; self.availableBytes = availableBytes
        self.readAt = readAt; self.uptime = uptime
    }
    var availableFraction: Double? {
        guard totalBytes > 0, availableBytes <= totalBytes else { return nil }
        return Double(availableBytes) / Double(totalBytes)
    }
    var usedBytes: UInt64? { availableFraction == nil ? nil : totalBytes - availableBytes }
}

struct SystemCPUCounters: Equatable {
    let user: UInt64
    let system: UInt64
    let idle: UInt64
    let nice: UInt64
}

struct SystemCPUBreakdown: Equatable {
    let userPercent: Double
    let systemPercent: Double
    let idlePercent: Double
}

struct SystemNetworkCounters: Equatable {
    let interface: String
    let receivedBytes: UInt64
    let sentBytes: UInt64
}

struct SystemMetricSample {
    let cpu: SystemCPUCounters?
    let network: SystemNetworkCounters?
    let disk: SystemDiskSnapshot?
    let hardware: SystemHardwareInfo
    let readAt: Date
    let uptime: TimeInterval

    init(
        cpu: SystemCPUCounters? = nil, network: SystemNetworkCounters? = nil,
        disk: SystemDiskSnapshot? = nil, hardware: SystemHardwareInfo = .current,
        readAt: Date = Date(), uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.cpu = cpu; self.network = network; self.disk = disk; self.hardware = hardware
        self.readAt = readAt; self.uptime = uptime
    }
}

struct SystemStatusSnapshot: Equatable {
    let cpuPercent: Double?
    let cpuBreakdown: SystemCPUBreakdown?
    let receiveBytesPerSecond: Double?
    let sendBytesPerSecond: Double?
    let networkInterface: String?
    let networkReadAt: Date?
    let networkUptime: TimeInterval?
    let disk: SystemDiskSnapshot?
    let hardware: SystemHardwareInfo
    let readAt: Date
    let uptime: TimeInterval

    init(
        cpuPercent: Double? = nil, cpuBreakdown: SystemCPUBreakdown? = nil, receiveBytesPerSecond: Double? = nil,
        sendBytesPerSecond: Double? = nil, networkInterface: String? = nil,
        networkReadAt: Date? = nil, networkUptime: TimeInterval? = nil,
        disk: SystemDiskSnapshot? = nil, hardware: SystemHardwareInfo = .current,
        readAt: Date = Date(), uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.cpuPercent = cpuPercent; self.cpuBreakdown = cpuBreakdown
        self.receiveBytesPerSecond = receiveBytesPerSecond
        self.sendBytesPerSecond = sendBytesPerSecond; self.networkInterface = networkInterface
        self.networkReadAt = networkReadAt; self.networkUptime = networkUptime
        self.disk = disk; self.hardware = hardware; self.readAt = readAt; self.uptime = uptime
    }
    func isFresh(at now: TimeInterval) -> Bool {
        SystemMetrics.validInterval(from: uptime, to: now, maximum: 45, minimum: 0)
    }
    var fresh: Bool { isFresh(at: ProcessInfo.processInfo.systemUptime) }
    func isNetworkFresh(at now: TimeInterval) -> Bool {
        guard let networkUptime else { return false }
        return SystemMetrics.validInterval(from: networkUptime, to: now, maximum: 6, minimum: 0)
    }
    var networkFresh: Bool { isNetworkFresh(at: ProcessInfo.processInfo.systemUptime) }
}

struct SystemCPUHistoryPoint: Identifiable, Equatable {
    var id: TimeInterval { uptime }
    let uptime: TimeInterval
    let cpuPercent: Double?
}

struct SystemNetworkHistoryPoint: Identifiable, Equatable {
    var id: TimeInterval { uptime }
    let uptime: TimeInterval
    let receiveBytesPerSecond: Double?
    let sendBytesPerSecond: Double?
    let interface: String?
}

struct SystemMemoryHistoryPoint: Identifiable, Equatable {
    var id: TimeInterval { uptime }
    let uptime: TimeInterval
    let usedBytes: UInt64
    let totalBytes: UInt64
}

protocol SystemMetricsSampling: AnyObject {
    func read(includeNetwork: Bool, includeDisk: Bool) -> SystemMetricSample
}

final class NativeSystemMetricsSampler: SystemMetricsSampling {
    func read(includeNetwork: Bool, includeDisk: Bool) -> SystemMetricSample {
        let cpu = SystemMetrics.readCPU()
        let network = includeNetwork ? SystemMetrics.readNetwork() : nil
        let disk = includeDisk ? SystemMetrics.readDisk() : nil
        return SystemMetricSample(cpu: cpu, network: network, disk: disk)
    }
}

enum SystemMetrics {
    static func validInterval(
        from: TimeInterval, to: TimeInterval,
        maximum: TimeInterval, minimum: TimeInterval = 0.1
    ) -> Bool {
        guard from.isFinite, to.isFinite, from >= 0 else { return false }
        let interval = to - from
        return interval >= minimum && interval <= maximum
    }

    // Total-machine utilization: unlike per-process CPU, 100% means all cores.
    // A reset/wrap is unknown for one interval, never a saturated false spike.
    static func cpuPercent(before: SystemMetricSample?, after: SystemMetricSample) -> Double? {
        guard let delta = cpuDeltas(before: before, after: after),
            let busy = add(delta.user, delta.system)
        else { return nil }
        return Double(busy) / Double(delta.total) * 100
    }

    static func cpuBreakdown(before: SystemMetricSample?, after: SystemMetricSample) -> SystemCPUBreakdown? {
        guard let delta = cpuDeltas(before: before, after: after) else { return nil }
        return SystemCPUBreakdown(
            userPercent: Double(delta.user) / Double(delta.total) * 100,
            systemPercent: Double(delta.system) / Double(delta.total) * 100,
            idlePercent: Double(delta.idle) / Double(delta.total) * 100)
    }

    private static func cpuDeltas(before: SystemMetricSample?, after: SystemMetricSample)
        -> (user: UInt64, system: UInt64, idle: UInt64, total: UInt64)?
    {
        guard let before, let a = before.cpu, let b = after.cpu,
            validInterval(from: before.uptime, to: after.uptime, maximum: 45),
            b.user >= a.user, b.system >= a.system, b.idle >= a.idle, b.nice >= a.nice,
            let user = add(b.user - a.user, b.nice - a.nice),
            let busy = add(user, b.system - a.system),
            let total = add(busy, b.idle - a.idle), total > 0
        else { return nil }
        return (user, b.system - a.system, b.idle - a.idle, total)
    }

    static func networkRates(before: SystemMetricSample?, after: SystemMetricSample)
        -> (received: Double, sent: Double)?
    {
        guard let before, let a = before.network, let b = after.network,
            a.interface == b.interface, isPhysicalInterface(b.interface),
            validInterval(from: before.uptime, to: after.uptime, maximum: 6),
            b.receivedBytes >= a.receivedBytes, b.sentBytes >= a.sentBytes
        else { return nil }
        let elapsed = after.uptime - before.uptime
        let received = Double(b.receivedBytes - a.receivedBytes) / elapsed
        let sent = Double(b.sentBytes - a.sentBytes) / elapsed
        guard received.isFinite, sent.isFinite, received >= 0, sent >= 0,
            received <= 1_000_000_000_000, sent <= 1_000_000_000_000
        else { return nil }
        return (received, sent)
    }

    static func isPhysicalInterface(_ name: String) -> Bool {
        let suffix = name.dropFirst(2)
        return name.hasPrefix("en") && !suffix.isEmpty && suffix.allSatisfy { $0.isASCII && $0.isNumber }
    }

    static func selectNetwork(_ interfaces: [SystemNetworkCounters], primary: String?) -> SystemNetworkCounters? {
        let physical = interfaces.filter { isPhysicalInterface($0.interface) }
        if let primary, let selected = physical.first(where: { $0.interface == primary }) { return selected }
        // With multiple active physical interfaces, guessing would misattribute
        // traffic. Virtual VPN/bridge/AWDL interfaces are never summed in.
        return physical.count == 1 ? physical[0] : nil
    }

    // One send right for the process lifetime; every sample reuses it instead
    // of acquiring and releasing a host port.
    private static let host = mach_host_self()
    // One configd session for the process lifetime, used only by the serial
    // sampler queue while System is visible.
    private static let store = SCDynamicStoreCreate(nil, "AIUsageBarSystem" as CFString, nil, nil)

    static func readCPU() -> SystemCPUCounters? {
        var value = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &value) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count >= 4 else { return nil }
        return SystemCPUCounters(
            user: UInt64(value.cpu_ticks.0), system: UInt64(value.cpu_ticks.1),
            idle: UInt64(value.cpu_ticks.2), nice: UInt64(value.cpu_ticks.3))
    }

    static func readNetwork() -> SystemNetworkCounters? {
        var primary: String?
        if let store {
            for key in ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] where primary == nil {
                primary =
                    (SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any])?["PrimaryInterface"] as? String
            }
        }
        // NET_RT_IFLIST2 supplies the 64-bit interface byte counters. The older
        // getifaddrs if_data counters wrap at 4GiB and are unsuitable here.
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0,
            size > 0, size <= 1_048_576
        else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        let result = bytes.withUnsafeMutableBytes { sysctl(&mib, UInt32(mib.count), $0.baseAddress, &size, nil, 0) }
        guard result == 0, size <= bytes.count else { return nil }
        var interfaces: [SystemNetworkCounters] = []
        bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset + 4 <= size {
                let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard length >= 4, offset + length <= size else { break }
                defer { offset += length }
                guard buffer[offset + 3] == RTM_IFINFO2, length >= MemoryLayout<if_msghdr2>.size else { continue }
                let info = buffer.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                guard info.ifm_flags & IFF_UP != 0, info.ifm_flags & IFF_RUNNING != 0,
                    info.ifm_flags & IFF_LOOPBACK == 0
                else { continue }
                var name = [CChar](repeating: 0, count: Int(IFNAMSIZ))
                guard if_indextoname(UInt32(info.ifm_index), &name) != nil else { continue }
                let interface = String(cString: name)
                guard isPhysicalInterface(interface) else { continue }
                interfaces.append(
                    SystemNetworkCounters(
                        interface: interface,
                        receivedBytes: info.ifm_data.ifi_ibytes, sentBytes: info.ifm_data.ifi_obytes))
            }
        }
        return selectNetwork(interfaces, primary: primary)
    }

    static func readDisk() -> SystemDiskSnapshot? {
        guard
            let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [
                .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
            ]),
            let total = values.volumeTotalCapacity, let available = values.volumeAvailableCapacityForImportantUsage,
            total > 0, available >= 0, UInt64(available) <= UInt64(total)
        else { return nil }
        return SystemDiskSnapshot(totalBytes: UInt64(total), availableBytes: UInt64(available))
    }

    fileprivate static func sysctlString(_ key: String) -> String? {
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 1, size <= 512 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(key, &bytes, &size, nil, 0) == 0 else { return nil }
        let value = String(cString: bytes).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
    fileprivate static func sysctlUInt32(_ key: String) -> UInt32? {
        var value: UInt32 = 0; var size = MemoryLayout<UInt32>.size
        guard sysctlbyname(key, &value, &size, nil, 0) == 0, size == MemoryLayout<UInt32>.size else { return nil }
        return value
    }
    private static func add(_ a: UInt64, _ b: UInt64) -> UInt64? {
        let next = a.addingReportingOverflow(b)
        return next.overflow ? nil : next.partialValue
    }
}
