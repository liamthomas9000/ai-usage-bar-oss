import Foundation

struct HealthEpisodePersistenceTests {
    static var count = 0
    static let boot = "00000000-0000-0000-0000-000000000001"
    static let otherBoot = "00000000-0000-0000-0000-000000000002"
    static let date = Date(timeIntervalSinceReferenceDate: 1_000_000)
    static let levels: [HealthCondition: HealthSeverity] = [.memory: .warning, .heat: .critical]

    static func check(_ value: @autoclosure () -> Bool, _ message: String) {
        count += 1
        precondition(value(), message)
    }
    static func encoded(
        _ levels: [HealthCondition: HealthSeverity] = levels,
        at: Date = date, uptime: TimeInterval = 1000
    ) -> Data {
        HealthEpisodePersistence.encode(
            delivered: levels, bootIdentifier: boot,
            observedAt: at, uptime: uptime)!
    }
    static func restore(
        _ data: Data?, wallAge: TimeInterval = 10,
        monotonicAge: TimeInterval = 10, currentBoot: String? = boot
    )
        -> [HealthCondition: HealthSeverity]
    {
        HealthEpisodePersistence.restore(
            from: data, bootIdentifier: currentBoot,
            now: date.addingTimeInterval(wallAge), uptime: 1000 + monotonicAge)
    }

    static func recentSameBoot() {
        let data = encoded()
        for age in [0.0, 0.001, 15, 30, 44.999, 45] {
            check(
                restore(data, wallAge: age, monotonicAge: age) == levels,
                "Same-boot restart restores only recent episodes")
        }
        check(restore(data, currentBoot: boot.lowercased()) == levels, "UUID case is immaterial")
        check(restore(data, wallAge: 10, monotonicAge: 12) == levels, "Small clock jitter is allowed")
        check(restore(data, wallAge: 12, monotonicAge: 10) == levels, "Jitter is symmetric")
    }

    static func staleAndUnknownRecords() {
        let data = encoded()
        for age in [45.001, 46, 300, 86_400, 604_800] {
            check(
                restore(data, wallAge: age, monotonicAge: age).isEmpty,
                "Past observation continuity cannot suppress a new alert")
        }
        check(restore(data, currentBoot: otherBoot).isEmpty, "A reboot invalidates the episode")
        check(restore(data, currentBoot: nil).isEmpty, "Unknown current boot is conservative")
        check(restore(data, currentBoot: "").isEmpty, "Empty current boot is invalid")
        check(restore(data, currentBoot: "not-a-uuid").isEmpty, "Invalid current boot is invalid")
        check(restore(nil).isEmpty, "No record is a new episode")
        check(restore(Data("garbage".utf8)).isEmpty, "Corrupt record is a new episode")
        check(restore(Data()).isEmpty, "Empty record is a new episode")
        let unsupported = HealthEpisodePersistence.Record(
            version: 2, bootIdentifier: boot,
            observedAt: date, uptime: 1000, delivered: ["memory": 2])
        check(restore(try! PropertyListEncoder().encode(unsupported)).isEmpty, "Unknown schema is rejected")
        let noBoot = HealthEpisodePersistence.Record(
            version: 1, bootIdentifier: "",
            observedAt: date, uptime: 1000, delivered: ["memory": 2])
        check(restore(try! PropertyListEncoder().encode(noBoot)).isEmpty, "Unknown saved boot is rejected")
    }

    static func clocks() {
        let data = encoded()
        for (wallAge, uptimeAge) in [
            (-0.001, 10.0), (10, -0.001), (-5, -5),
            (13, 10), (10, 13), (0, 45), (45, 0), (10, 45.001), (45.001, 10),
        ] {
            check(
                restore(data, wallAge: wallAge, monotonicAge: uptimeAge).isEmpty,
                "Backward, stale or inconsistent clocks reject restoration")
        }
        for uptime in [-1.0, Double.nan, Double.infinity, -Double.infinity] {
            check(
                HealthEpisodePersistence.restore(
                    from: data, bootIdentifier: boot,
                    now: date, uptime: uptime
                ).isEmpty, "Invalid current uptime is rejected")
            check(
                HealthEpisodePersistence.encode(
                    delivered: levels, bootIdentifier: boot,
                    observedAt: date, uptime: uptime) == nil, "Invalid saved uptime is rejected")
        }
        check(
            HealthEpisodePersistence.encode(
                delivered: levels, bootIdentifier: boot,
                observedAt: Date(timeIntervalSinceReferenceDate: .infinity), uptime: 1000) == nil,
            "Invalid observation date is rejected")
    }

    static func levelsAndPolicy() {
        check(
            HealthEpisodePersistence.encode(
                delivered: [:], bootIdentifier: boot,
                observedAt: date, uptime: 1000) == nil, "No episode removes its persistence")
        check(
            HealthEpisodePersistence.encode(
                delivered: [.memory: .normal, .heat: .unknown],
                bootIdentifier: boot, observedAt: date, uptime: 1000) == nil,
            "Normal and unknown cannot be restored as deliveries")
        check(
            HealthEpisodePersistence.encode(
                delivered: levels, bootIdentifier: nil,
                observedAt: date, uptime: 1000) == nil, "Unknown boot cannot create a record")
        let mixed = HealthEpisodePersistence.Record(
            version: 1, bootIdentifier: boot,
            observedAt: date, uptime: 1000,
            delivered: ["memory": 2, "heat": 42, "other": 1])
        check(
            restore(try! PropertyListEncoder().encode(mixed)) == [.memory: .critical],
            "Invalid conditions and severity levels are excluded")
        for (age, bootID, expected) in [(10.0, boot, false), (46, boot, true), (10, otherBoot, true)] {
            var policy = HealthAlertPolicy()
            for (condition, severity) in restore(
                encoded([.memory: .critical]), wallAge: age,
                monotonicAge: age, currentBoot: bootID)
            {
                policy.restoreDelivered(condition: condition, severity: severity, uptime: 1000 + age)
            }
            let alerts = policy.evaluate(memory: .critical, heat: .normal, uptime: 1000 + age)
            check(
                alerts.contains(HealthAlert(condition: .memory, severity: .critical)) == expected,
                "A quick restart suppresses duplicates; old or rebooted warnings alert immediately")
        }
        let record = try! PropertyListDecoder().decode(HealthEpisodePersistence.Record.self, from: encoded())
        check(Set(record.delivered.keys) == Set(["memory", "heat"]), "Only health conditions persist")
        let nativeBoot = HealthEpisodePersistence.currentBootIdentifier()
        check(nativeBoot.flatMap { UUID(uuidString: $0) } != nil, "Native boot UUID is readable")
    }

    static func main() {
        recentSameBoot(); staleAndUnknownRecords(); clocks(); levelsAndPolicy()
        print("Health episode persistence checks passed: \(count)")
    }
}
