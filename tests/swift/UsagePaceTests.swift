import AppKit
import Foundation

struct UsagePaceTests {
    static var checks = 0
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        precondition(condition(), message)
    }
    static func window(
        used: Double, elapsedHours: Double = 84, durationHours: Double = 168,
        stale: Bool = false, error: String? = nil, estimated: Bool = false
    ) -> ReportWindow {
        let date = ISO8601DateFormatter()
        let reset = now.addingTimeInterval((durationHours - elapsedHours) * 3600)
        let account: [String: Any] = [
            "id": "fixture",
            "windows": [
                [
                    "type": durationHours == 5 ? "rolling_5h" : "weekly", "unit": "percent",
                    "used_fraction": used, "state": "on_pace", "duration_seconds": durationHours * 3600,
                    "resets_at": date.string(from: reset), "last_reading_at": date.string(from: now),
                    "stale": stale, "ceiling_confidence": estimated ? "estimated" : "confirmed",
                    "quota_error": error as Any? ?? NSNull(),
                ]
            ],
        ]
        return Report.parse(try! JSONSerialization.data(withJSONObject: ["accounts": [account]]))!.accounts[0].windows[
            0]
    }
    static func main() {
        let cases: [(Double, Double, UsagePace, String)] = [
            (0, 84, .blue, "Zero consumption projects below 90 percent"),
            (0.4499, 84, .blue, "Just below 90 percent projected"),
            (0.45, 84, .green, "Exactly 90 percent projected is green"),
            (0.475, 84, .green, "95 percent projected is green"),
            (0.5, 84, .green, "Exactly on pace is green"),
            (0.5001, 84, .yellow, "Slightly early is yellow"),
            (0.5, 69.0003, .yellow, "Just under 30 hours early"),
            (0.5, 69, .yellow, "Exactly 30 hours early is yellow"),
            (0.5, 68.9997, .red, "Over 30 hours early is red"),
            (1, 138, .red, "Already exhausted with 30 hours left"),
            (1, 137, .red, "Already exhausted with over 30 hours left"),
        ]
        for (used, elapsed, expected, name) in cases {
            check(UsagePresentation.pace(window: window(used: used, elapsedHours: elapsed), now: now) == expected, name)
        }
        for used in [0.9951, 0.9999, 1.0] {
            let exhausted = window(used: used, elapsedHours: 167)
            check(UsagePresentation.compact(fraction: used) == "0%", "Boundary fixture displays zero")
            check(
                UsagePresentation.pace(window: exhausted, now: now) == .red,
                "Every displayed zero is red even near reset")
        }
        var noDuration = window(used: 1, elapsedHours: 167)
        noDuration.durationSeconds = nil
        check(
            UsagePresentation.pace(window: noDuration, now: now) == .red, "Measured exhaustion needs no pace duration")
        check(
            UsagePresentation.pace(window: window(used: 1, stale: true), now: now) == .neutral,
            "Stale exhaustion stays neutral")
        check(
            UsagePresentation.pace(window: window(used: 1), now: now, accountError: "login") == .neutral,
            "Unverified exhaustion stays neutral")
        check(
            UsagePresentation.paceSummary(window: window(used: 1), now: now).contains("0%"),
            "Exhaustion hover explains zero remaining")
        check(
            UsagePresentation.pace(window: window(used: 0.75, elapsedHours: 2, durationHours: 5), now: now) == .yellow,
            "Five-hour session uses the same absolute 30-hour rule")
        check(
            UsagePresentation.pace(window: window(used: 0.4, stale: true), now: now) == .neutral, "Stale stays neutral")
        check(
            UsagePresentation.pace(window: window(used: 0.4, error: "HTTP 401"), now: now) == .neutral,
            "Window error stays neutral")
        check(
            UsagePresentation.pace(window: window(used: 0.4), now: now, accountError: "login") == .neutral,
            "Account error stays neutral")
        check(
            UsagePresentation.pace(window: window(used: 0.4), now: now, reportFresh: false) == .neutral,
            "Stalled report stays neutral")
        check(
            UsagePresentation.pace(window: window(used: 0.4, estimated: true), now: now) == .neutral,
            "Estimated allowance is not a verified forecast")
        check(
            UsagePresentation.pace(window: window(used: 0.4, elapsedHours: 0), now: now) == .neutral,
            "No elapsed time has no measurable pace")
        check(
            UsagePresentation.pace(window: window(used: 0.4, elapsedHours: 169), now: now) == .neutral,
            "Expired reset stays neutral")
        check(
            UsagePresentation.pace(window: window(used: 0.4), now: now.addingTimeInterval(301)) == .neutral,
            "Old timestamps cannot look current")
        check(
            UsagePresentation.pace(window: window(used: 0.4), now: now.addingTimeInterval(-1)) == .neutral,
            "Future observation stays neutral")
        check(UsagePresentation.pace(window: nil, now: now) == .neutral, "Missing window stays neutral")
        var invalid = window(used: 0.45)
        invalid.durationSeconds = nil
        check(UsagePresentation.pace(window: invalid, now: now) == .neutral, "Missing duration stays neutral")
        invalid.durationSeconds = .infinity
        check(UsagePresentation.pace(window: invalid, now: now) == .neutral, "Invalid duration stays neutral")
        invalid.durationSeconds = 0
        check(UsagePresentation.pace(window: invalid, now: now) == .neutral, "Zero duration stays neutral")
        check(
            UsagePresentation.paceSummary(window: window(used: 0.45), now: now).contains("90%"),
            "Hover explains projected usage")
        check(
            UsagePresentation.paceSummary(window: window(used: 0.5, elapsedHours: 69), now: now).contains("30"),
            "Hover explains early exhaustion")
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
                for (pace, expected) in [
                    (UsagePace.blue, NSColor.systemBlue), (.green, .systemGreen), (.yellow, .systemYellow),
                    (.red, .systemRed),
                ] {
                    let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
                        pace.color.setFill(); rect.fill(); return true
                    }
                    let actual = NSBitmapImageRep(data: image.tiffRepresentation!)!.colorAt(x: 5, y: 5)!
                        .usingColorSpace(.deviceRGB)!
                    let reference = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
                        expected.setFill(); rect.fill(); return true
                    }
                    let want = NSBitmapImageRep(data: reference.tiffRepresentation!)!.colorAt(x: 5, y: 5)!
                        .usingColorSpace(.deviceRGB)!
                    check(
                        abs(actual.redComponent - want.redComponent) < 0.01
                            && abs(actual.greenComponent - want.greenComponent) < 0.01
                            && abs(actual.blueComponent - want.blueComponent) < 0.01,
                        "Rendered native pace colour in " + appearance.rawValue)
                }
            }
        }
        print("\(checks) usage pace and rendered colour checks passed")
    }
}
