import Foundation
import AppKit

enum UsagePace: String {
    case neutral, blue, green, yellow, red

    var color: NSColor {
        switch self {
        case .neutral: return .secondaryLabelColor
        case .blue: return .systemBlue
        case .green: return .systemGreen
        case .yellow: return .systemYellow
        case .red: return .systemRed
        }
    }
}

enum UsagePresentation {
    /// A reading older than this carries no forecast or exhaustion colour,
    /// unless the report gives the window its own `max_age_seconds`.
    static let forecastMaxAge: TimeInterval = 300
    // Forecast from the provider window's cumulative average at observation
    // time. An unchanged reading must not acquire a slower pace as it ages.
    private static func projection(
        window: ReportWindow?, now: Date, reportFresh: Bool,
        accountError: String?
    ) -> (total: Double, early: TimeInterval)? {
        guard reportFresh, accountError == nil, let window, window.measurable,
            !window.stale, !window.estimated, window.quotaError == nil,
            window.usedFraction.isFinite, (0...1).contains(window.usedFraction),
            let duration = window.durationSeconds, duration.isFinite, duration > 0,
            let reset = Timestamps.parse(window.resetsAt), let observed = Timestamps.parse(window.lastReadingAt),
            observed <= now, now.timeIntervalSince(observed) <= window.currentFor, reset > now
        else { return nil }
        let elapsed = duration - reset.timeIntervalSince(observed)
        guard elapsed > 0, elapsed <= duration else { return nil }
        let total = window.usedFraction * duration / elapsed
        guard total.isFinite else { return nil }
        let early = window.usedFraction > 0 ? duration - elapsed / window.usedFraction : 0
        return (total, early)
    }

    // Exhaustion overrides the forecast, including values rounded to 0%.
    // Keep unknown, expired and stale readings neutral.
    private static func displayedZero(
        window: ReportWindow?, now: Date, reportFresh: Bool,
        accountError: String?
    ) -> Bool {
        guard reportFresh, accountError == nil, let window, window.measurable,
            !window.stale, !window.estimated, window.quotaError == nil,
            compact(fraction: window.usedFraction) == "0%",
            let observed = Timestamps.parse(window.lastReadingAt), observed <= now,
            now.timeIntervalSince(observed) <= window.currentFor
        else { return false }
        if let reset = Timestamps.parse(window.resetsAt), reset <= now { return false }
        return true
    }

    static func pace(
        window: ReportWindow?, now: Date = Date(), reportFresh: Bool = true,
        accountError: String? = nil
    ) -> UsagePace {
        if displayedZero(window: window, now: now, reportFresh: reportFresh, accountError: accountError) { return .red }
        guard
            let forecast = projection(
                window: window, now: now, reportFresh: reportFresh,
                accountError: accountError)
        else { return .neutral }
        if forecast.total < 0.9 { return .blue }
        if forecast.total <= 1 { return .green }
        return forecast.early > 30 * 3600 ? .red : .yellow
    }

    static func paceSummary(
        window: ReportWindow?, now: Date = Date(), reportFresh: Bool = true,
        accountError: String? = nil
    ) -> String {
        if displayedZero(window: window, now: now, reportFresh: reportFresh, accountError: accountError) {
            return "0% remaining: exhausted or below 0.5%, waiting for reset"
        }
        guard
            let forecast = projection(
                window: window, now: now, reportFresh: reportFresh,
                accountError: accountError)
        else { return "Usage pace unavailable" }
        if forecast.total <= 1 {
            return "At this pace: " + String(format: "%.0f%%", forecast.total * 100) + " used by reset"
        }
        return "At this pace: runs out " + String(format: "%.1f", forecast.early / 3600) + " hours before reset"
    }

    // A verified age-only snapshot remains useful, but cannot look current.
    // Missing data, authentication errors and a stalled UI still hide numbers.
    static func menuText(window: ReportWindow?, reportFresh: Bool = true, accountError: String? = nil) -> String {
        guard reportFresh, accountError == nil, let window, window.measurable,
            window.quotaError == nil
        else { return "--" }
        if window.stale && window.staleReason != "reading_age" { return "--" }
        return compact(fraction: window.usedFraction, estimated: window.estimated) + (window.stale ? "*" : "")
    }
    // Keep the configured account order within each provider, even if hidden
    // accounts or custom ordering leave that provider's entries non-adjacent.
    static func providerGroups(_ icons: [String]) -> [[Int]] {
        var names: [String] = []
        var groups: [[Int]] = []
        for (index, icon) in icons.enumerated() {
            if let group = names.firstIndex(of: icon) {
                groups[group].append(index)
            } else {
                names.append(icon); groups.append([index])
            }
        }
        return groups
    }

    static func compact(fraction: Double?, estimated: Bool = false) -> String {
        guard let fraction = fraction, fraction.isFinite, (0...1).contains(fraction) else { return "--" }
        return (estimated ? "≈" : "") + "\(Int(((1 - fraction) * 100).rounded()))%"
    }
    static func text(fraction: Double?, mode: String, estimated: Bool = false) -> String {
        guard let fraction = fraction, fraction.isFinite, (0...1).contains(fraction) else { return "--" }
        let percent = Int(((mode == "used" ? fraction : 1 - fraction) * 100).rounded())
        return (estimated ? "≈" : "") + "\(percent)% " + (mode == "used" ? "used" : "left")
    }

    /// Short counts for detail lines: 950, 1.2k, 20k, 202M. Rounds up a
    /// unit instead of printing "1000k".
    static func count(_ n: Int) -> String {
        if n < 1000 { return String(max(0, n)) }
        let units = ["k", "M", "B", "T"]
        var value = Double(n)
        var unit = 0
        repeat { value /= 1000; unit += 1 } while value >= 999.5 && unit < units.count
        return String(format: value < 9.95 ? "%.1f" : "%.0f", value) + units[unit - 1]
    }
}
