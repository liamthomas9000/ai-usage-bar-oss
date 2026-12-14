import Foundation

struct HealthAlertPolicyTests {
    static var count = 0
    static let memoryWarning = HealthAlert(condition: .memory, severity: .warning)
    static let memoryCritical = HealthAlert(condition: .memory, severity: .critical)
    static let heatWarning = HealthAlert(condition: .heat, severity: .warning)
    static let heatCritical = HealthAlert(condition: .heat, severity: .critical)

    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        count += 1
        precondition(value(), message)
    }

    static func sample(
        _ policy: inout HealthAlertPolicy, _ uptime: TimeInterval,
        memory: HealthSeverity = .unknown, heat: HealthSeverity = .unknown,
        expected: [HealthAlert] = [], _ message: String = "Unexpected alert"
    ) {
        let actual = policy.evaluate(memory: memory, heat: heat, uptime: uptime)
        check(actual == expected, message + " at \(uptime): \(actual)")
    }

    static func thresholdsAndStartup() {
        var policy = HealthAlertPolicy()
        sample(&policy, 0)
        for time in [15.0, 30, 45, 60, 74.999] {
            sample(&policy, time, memory: .warning)
        }
        sample(&policy, 75, memory: .warning, expected: [memoryWarning], "Memory needs exactly 60 seconds")
        sample(&policy, 76, memory: .warning)
        policy.markDelivered(memoryWarning, uptime: 76)
        sample(&policy, 90, memory: .warning)

        var heat = HealthAlertPolicy()
        sample(&heat, 0, heat: .warning)
        sample(&heat, 29.999, heat: .warning)
        sample(&heat, 30, heat: .warning, expected: [heatWarning], "Heat needs exactly 30 seconds")
        heat.markDelivered(heatWarning, uptime: 30)
        sample(&heat, 45, heat: .warning)

        var critical = HealthAlertPolicy()
        sample(
            &critical, 0, memory: .critical, heat: .critical,
            expected: [memoryCritical, heatCritical], "Critical alerts on its first observation")
        critical.markDelivered(memoryCritical, uptime: 0)
        critical.markDelivered(heatCritical, uptime: 0)
        sample(&critical, 15, memory: .warning, heat: .warning)
        sample(&critical, 30, memory: .critical, heat: .critical)
    }

    static func independentConditionsAndEscalation() {
        var policy = HealthAlertPolicy()
        sample(&policy, 0, memory: .warning, heat: .warning)
        sample(&policy, 15, memory: .warning, heat: .warning)
        sample(&policy, 30, memory: .warning, heat: .warning, expected: [heatWarning])
        policy.markDelivered(heatWarning, uptime: 30)
        sample(&policy, 45, memory: .warning, heat: .warning)
        sample(&policy, 60, memory: .warning, heat: .warning, expected: [memoryWarning])
        policy.markDelivered(memoryWarning, uptime: 60)
        sample(
            &policy, 61, memory: .critical, heat: .critical,
            expected: [memoryCritical, heatCritical], "Both conditions escalate independently")
        policy.markDelivered(memoryCritical, uptime: 61)
        policy.markDelivered(heatCritical, uptime: 61)
        sample(&policy, 75, memory: .warning, heat: .warning)
        sample(&policy, 90, memory: .warning, heat: .warning)
        sample(&policy, 105, memory: .warning, heat: .warning)
        sample(&policy, 120, memory: .warning, heat: .warning)
        sample(
            &policy, 135, memory: .warning, heat: .warning,
            expected: [], "A delivered critical suppresses a later warning")

        var partial = HealthAlertPolicy()
        sample(&partial, 0, memory: .critical, heat: .critical, expected: [memoryCritical, heatCritical])
        partial.markDelivered(memoryCritical, uptime: 0)
        sample(
            &partial, 600, memory: .critical, heat: .critical,
            expected: [heatCritical], "Failure of one delivery does not repeat the successful condition")
    }

    static func recoveryAndUnknown() {
        var policy = HealthAlertPolicy()
        sample(&policy, 0, memory: .critical, expected: [memoryCritical])
        policy.markDelivered(memoryCritical, uptime: 0)
        sample(&policy, 15, memory: .normal)
        sample(&policy, 45, memory: .normal)
        sample(&policy, 74.999, memory: .normal)
        sample(
            &policy, 75, memory: .critical,
            expected: [], "Less than 60 seconds normal cannot recover an episode")
        sample(&policy, 90, memory: .normal)
        sample(&policy, 120, memory: .normal)
        sample(&policy, 150, memory: .normal)
        sample(
            &policy, 151, memory: .critical, expected: [memoryCritical], "Exactly 60 seconds normal resets the episode")
        policy.markDelivered(memoryCritical, uptime: 151)
        sample(&policy, 165, memory: .normal)
        sample(&policy, 195)
        sample(&policy, 210, memory: .normal)
        sample(&policy, 240, memory: .normal)
        sample(&policy, 269.999, memory: .normal)
        sample(
            &policy, 270, memory: .critical,
            expected: [], "Unknown interrupts recovery, even if the wall interval exceeds 60 seconds")

        var unknownWarning = HealthAlertPolicy()
        sample(&unknownWarning, 0, memory: .warning)
        sample(&unknownWarning, 30)
        sample(&unknownWarning, 45, memory: .warning)
        sample(&unknownWarning, 75, memory: .warning)
        sample(&unknownWarning, 104.999, memory: .warning)
        sample(
            &unknownWarning, 105, memory: .warning, expected: [memoryWarning], "Unknown restarts warning persistence")

        var interrupted = HealthAlertPolicy()
        sample(&interrupted, 0, heat: .warning)
        sample(&interrupted, 15, heat: .normal)
        sample(&interrupted, 30, heat: .warning)
        sample(&interrupted, 59.999, heat: .warning)
        sample(&interrupted, 60, heat: .warning, expected: [heatWarning])
    }

    static func deliveryRetry() {
        var policy = HealthAlertPolicy()
        sample(&policy, 0, memory: .critical, expected: [memoryCritical])
        sample(&policy, 15, memory: .critical)
        sample(&policy, 599.999, memory: .critical)
        sample(
            &policy, 600, memory: .critical, expected: [memoryCritical],
            "Undelivered alerts retry at exactly 600 seconds")
        sample(&policy, 601, memory: .critical)
        policy.markDelivered(memoryCritical, uptime: 601)
        sample(&policy, 1200, memory: .critical)

        var escalation = HealthAlertPolicy()
        for time in [0.0, 15, 30, 45] { sample(&escalation, time, memory: .warning) }
        sample(&escalation, 60, memory: .warning, expected: [memoryWarning])
        sample(
            &escalation, 61, memory: .critical, expected: [memoryCritical],
            "An undelivered warning can escalate immediately")
        sample(&escalation, 75, memory: .critical)
        sample(&escalation, 660.999, memory: .critical)
        sample(&escalation, 661, memory: .critical, expected: [memoryCritical])

        var warningRetry = HealthAlertPolicy()
        for time in stride(from: 0.0, through: 45.0, by: 15) {
            sample(
                &warningRetry, time, heat: .warning,
                expected: time == 30 ? [heatWarning] : [])
        }
        for time in stride(from: 60.0, through: 615.0, by: 15) {
            sample(&warningRetry, time, heat: .warning)
        }
        sample(&warningRetry, 629.999, heat: .warning)
        sample(&warningRetry, 630, heat: .warning, expected: [heatWarning])
    }

    static func clocksAndWake() {
        var gap = HealthAlertPolicy()
        sample(&gap, 0, memory: .warning)
        sample(&gap, 15, memory: .warning)
        sample(&gap, 61, memory: .warning, expected: [], "A gap over 45 seconds resets persistence")
        for time in [76.0, 91, 106, 120.999] { sample(&gap, time, memory: .warning) }
        sample(&gap, 121, memory: .warning, expected: [memoryWarning])

        var allowedGap = HealthAlertPolicy()
        sample(&allowedGap, 0, memory: .warning)
        sample(&allowedGap, 45, memory: .warning)
        sample(
            &allowedGap, 60, memory: .warning, expected: [memoryWarning],
            "A gap of exactly 45 seconds remains continuous")

        var backwards = HealthAlertPolicy()
        sample(&backwards, 100, memory: .warning)
        sample(&backwards, 130, memory: .warning)
        sample(&backwards, 110, memory: .warning)
        for time in [125.0, 140, 155, 169.999] { sample(&backwards, time, memory: .warning) }
        sample(&backwards, 170, memory: .warning, expected: [memoryWarning])

        for invalid in [Double.nan, Double.infinity, -1.0] {
            var policy = HealthAlertPolicy()
            sample(&policy, 0, heat: .warning)
            sample(&policy, invalid, heat: .critical, expected: [], "Invalid uptime cannot trigger an alert")
            sample(&policy, 15, heat: .warning)
            sample(&policy, 44.999, heat: .warning)
            sample(&policy, 45, heat: .warning, expected: [heatWarning])
        }

        var wake = HealthAlertPolicy()
        sample(&wake, 0, memory: .warning)
        sample(&wake, 30, memory: .warning)
        wake.resetAfterWake(uptime: 45)
        for time in [45.0, 60, 75, 90, 104.999] { sample(&wake, time, memory: .warning) }
        sample(&wake, 105, memory: .warning, expected: [memoryWarning])
        wake.markDelivered(memoryWarning, uptime: 105)
        wake.resetAfterWake(uptime: 1000)
        for time in [1000.0, 1030, 1060] { sample(&wake, time, memory: .warning) }
        sample(&wake, 1075, memory: .critical, expected: [memoryCritical])
        wake.markDelivered(memoryCritical, uptime: 1075)
        sample(&wake, 1090, memory: .normal)
        wake.resetAfterWake(uptime: 1120)
        sample(&wake, 1120, memory: .normal)
        sample(&wake, 1150, memory: .critical, expected: [], "Wake resets recovery but preserves suppression")

        var failedWake = HealthAlertPolicy()
        sample(&failedWake, 0, memory: .critical, expected: [memoryCritical])
        failedWake.resetAfterWake(uptime: 15)
        sample(
            &failedWake, 15, memory: .critical, expected: [memoryCritical],
            "Wake or permission recheck permits a failed delivery to retry")
        failedWake.markDelivered(memoryCritical, uptime: 15)
        failedWake.resetAfterWake(uptime: 30)
        sample(&failedWake, 30, memory: .critical, expected: [], "Wake cannot repeat an actual delivered alert")

        var retryClock = HealthAlertPolicy()
        sample(&retryClock, 100, memory: .critical, expected: [memoryCritical])
        sample(&retryClock, 130, memory: .critical)
        sample(&retryClock, 10, memory: .critical)
        sample(&retryClock, 579.999, memory: .critical)
        sample(
            &retryClock, 580, memory: .critical, expected: [memoryCritical],
            "Backward clocks preserve remaining retry time")
    }

    static func snoozeAndRestore() {
        var snooze = HealthAlertPolicy()
        snooze.snooze(until: 3600)
        check(snooze.snoozedUntil == 3600, "The UI can read the snooze deadline")
        sample(&snooze, 0, memory: .critical, heat: .critical)
        sample(&snooze, 3599.999, memory: .critical, heat: .critical)
        sample(
            &snooze, 3600, memory: .critical, heat: .critical,
            expected: [memoryCritical, heatCritical], "Critical stays snoozed until the exact expiry")
        check(snooze.snoozedUntil == nil, "Expired snooze clears")
        snooze.snooze(until: .nan)
        check(snooze.snoozedUntil == nil, "Invalid snooze is ignored")

        var warning = HealthAlertPolicy()
        warning.snooze(until: 60)
        for time in [0.0, 15, 30, 45, 59.999] { sample(&warning, time, heat: .warning) }
        sample(
            &warning, 60, heat: .warning, expected: [heatWarning], "Snoozed observations can prove warning persistence")
        warning.markDelivered(heatWarning, uptime: 60)
        warning.snooze(until: 3660)
        sample(&warning, 3660, heat: .warning)
        sample(&warning, 3690, heat: .warning, expected: [], "Snooze expiry cannot repeat a delivered episode")

        var clock = HealthAlertPolicy()
        clock.snooze(until: 200)
        sample(&clock, 100, memory: .critical)
        sample(&clock, 10, memory: .critical)
        check(clock.snoozedUntil == 110, "Backward clock preserves remaining snooze time")
        sample(&clock, 109.999, memory: .critical)
        sample(&clock, 110, memory: .critical, expected: [memoryCritical])

        var restored = HealthAlertPolicy()
        restored.restoreDelivered(condition: .memory, severity: .warning, uptime: 0)
        restored.restoreDelivered(condition: .heat, severity: .critical, uptime: 0)
        check(restored.deliveredSeverity(for: .memory) == .warning, "The controller can persist memory suppression")
        check(restored.deliveredSeverity(for: .heat) == .critical, "The controller can persist heat suppression")
        for time in [0.0, 15, 30, 45, 60] {
            sample(&restored, time, memory: .warning, heat: .critical)
        }
        sample(&restored, 61, memory: .critical, heat: .warning, expected: [memoryCritical])
        restored.markDelivered(memoryCritical, uptime: 61)
        restored.restoreDelivered(condition: .memory, severity: .warning, uptime: 62)
        sample(
            &restored, 75, memory: .critical, heat: .critical,
            expected: [], "Restoring a lower severity cannot undo critical suppression")
        sample(&restored, 90, memory: .normal, heat: .normal)
        sample(&restored, 120, memory: .normal, heat: .normal)
        sample(&restored, 150, memory: .normal, heat: .normal)
        check(restored.deliveredSeverity(for: .memory) == nil, "Recovery clears persisted memory suppression")
        check(restored.deliveredSeverity(for: .heat) == nil, "Recovery clears persisted heat suppression")
        sample(
            &restored, 151, memory: .critical, heat: .critical,
            expected: [memoryCritical, heatCritical], "Restored episodes recover normally")

        var ignored = HealthAlertPolicy()
        ignored.restoreDelivered(condition: .memory, severity: .normal, uptime: 0)
        ignored.restoreDelivered(condition: .heat, severity: .critical, uptime: .infinity)
        ignored.markDelivered(HealthAlert(condition: .memory, severity: .unknown), uptime: 0)
        sample(&ignored, 0, memory: .critical, heat: .critical, expected: [memoryCritical, heatCritical])

        let decoder = JSONDecoder()
        check(
            (try? decoder.decode(HealthSeverity.self, from: Data("2".utf8))) == .critical,
            "Severity can be restored from storage")
        check(
            (try? decoder.decode(HealthCondition.self, from: Data("\"heat\"".utf8))) == .heat,
            "Conditions round-trip in storage")
        check(HealthSeverity.unknown < .normal && HealthSeverity.warning < .critical, "Severity ordering is explicit")
    }

    static func main() {
        thresholdsAndStartup()
        independentConditionsAndEscalation()
        recoveryAndUnknown()
        deliveryRetry()
        clocksAndWake()
        snoozeAndRestore()
        print("\(count) health alert policy checks passed")
    }
}
