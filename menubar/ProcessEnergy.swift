import Foundation
import Darwin

struct EnergyPoint {
    let pid: Int32
    let started: UInt64
    let nanojoules: UInt64
    let uptime: Double
    let group: String
    let name: String
}
struct ProcessEnergy: Identifiable {
    let id: String
    let name: String
    let watts: Double
    let processes: Int
    static func rank(before: [EnergyPoint], after: [EnergyPoint]) -> [ProcessEnergy] {
        let old = Dictionary(before.map { ($0.pid, $0) }, uniquingKeysWith: { _, b in b })
        var groups: [String: (String, Double, Int)] = [:]
        for b in after {
            guard let a = old[b.pid], a.started == b.started, a.group == b.group, b.nanojoules >= a.nanojoules else {
                continue
            }
            let seconds = b.uptime - a.uptime
            guard seconds.isFinite, seconds >= 0.1, seconds <= 15 else { continue }
            let watts = Double(b.nanojoules - a.nanojoules) / 1_000_000_000 / seconds
            guard watts.isFinite, watts >= 0, watts <= 1000 else { continue }
            let oldGroup = groups[b.group] ?? (b.name, 0, 0)
            groups[b.group] = (b.name, oldGroup.1 + watts, oldGroup.2 + 1)
        }
        return groups.map { ProcessEnergy(id: $0.key, name: $0.value.0, watts: $0.value.1, processes: $0.value.2) }
            .filter { $0.watts >= 0.001 }.sorted { $0.watts == $1.watts ? $0.name < $1.name : $0.watts > $1.watts }
            .prefix(8).map { $0 }
    }
    // Path -> (group, name) from the previous sample. Rebuilt every sample, so it
    // only holds executables that are still running.
    private static let identityLock = NSLock()
    nonisolated(unsafe) private static var identities: [String: (group: String, name: String)] = [:]

    static func sample() -> [EnergyPoint] {
        let capacity = min(20_000, max(64, Int(proc_listallpids(nil, 0)) + 128))
        var pids = [Int32](repeating: 0, count: capacity)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        var pathBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        identityLock.lock(); defer { identityLock.unlock() }
        let previous = identities
        var current: [String: (group: String, name: String)] = [:]
        let points = pids.prefix(min(capacity, max(0, Int(count)))).compactMap { pid -> EnergyPoint? in
            guard pid > 0 else { return nil }
            var r = rusage_info_v6()
            let result = withUnsafeMutablePointer(to: &r) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
            }
            guard result == 0 else { return nil }
            let pathCount = pathBuffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
            let path = pathCount > 0 ? String(cString: pathBuffer) : "Process \(pid)"
            let identity: (group: String, name: String)
            if let known = current[path] ?? previous[path] {
                identity = known
            } else if let app = path.range(of: ".app/") {
                let group = String(path[..<app.upperBound].dropLast())
                identity = (group, URL(fileURLWithPath: group).deletingPathExtension().lastPathComponent)
            } else {
                identity = (path, URL(fileURLWithPath: path).lastPathComponent)
            }
            current[path] = identity
            return EnergyPoint(
                pid: pid, started: r.ri_proc_start_abstime, nanojoules: r.ri_energy_nj,
                uptime: ProcessInfo.processInfo.systemUptime, group: identity.group, name: identity.name)
        }
        identities = current
        return points
    }
}

enum PowerProfile: String {
    case battery = "Battery Power", adapter = "AC Power"
    var flag: String { self == .battery ? "-b" : "-c" }
    var label: String { self == .battery ? "On battery" : "On power adapter" }
}
struct PowerPreference: Equatable {
    let key: String
    let mode: Int
    static func parse(_ text: String) -> [PowerProfile: PowerPreference] {
        var profile: PowerProfile?; var result: [PowerProfile: PowerPreference] = [:]
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix(":") { profile = PowerProfile(rawValue: String(trimmed.dropLast())); continue }
            let parts = trimmed.split(whereSeparator: { $0.isWhitespace })
            guard let profile, parts.count == 2, let value = Int(parts[1]), (0...2).contains(value) else { continue }
            let key = String(parts[0])
            guard key == "powermode" || key == "lowpowermode" && value <= 1 else { continue }
            result[profile] = PowerPreference(key: key, mode: value)
        }
        return result
    }
    func command(profile: PowerProfile, enabled: Bool) -> String? {
        guard key == "powermode" || key == "lowpowermode", (0...2).contains(mode) else { return nil }
        return "/usr/bin/pmset \(profile.flag) \(key) \(enabled ? 1 : 0)"
    }
}
