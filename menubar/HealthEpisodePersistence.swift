import Foundation
import Darwin

/// Saves only delivered alert levels and an observation stamp, never app data.
enum HealthEpisodePersistence {
    static let maximumRestartGap: TimeInterval = 45
    static let maximumClockDifference: TimeInterval = 2

    struct Record: Codable {
        let version: Int
        let bootIdentifier: String
        let observedAt: Date
        let uptime: TimeInterval
        let delivered: [String: Int]
    }

    /// Read only when monitoring starts, keeping preview construction passive.
    static func currentBootIdentifier() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0,
            size > 1, size <= 128
        else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        let result = bytes.withUnsafeMutableBufferPointer {
            sysctlbyname("kern.bootsessionuuid", $0.baseAddress, &size, nil, 0)
        }
        guard result == 0, size > 1, size <= bytes.count,
            bytes[size - 1] == 0
        else { return nil }
        return bytes.withUnsafeBufferPointer { pointer in
            normalizedBoot(String(cString: pointer.baseAddress!))
        }
    }

    static func encode(
        delivered: [HealthCondition: HealthSeverity], bootIdentifier: String?,
        observedAt: Date, uptime: TimeInterval
    ) -> Data? {
        guard let boot = normalizedBoot(bootIdentifier), isValid(uptime),
            observedAt.timeIntervalSinceReferenceDate.isFinite
        else { return nil }
        let levels = delivered.reduce(into: [String: Int]()) { result, item in
            if item.value >= .warning { result[item.key.rawValue] = item.value.rawValue }
        }
        guard !levels.isEmpty else { return nil }
        return try? PropertyListEncoder().encode(
            Record(
                version: 1, bootIdentifier: boot,
                observedAt: observedAt, uptime: uptime, delivered: levels))
    }

    static func restore(
        from data: Data?, bootIdentifier: String?, now: Date,
        uptime: TimeInterval
    ) -> [HealthCondition: HealthSeverity] {
        guard let data, let boot = normalizedBoot(bootIdentifier),
            let record = try? PropertyListDecoder().decode(Record.self, from: data),
            record.version == 1, normalizedBoot(record.bootIdentifier) == boot,
            isValid(uptime), isValid(record.uptime)
        else { return [:] }
        let wallAge = now.timeIntervalSince(record.observedAt)
        let monotonicAge = uptime - record.uptime
        // Missing observations, a new boot, and clock changes cannot prove a
        // previously delivered warning belongs to the present episode.
        guard wallAge.isFinite, wallAge >= 0, wallAge <= maximumRestartGap,
            monotonicAge >= 0, monotonicAge <= maximumRestartGap,
            abs(wallAge - monotonicAge) <= maximumClockDifference
        else { return [:] }
        return record.delivered.reduce(into: [HealthCondition: HealthSeverity]()) { result, item in
            if let condition = HealthCondition(rawValue: item.key),
                let severity = HealthSeverity(rawValue: item.value), severity >= .warning
            {
                result[condition] = severity
            }
        }
    }

    private static func normalizedBoot(_ value: String?) -> String? {
        value.flatMap { UUID(uuidString: $0)?.uuidString }
    }
    private static func isValid(_ uptime: TimeInterval) -> Bool { uptime.isFinite && uptime >= 0 }
}
