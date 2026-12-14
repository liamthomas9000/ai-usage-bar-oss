import AppKit

struct SystemStatusText: Equatable {
    let compactTitle: String
    let cpuDescription: String
    let memoryDescription: String
}

enum SystemStatusPresentation {
    /// The whole-number CPU percent the status item shows, or nil for "--".
    static func cpuLabel(_ cpuPercent: Double?, fresh: Bool) -> Int? {
        guard fresh, let value = cpuPercent, value.isFinite, (0...100).contains(value) else { return nil }
        return Int(value.rounded())
    }

    private static let posix = Locale(identifier: "en_US_POSIX")

    static func text(
        cpuPercent: Double?, cpuFresh: Bool, usedMemoryBytes: UInt64?,
        totalMemoryBytes: UInt64?, memoryFresh: Bool
    ) -> SystemStatusText {
        let cpu = cpuLabel(cpuPercent, fresh: cpuFresh)
        var memory: String?
        var memoryDescription = "RAM reading unavailable or out of date"
        if memoryFresh, let used = usedMemoryBytes, let total = totalMemoryBytes,
            total > 0, used <= total
        {
            let usedGiB = Double(used) / 1_073_741_824
            let totalGiB = Double(total) / 1_073_741_824
            memory = String(format: usedGiB < 10 ? "%.1fG" : "%.0fG", locale: posix, usedGiB)
            memoryDescription = String(format: "RAM %.1f GiB of %.1f GiB used", locale: posix, usedGiB, totalGiB)
        }
        return SystemStatusText(
            compactTitle: "\(cpu.map { "\($0)%" } ?? "--") · \(memory ?? "--")",
            cpuDescription: cpu.map { "CPU \($0)% of total capacity (whole Mac, 0 to 100%)" }
                ?? "CPU reading unavailable or out of date",
            memoryDescription: memoryDescription)
    }
}

struct SystemStatusLayoutKey: Equatable {
    let memoryBytes: UInt64
    let fontName: String
    let pointSize: CGFloat
}

enum SystemStatusLayout {
    static func reservedWidth(totalMemoryBytes: UInt64, font: NSFont) -> CGFloat {
        // Below ten GiB the label retains a decimal, so 9.999 GiB formats as
        // "10.0G", wider than a typical host-capacity label such as "36G".
        let decimalEdge = UInt64(9.999 * 1_073_741_824)
        let memoryCandidates: [UInt64?] = [nil, 0, min(totalMemoryBytes, decimalEdge), totalMemoryBytes]
        let titleWidth =
            ([nil, 0.0, 100.0] as [Double?]).flatMap { cpu in
                memoryCandidates.map { used in
                    let title = SystemStatusPresentation.text(
                        cpuPercent: cpu, cpuFresh: cpu != nil,
                        usedMemoryBytes: used, totalMemoryBytes: totalMemoryBytes, memoryFresh: used != nil
                    ).compactTitle
                    return (title as NSString).size(withAttributes: [.font: font]).width
                }
            }.max() ?? 0
        return ceil(20 + 6 + titleWidth + 16)  // Icon, image/title gap and side padding.
    }
}

struct BatteryStatusImageKey: Equatable {
    let text: String
    let percent: Int?
    let charging: Bool
    let charged: Bool
    let appearance: String
}

struct SystemStatusImageKey: Equatable {
    let severity: Int
    let appearance: String
}

/// A single main-thread presentation value. Replacing a key releases its old
/// image; unchanged callbacks do not redraw or allocate another status image.
final class StatusPresentationCache<Key: Equatable, Value> {
    private var cached: (key: Key, value: Value)?

    func value(for key: Key, create: () -> Value) -> Value {
        if let cached, cached.key == key { return cached.value }
        let value = create()
        cached = (key, value)
        return value
    }
}
