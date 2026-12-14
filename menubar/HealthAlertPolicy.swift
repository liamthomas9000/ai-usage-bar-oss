import Foundation

enum HealthCondition: String, Codable, Hashable {
    case memory, heat
}

enum HealthSeverity: Int, Codable, Comparable {
    case unknown = -1
    case normal = 0
    case warning = 1
    case critical = 2

    static func < (lhs: HealthSeverity, rhs: HealthSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct HealthAlert: Equatable {
    let condition: HealthCondition
    let severity: HealthSeverity
}

/// A monotonic-time policy. Producing an alert is an attempt, not proof that
/// macOS delivered it. The caller acknowledges successful delivery separately.
struct HealthAlertPolicy {
    private struct Episode {
        var warningSince: TimeInterval?
        var normalSince: TimeInterval?
        var delivered: HealthSeverity?
        var attempted: HealthSeverity?
        var lastAttempt: TimeInterval?

        mutating func resetContinuity() {
            warningSince = nil
            normalSince = nil
        }
    }

    private var episodes: [HealthCondition: Episode] = [:]
    private var lastUptime: TimeInterval?
    private(set) var snoozedUntil: TimeInterval?

    private static let recoveryDuration: TimeInterval = 60
    private static let retryDuration: TimeInterval = 600
    private static let maximumSampleGap: TimeInterval = 45

    mutating func evaluate(
        memory: HealthSeverity, heat: HealthSeverity,
        uptime: TimeInterval
    ) -> [HealthAlert] {
        guard Self.isValid(uptime) else {
            resetContinuity()
            return []
        }
        if let previous = lastUptime {
            if uptime < previous {
                rebaseClock(from: previous, to: uptime)
                resetContinuity()
            } else if uptime - previous > Self.maximumSampleGap {
                resetContinuity()
            }
        }
        lastUptime = uptime
        if let deadline = snoozedUntil, uptime >= deadline {
            snoozedUntil = nil
        }

        var alerts: [HealthAlert] = []
        for (condition, severity) in [(HealthCondition.memory, memory), (.heat, heat)] {
            var episode = episodes[condition] ?? Episode()
            switch severity {
            case .unknown:
                // An unavailable observation proves neither persistence nor recovery.
                episode.resetContinuity()
            case .normal:
                episode.warningSince = nil
                if episode.normalSince == nil { episode.normalSince = uptime }
                if uptime - episode.normalSince! >= Self.recoveryDuration {
                    episode.delivered = nil
                    episode.attempted = nil
                    episode.lastAttempt = nil
                }
            case .warning, .critical:
                episode.normalSince = nil
                if severity == .warning {
                    if episode.warningSince == nil { episode.warningSince = uptime }
                } else {
                    episode.warningSince = nil
                }
                let delay: TimeInterval = condition == .memory ? 60 : 30
                let persistent =
                    severity == .critical
                    || uptime - (episode.warningSince ?? uptime) >= delay
                let delivered = episode.delivered.map { $0 >= severity } ?? false
                let escalating = episode.attempted.map { severity > $0 } ?? true
                let cooledDown =
                    episode.lastAttempt.map {
                        uptime - $0 >= Self.retryDuration
                    } ?? true
                if persistent, !delivered, snoozedUntil == nil,
                    escalating || cooledDown
                {
                    alerts.append(HealthAlert(condition: condition, severity: severity))
                    episode.attempted = severity
                    episode.lastAttempt = uptime
                }
            }
            episodes[condition] = episode
        }
        return alerts
    }

    mutating func markDelivered(_ alert: HealthAlert, uptime: TimeInterval) {
        guard alert.severity >= .warning, Self.isValid(uptime) else { return }
        var episode = episodes[alert.condition] ?? Episode()
        episode.delivered = max(episode.delivered ?? .unknown, alert.severity)
        episode.attempted = max(episode.attempted ?? .unknown, alert.severity)
        episode.lastAttempt = uptime
        episodes[alert.condition] = episode
    }

    mutating func snooze(until: TimeInterval) {
        guard Self.isValid(until) else { return }
        snoozedUntil = until
    }

    mutating func resetAfterWake(uptime: TimeInterval) {
        resetContinuity()
        // Permission changes and wake can make a previously failed delivery
        // viable. Only actual delivery suppresses the observed episode.
        for condition in [HealthCondition.memory, .heat] {
            var episode = episodes[condition] ?? Episode()
            episode.attempted = nil
            episode.lastAttempt = nil
            episodes[condition] = episode
        }
        guard Self.isValid(uptime) else { return }
        if let previous = lastUptime, uptime < previous {
            rebaseClock(from: previous, to: uptime)
        }
        lastUptime = uptime
    }

    mutating func restoreDelivered(
        condition: HealthCondition, severity: HealthSeverity,
        uptime: TimeInterval
    ) {
        guard severity >= .warning, Self.isValid(uptime) else { return }
        markDelivered(HealthAlert(condition: condition, severity: severity), uptime: uptime)
        var episode = episodes[condition] ?? Episode()
        episode.resetContinuity()
        episodes[condition] = episode
        if lastUptime == nil { lastUptime = uptime }
    }

    func deliveredSeverity(for condition: HealthCondition) -> HealthSeverity? {
        episodes[condition]?.delivered
    }

    private static func isValid(_ uptime: TimeInterval) -> Bool {
        uptime.isFinite && uptime >= 0
    }

    private mutating func resetContinuity() {
        for condition in [HealthCondition.memory, .heat] {
            var episode = episodes[condition] ?? Episode()
            episode.resetContinuity()
            episodes[condition] = episode
        }
    }

    private mutating func rebaseClock(from previous: TimeInterval, to current: TimeInterval) {
        // Keep remaining retry/snooze time if the supplied clock moves backwards.
        // Delivered episode suppression is deliberately unaffected by clock resets.
        for condition in [HealthCondition.memory, .heat] {
            var episode = episodes[condition] ?? Episode()
            if let attempt = episode.lastAttempt {
                let elapsed = max(0, previous - attempt)
                episode.lastAttempt = current - min(elapsed, Self.retryDuration)
            }
            episodes[condition] = episode
        }
        if let deadline = snoozedUntil {
            snoozedUntil = current + max(0, deadline - previous)
        }
    }
}
