import Foundation
import Darwin

enum MacMemoryPressure: Int {
    case unknown = 0, normal = 1, warning = 2, critical = 4

    var label: String {
        switch self {
        case .unknown: return "Unknown"
        case .normal: return "Normal"
        case .warning: return "Warning"
        case .critical: return "Critical"
        }
    }
}

enum MacThermalState: Int {
    case unknown = -1, normal = 0, elevated = 1, high = 2, critical = 3

    var label: String {
        switch self {
        case .unknown: return "Unknown"
        case .normal: return "Normal"
        case .elevated: return "Elevated"
        case .high: return "High"
        case .critical: return "Critical"
        }
    }
}

struct MacHealthSnapshot {
    let pressure: MacMemoryPressure
    let thermal: MacThermalState
    let totalMemory: UInt64?
    // Estimate of non-purgeable anonymous, wired and compressor memory.
    // macOS memory pressure, rather than this estimate, determines alerts.
    let usedMemory: UInt64?
    let compressedMemory: UInt64?
    let appMemory: UInt64?
    let wiredMemory: UInt64?
    let swapUsed: UInt64?
    let swapTotal: UInt64?
    let readAt: Date
    let uptime: TimeInterval
    let errors: [String]

    init(
        pressure: MacMemoryPressure, thermal: MacThermalState, totalMemory: UInt64?,
        usedMemory: UInt64?, compressedMemory: UInt64?, swapUsed: UInt64?, swapTotal: UInt64?,
        readAt: Date, uptime: TimeInterval, errors: [String],
        appMemory: UInt64? = nil, wiredMemory: UInt64? = nil
    ) {
        self.pressure = pressure; self.thermal = thermal; self.totalMemory = totalMemory
        self.usedMemory = usedMemory; self.compressedMemory = compressedMemory
        self.appMemory = appMemory; self.wiredMemory = wiredMemory
        self.swapUsed = swapUsed; self.swapTotal = swapTotal
        self.readAt = readAt; self.uptime = uptime; self.errors = errors
    }

    var fresh: Bool { HealthMetrics.isFresh(sampleUptime: uptime, now: ProcessInfo.processInfo.systemUptime) }
}

struct HealthProcessPoint {
    let pid: Int32
    let started: UInt64
    let cpuNanoseconds: UInt64
    let footprint: UInt64
    let uptime: TimeInterval
    // Executable identities are held in memory only. No arguments are read.
    let group: String
    let name: String
}

struct HealthProcess: Identifiable {
    let id: String
    let name: String
    // Sum of the physical footprints of readable processes in this group.
    // It is context for inspection, not proof of the cause of pressure.
    let memoryBytes: UInt64
    // 100% means one logical CPU. Unknown if any current member lacks a delta.
    let cpuPercent: Double?
    let processes: Int
}

enum HealthMetrics {
    static let maximumSampleAge: TimeInterval = 45
    static let maximumProcessCount = 20_000

    // Path -> identity from the previous process sample, rebuilt every sample
    // so it only holds executables that are still running.
    private static let identityLock = NSLock()
    nonisolated(unsafe) private static var identities: [String: (group: String, name: String)] = [:]

    // The exported sysctl returns dispatch flags, not the kernel's internal
    // 0/1/2/3 pressure enum. XNU converts Normal/Warning/Critical to 1/2/4:
    // apple-oss-distributions/xnu/bsd/kern/kern_memorystatus_notify.c.
    static func memoryPressure(raw: UInt32?) -> MacMemoryPressure {
        guard let raw else { return .unknown }
        return MacMemoryPressure(rawValue: Int(raw)) ?? .unknown
    }

    static func thermalState(raw: Int?) -> MacThermalState {
        guard let raw else { return .unknown }
        return MacThermalState(rawValue: raw) ?? .unknown
    }

    static func isFresh(sampleUptime: TimeInterval, now: TimeInterval) -> Bool {
        guard sampleUptime.isFinite, now.isFinite, sampleUptime >= 0 else { return false }
        let age = now - sampleUptime
        return age >= 0 && age <= maximumSampleAge
    }

    static func memoryBreakdown(
        total: UInt64, pageSize: UInt64, anonymous: UInt64,
        purgeable: UInt64, wired: UInt64, compressor: UInt64
    )
        -> (app: UInt64, wired: UInt64, compressed: UInt64, used: UInt64)?
    {
        guard total > 0, pageSize > 0, purgeable <= anonymous else { return nil }
        guard let app = checkedProduct(anonymous - purgeable, pageSize),
            let wired = checkedProduct(wired, pageSize),
            let compressed = checkedProduct(compressor, pageSize),
            let used = checkedSum([app, wired, compressed]),
            used <= total, compressed <= used
        else { return nil }
        return (app, wired, compressed, used)
    }

    static func swapValues(total: UInt64, used: UInt64, available: UInt64)
        -> (used: UInt64, total: UInt64)?
    {
        // The native counters are one snapshot. Zero swap is a valid reading.
        guard used <= total, available <= total,
            let accounted = checkedSum([used, available]), accounted == total
        else { return nil }
        return (used, total)
    }

    static func read() -> MacHealthSnapshot {
        var errors: [String] = []
        let rawPressure: UInt32? = sysctlValue("kern.memorystatus_vm_pressure_level", initial: UInt32(0))
        let pressure = memoryPressure(raw: rawPressure)
        if pressure == .unknown { errors.append("Memory pressure is unavailable.") }

        let thermal = thermalState(raw: ProcessInfo.processInfo.thermalState.rawValue)
        if thermal == .unknown { errors.append("Thermal state is unavailable.") }

        let rawTotal: UInt64? = sysctlValue("hw.memsize", initial: UInt64(0))
        let total = rawTotal.flatMap { $0 > 0 ? $0 : nil }
        if total == nil { errors.append("Total RAM is unavailable.") }

        var used: UInt64?, compressed: UInt64?, app: UInt64?, wired: UInt64?
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var pageSize: vm_size_t = 0
        var statistics = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let pageResult = host_page_size(host, &pageSize)
        let statsResult = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        // REV1 includes the compressor and anonymous page counters we need.
        // Swift cannot import the SDK's offsetof-based REV1_COUNT macro.
        let minimumCount =
            (MemoryLayout<vm_statistics64_data_t>.offset(of: \.swapped_count) ?? Int.max) / MemoryLayout<integer_t>.size
        if pageResult == KERN_SUCCESS, statsResult == KERN_SUCCESS,
            Int(count) >= minimumCount, let total,
            let memory = memoryBreakdown(
                total: total, pageSize: UInt64(pageSize),
                anonymous: UInt64(statistics.internal_page_count),
                purgeable: UInt64(statistics.purgeable_count),
                wired: UInt64(statistics.wire_count),
                compressor: UInt64(statistics.compressor_page_count))
        {
            used = memory.used
            compressed = memory.compressed
            app = memory.app
            wired = memory.wired
        } else {
            errors.append("RAM estimate and compressed memory are unavailable.")
        }

        var swapUsed: UInt64?, swapTotal: UInt64?
        if let swap: xsw_usage = sysctlValue("vm.swapusage", initial: xsw_usage()),
            let validated = swapValues(total: swap.xsu_total, used: swap.xsu_used, available: swap.xsu_avail)
        {
            swapUsed = validated.used
            swapTotal = validated.total
        } else {
            errors.append("Swap usage is unavailable.")
        }
        return MacHealthSnapshot(
            pressure: pressure, thermal: thermal, totalMemory: total,
            usedMemory: used, compressedMemory: compressed,
            swapUsed: swapUsed, swapTotal: swapTotal, readAt: Date(),
            uptime: ProcessInfo.processInfo.systemUptime, errors: errors,
            appMemory: app, wiredMemory: wired)
    }

    static func processIdentity(path: String) -> (group: String, name: String)? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let components = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard components.count > 1 else { return nil }
        if let appIndex = components.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) {
            // The first .app owns nested helper apps and frameworks.
            let group = NSString.path(withComponents: Array(components.prefix(appIndex + 1)))
            let name = URL(fileURLWithPath: group).deletingPathExtension().lastPathComponent
            return name.isEmpty ? nil : (group, name)
        }
        let group = NSString.path(withComponents: components)
        let name = URL(fileURLWithPath: group).lastPathComponent
        return name.isEmpty ? nil : (group, name)
    }

    // rusage CPU times are Mach absolute ticks, even though several other
    // rusage counters use nanoseconds. Convert without overflowing on arm64.
    static func nanoseconds(ticks: UInt64, numerator: UInt32, denominator: UInt32) -> UInt64? {
        guard numerator > 0, denominator > 0,
            let whole = checkedProduct(ticks / UInt64(denominator), UInt64(numerator)),
            let remainder = checkedProduct(ticks % UInt64(denominator), UInt64(numerator))
        else { return nil }
        return checkedSum([whole, remainder / UInt64(denominator)])
    }

    static func processSample() -> [HealthProcessPoint] {
        let requested = proc_listallpids(nil, 0)
        guard requested > 0 else { return [] }
        let capacity = min(maximumProcessCount, max(64, Int(requested) + 128))
        var pids = [Int32](repeating: 0, count: capacity)
        let returned = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard returned > 0 else { return [] }
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom > 0, timebase.numer > 0 else { return [] }

        var seen: Set<Int32> = []
        var pathBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        identityLock.lock(); defer { identityLock.unlock() }
        let previous = identities
        var current: [String: (group: String, name: String)] = [:]
        defer { identities = current }
        return pids.prefix(min(capacity, Int(returned))).compactMap { pid in
            guard pid > 0, seen.insert(pid).inserted,
                let before = processUsage(pid: pid), before.ri_proc_start_abstime > 0
            else { return nil }
            let pathCount = pathBuffer.withUnsafeMutableBytes {
                proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
            }
            guard pathCount > 0, Int(pathCount) <= pathBuffer.count else { return nil }
            let path = pathBuffer.withUnsafeBytes { raw -> String in
                let bytes = raw.prefix(Int(pathCount))
                return String(decoding: bytes[..<(bytes.firstIndex(of: 0) ?? bytes.endIndex)], as: UTF8.self)
            }
            // Identity is a pure function of the path; URL standardization
            // dominates the sample cost, so reuse the previous sample's result.
            guard let identity = current[path] ?? previous[path] ?? processIdentity(path: path),
                let usage = processUsage(pid: pid), usage.ri_proc_start_abstime == before.ri_proc_start_abstime,
                usage.ri_proc_exit_abstime == 0,
                usage.ri_phys_footprint <= UInt64(Int64.max),
                let ticks = checkedSum([usage.ri_user_time, usage.ri_system_time]),
                let cpu = nanoseconds(ticks: ticks, numerator: timebase.numer, denominator: timebase.denom)
            else { return nil }
            current[path] = identity
            // Read again after the path so PID reuse cannot attach old counters
            // to an unrelated app. Inaccessible/exited processes are omitted.
            return HealthProcessPoint(
                pid: pid, started: usage.ri_proc_start_abstime,
                cpuNanoseconds: cpu, footprint: usage.ri_phys_footprint,
                uptime: ProcessInfo.processInfo.systemUptime,
                group: identity.group, name: identity.name)
        }
    }

    static func cpuPercent(
        before: HealthProcessPoint, after: HealthProcessPoint,
        processors: Int = ProcessInfo.processInfo.activeProcessorCount
    ) -> Double? {
        guard before.pid == after.pid, before.started > 0, before.started == after.started,
            before.group == after.group, after.cpuNanoseconds >= before.cpuNanoseconds,
            before.uptime.isFinite, after.uptime.isFinite, before.uptime >= 0
        else { return nil }
        let elapsed = after.uptime - before.uptime
        guard elapsed >= 0.1, elapsed <= maximumSampleAge else { return nil }
        let percent = Double(after.cpuNanoseconds - before.cpuNanoseconds) / 1_000_000_000 / elapsed * 100
        guard percent.isFinite, percent >= 0,
            percent <= Double(max(1, processors)) * 100 + 1
        else { return nil }
        return percent
    }

    static func processGroups(before: [HealthProcessPoint], after: [HealthProcessPoint]) -> [HealthProcess] {
        let previous = uniqueProcesses(before)
        let current = uniqueProcesses(after)
        var groups: [String: (name: String, memory: UInt64, cpu: Double?, count: Int)] = [:]
        var invalidGroups: Set<String> = []
        for point in current.values {
            var group = groups[point.group] ?? (point.name, 0, Optional(0), 0)
            guard let memory = checkedSum([group.memory, point.footprint]) else {
                invalidGroups.insert(point.group)
                continue
            }
            group.memory = memory
            group.count += 1
            if let previous = previous[point.pid], let percent = cpuPercent(before: previous, after: point),
                let cpu = group.cpu
            {
                group.cpu = cpu + percent
            } else {
                group.cpu = nil
            }
            groups[point.group] = group
        }
        return groups.filter { !invalidGroups.contains($0.key) }.map {
            HealthProcess(
                id: $0.key, name: $0.value.name, memoryBytes: $0.value.memory,
                cpuPercent: $0.value.cpu, processes: $0.value.count)
        }.sorted {
            if $0.memoryBytes != $1.memoryBytes { return $0.memoryBytes > $1.memoryBytes }
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.id < $1.id
        }
    }

    private static func uniqueProcesses(_ points: [HealthProcessPoint]) -> [Int32: HealthProcessPoint] {
        var result: [Int32: HealthProcessPoint] = [:]
        var ambiguous: Set<Int32> = []
        for point in points {
            guard point.pid > 0, point.started > 0, point.footprint <= UInt64(Int64.max),
                point.uptime.isFinite, point.uptime >= 0, !point.group.isEmpty, !point.name.isEmpty
            else { continue }
            // Duplicate PIDs are not counted twice. Conflicting identities are
            // omitted, rather than using an arbitrary reused PID's counters.
            if let earlier = result[point.pid], earlier.started != point.started || earlier.group != point.group {
                ambiguous.insert(point.pid)
            } else {
                result[point.pid] = point
            }
        }
        for pid in ambiguous { result.removeValue(forKey: pid) }
        return result
    }

    private static func processUsage(pid: Int32) -> rusage_info_v2? {
        var usage = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        return result == 0 ? usage : nil
    }

    private static func sysctlValue<T>(_ name: String, initial: T) -> T? {
        var value = initial
        var size = MemoryLayout<T>.size
        let result = withUnsafeMutablePointer(to: &value) { sysctlbyname(name, $0, &size, nil, 0) }
        return result == 0 && size == MemoryLayout<T>.size ? value : nil
    }

    private static func checkedSum(_ values: [UInt64]) -> UInt64? {
        var sum: UInt64 = 0
        for value in values {
            let result = sum.addingReportingOverflow(value)
            guard !result.overflow else { return nil }
            sum = result.partialValue
        }
        return sum
    }

    private static func checkedProduct(_ left: UInt64, _ right: UInt64) -> UInt64? {
        let result = left.multipliedReportingOverflow(by: right)
        return result.overflow ? nil : result.partialValue
    }
}
