import Foundation

// MARK: - Shared timestamp formatting

/// Formatters are expensive to build; these are created once and reused by
/// every render, log line and heartbeat (all formatters used are thread-safe).
enum Timestamps {
    private static let utc = ISO8601DateFormatter()
    private static let fractional: ISO8601DateFormatter = {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser
    }()
    private static let displayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE d MMM, HH:mm z"
        formatter.timeZone = .autoupdatingCurrent
        return formatter
    }()

    /// Current (or given) time as ISO-8601 UTC with a trailing Z.
    static func utcString(_ date: Date = Date()) -> String { utc.string(from: date) }

    /// Parses report timestamps with or without fractional seconds.
    static func parse(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        return fractional.date(from: raw) ?? utc.date(from: raw)
    }

    /// "Mon 6 Oct, 14:00 UTC" in the Mac's current time zone; the raw text
    /// is returned unchanged if it cannot be parsed.
    static func display(_ raw: String) -> String {
        parse(raw).map { displayFormatter.string(from: $0) } ?? raw
    }
}

// MARK: - Report shapes (subset of the tracker's JSON actually used here)

struct ReportWindow: Equatable {
    let type: String
    let unit: String
    let usedFraction: Double
    let resetsAt: String?
    let lastReadingAt: String?
    let stale: Bool
    let estimated: Bool
    let quotaError: String?
    let staleReason: String?
    var durationSeconds: Double? = nil
    /// How long the reading counts as current (`max_age_seconds`; the
    /// Gemini quota is read every 15 minutes, everything else every 2).
    var maxAgeSeconds: Double? = nil

    var currentFor: TimeInterval { maxAgeSeconds ?? UsagePresentation.forecastMaxAge }

    var measurable: Bool {
        !((unit == "percent" || unit == "calls") && lastReadingAt == nil)
    }

    var remaining: Double? { measurable ? 1 - usedFraction : nil }
    var displayName: String {
        switch type {
        case "rolling_5h": return "Session"
        case "weekly": return "Weekly"
        case "monthly": return "Monthly tools"
        case "weekly_claude_gpt": return "Claude + GPT weekly (shared)"
        case "rolling_5h_claude_gpt": return "Claude + GPT session (shared)"
        default:
            return type.replacingOccurrences(of: "weekly_", with: "").replacingOccurrences(of: "_", with: " ")
                .capitalized
        }
    }
}

/// Banked full usage resets (ChatGPT only), soonest expiry first.
struct BankedResets: Equatable {
    let available: Int
    let expiresAt: [String]

    static func parse(_ raw: Any?) -> BankedResets? {
        guard let d = raw as? [String: Any], let available = d["available"] as? Int else { return nil }
        return BankedResets(available: available, expiresAt: d["expires_at"] as? [String] ?? [])
    }
}

struct ReportAccount: Equatable {
    let id: String
    let label: String
    let windows: [ReportWindow]
    let quotaError: String?
    var refreshError: String? = nil
    var resets: BankedResets? = nil

    func window(_ type: String) -> ReportWindow? {
        windows.first { $0.type == type }
    }
}

struct Report: Equatable {
    let accounts: [ReportAccount]

    static func parse(_ data: Data) -> Report? {
        guard let obj = try? JSONSerialization.jsonObject(with: data),
            let top = obj as? [String: Any],
            let accountsArr = top["accounts"] as? [[String: Any]]
        else { return nil }

        var accounts: [ReportAccount] = []
        for a in accountsArr {
            guard let id = a["id"] as? String else { continue }
            let label = (a["label"] as? String) ?? id
            var windows: [ReportWindow] = []
            for w in (a["windows"] as? [[String: Any]]) ?? [] {
                guard let type = w["type"] as? String,
                    let unit = w["unit"] as? String,
                    let usedFraction = w["used_fraction"] as? Double
                else { continue }
                guard usedFraction.isFinite, (0...1).contains(usedFraction) else { continue }
                let staleVal = (w["stale"] as? Bool) ?? false
                windows.append(
                    ReportWindow(
                        type: type, unit: unit, usedFraction: usedFraction,
                        resetsAt: w["resets_at"] as? String,
                        lastReadingAt: w["last_reading_at"] as? String,
                        stale: staleVal, estimated: (w["ceiling_confidence"] as? String) == "estimated",
                        quotaError: w["quota_error"] as? String,
                        staleReason: w["stale_reason"] as? String,
                        durationSeconds: w["duration_seconds"] as? Double,
                        maxAgeSeconds: w["max_age_seconds"] as? Double))
            }
            accounts.append(
                ReportAccount(
                    id: id, label: label, windows: windows, quotaError: a["quota_error"] as? String,
                    refreshError: a["quota_refresh_error"] as? String,
                    resets: BankedResets.parse(a["resets"])))
        }
        return accounts.count == accountsArr.count ? Report(accounts: accounts) : nil
    }
}
