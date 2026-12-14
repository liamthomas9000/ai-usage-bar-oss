import Foundation

struct SystemDashboardPresentationTests {
    static var checks = 0
    static func check(_ value: Bool, _ message: String) {
        checks += 1
        precondition(value, message)
    }
    static func main() {
        let summary = SystemDashboardPresentation.statistics([0, 50, 100, nil, .nan, -1, 101], maximum: 100)
        check(summary?.average == 50 && summary?.peak == 100, "CPU summary excludes invalid values and includes zero")
        check(SystemDashboardPresentation.statistics([nil, .nan, -1], maximum: 100) == nil, "Unknown is not zero")
        check(SystemDashboardPresentation.statistics([0, 0])?.peak == 0, "Idle network is valid")
        check(
            SystemDashboardPresentation.statistics([10, .infinity, 30])?.average == 20,
            "Infinite network value is rejected")
        check(SystemDashboardPresentation.statistics([10], maximum: -1) == nil, "Invalid ceiling is rejected")
        let samples = [
            SystemTrendSample(time: 0, value: 0), .init(time: 2, value: 50),
            .init(time: 5, value: nil), .init(time: 10, value: 100),
        ]
        let vertices = SystemDashboardPresentation.vertices(samples, maximum: 100)
        check(vertices.count == 3, "Unknown graph point omitted")
        check(vertices.first?.x == 0 && vertices.first?.y == 1, "Valid zero on baseline")
        check(vertices[1].x == 0.2 && vertices[1].y == 0.5, "Graph uses elapsed time")
        check(vertices.last?.x == 1 && vertices.last?.y == 0, "Full-scale graph endpoint")
        check(
            vertices[0].startsSegment && !vertices[1].startsSegment && vertices[2].startsSegment, "Unknown breaks line")
        check(
            SystemDashboardPresentation.vertices([.init(time: 2, value: 2), .init(time: 1, value: 3)]).isEmpty,
            "Backwards clock cannot draw")
        check(
            SystemDashboardPresentation.vertices([.init(time: 2, value: 2), .init(time: 2, value: 3)]).isEmpty,
            "Repeated timestamp cannot draw")
        check(
            SystemDashboardPresentation.vertices([.init(time: .nan, value: 2), .init(time: 2, value: 3)]).isEmpty,
            "Invalid timestamp cannot draw")
        let zero = SystemDashboardPresentation.vertices([.init(time: 0, value: 0), .init(time: 1, value: 0)])
        check(zero.count == 2 && zero.allSatisfy { $0.y == 1 }, "Zero throughput does not divide by zero")
        let rates = SystemDashboardPresentation.vertices([.init(time: 0, value: 100), .init(time: 1, value: 200)])
        check(rates.first?.y == 0.5 && rates.last?.y == 0, "Network auto-scales to valid peak")
        let components = SystemDashboardPresentation.memoryFractions(
            app: 4, wired: 2, compressed: 1, used: 7, total: 10)
        check(components == [0.4, 0.2, 0.1], "Memory segments use physical capacity")
        check(
            SystemDashboardPresentation.memoryFractions(app: 4, wired: 2, compressed: 1, used: 8, total: 10) == nil,
            "Inconsistent memory is unknown")
        check(
            SystemDashboardPresentation.memoryFractions(app: .max, wired: 1, compressed: 0, used: .max, total: .max)
                == nil, "Overflow rejected")
        check(
            SystemDashboardPresentation.memoryFractions(app: nil, wired: 2, compressed: 1, used: 7, total: 10) == nil,
            "Partial components are unknown")
        check(
            SystemDashboardPresentation.memoryFractions(app: 0, wired: 0, compressed: 0, used: 0, total: 10) == [
                0, 0, 0,
            ], "Zero memory remains a valid reading")
        let now = Date(timeIntervalSince1970: 100)
        check(SystemDashboardPresentation.processSampleFresh(readAt: now, now: now), "Current app sample is fresh")
        check(
            SystemDashboardPresentation.processSampleFresh(readAt: now.addingTimeInterval(-45), now: now),
            "Freshness boundary inclusive")
        check(
            !SystemDashboardPresentation.processSampleFresh(readAt: now.addingTimeInterval(-46), now: now),
            "Old process rankings are not current")
        check(
            !SystemDashboardPresentation.processSampleFresh(readAt: now.addingTimeInterval(1), now: now),
            "Future process timestamp is unknown")
        check(
            !SystemDashboardPresentation.processSampleFresh(readAt: nil, now: now), "Missing process sample is unknown")
        print("System dashboard presentation: \(checks) checks passed")
    }
}
