import Foundation

enum SystemSection: String, CaseIterable, Identifiable {
    case overview, cpu, memory, storage, network
    var id: String { rawValue }
    var title: String { rawValue == "cpu" ? "CPU" : rawValue.capitalized }
}

struct SystemTrendSample {
    let time: TimeInterval
    let value: Double?
}

struct SystemTrendVertex {
    let x: Double
    let y: Double
    let startsSegment: Bool
}

struct SystemTrendStatistics: Equatable {
    let average: Double
    let peak: Double
}

enum SystemDashboardPresentation {
    static func statistics(_ values: [Double?], maximum: Double? = nil) -> SystemTrendStatistics? {
        if let maximum, !maximum.isFinite || maximum <= 0 { return nil }
        let valid = values.compactMap { value -> Double? in
            guard let value, value.isFinite, value >= 0,
                maximum.map({ value <= $0 }) ?? true
            else { return nil }
            return value
        }
        guard !valid.isEmpty, let peak = valid.max() else { return nil }
        let average = valid.reduce(0) { $0 + $1 / Double(valid.count) }
        guard average.isFinite else { return nil }
        return SystemTrendStatistics(average: average, peak: peak)
    }

    // Unknown values break a line. Invalid or non-increasing clocks invalidate
    // the series, so a reset can never become a convincing continuous graph.
    static func vertices(_ samples: [SystemTrendSample], maximum: Double? = nil) -> [SystemTrendVertex] {
        guard samples.count > 1,
            samples.allSatisfy({ $0.time.isFinite && $0.time >= 0 }),
            zip(samples, samples.dropFirst()).allSatisfy({ $0.time < $1.time }),
            let first = samples.first?.time, let last = samples.last?.time,
            let summary = statistics(samples.map(\.value), maximum: maximum)
        else { return [] }
        let ceiling = maximum ?? max(1, summary.peak)
        guard ceiling.isFinite, ceiling > 0 else { return [] }
        var starts = true
        return samples.compactMap { sample in
            guard let value = sample.value, value.isFinite, value >= 0, value <= ceiling else {
                starts = true
                return nil
            }
            let result = SystemTrendVertex(
                x: (sample.time - first) / (last - first),
                y: 1 - value / ceiling, startsSegment: starts)
            starts = false
            return result
        }
    }

    static func memoryFractions(
        app: UInt64?, wired: UInt64?, compressed: UInt64?,
        used: UInt64?, total: UInt64?
    ) -> [Double]? {
        guard let app, let wired, let compressed, let used, let total,
            total > 0, used <= total
        else { return nil }
        let (partial, overflowA) = app.addingReportingOverflow(wired)
        let (sum, overflowB) = partial.addingReportingOverflow(compressed)
        guard !overflowA, !overflowB, sum == used else { return nil }
        return [app, wired, compressed].map { Double($0) / Double(total) }
    }

    static func processSampleFresh(readAt: Date?, now: Date) -> Bool {
        guard let readAt else { return false }
        let age = now.timeIntervalSince(readAt)
        return age.isFinite && age >= 0 && age <= 45
    }
}
