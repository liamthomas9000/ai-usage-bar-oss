import Combine
import Foundation
final class FakeTailscale: TailscaleBackend {
    let lock = NSLock()
    var state: TailscaleState = .connected
    var requests: [Bool] = []
    var fail = false
    var reads = 0
    func read() -> TailscaleSnapshot {
        lock.lock(); defer { lock.unlock() }; reads += 1;
        return TailscaleSnapshot(serviceID: "fixture", state: state, startUptime: state == .connected ? 10 : nil)
    }
    func readCount() -> Int { lock.lock(); defer { lock.unlock() }; return reads }
    func set(_ value: TailscaleState) { lock.lock(); state = value; lock.unlock() }
    func change(serviceID: String, connected: Bool) throws {
        lock.lock(); defer { lock.unlock() }; requests.append(connected);
        if fail { throw TailscaleControlError("Fixture refusal") }; state = connected ? .connected : .disconnected
    }
}
struct TailscaleTests {
    static func main() throws {
        var count = 0
        func check(_ value: @autoclosure () -> Bool, _ label: String) {
            guard value() else { fatalError(label) }; count += 1
        }
        func pump(_ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(2);
            while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) };
            check(condition(), "Async fixture finished")
        }
        let now = Date()
        func parsed(_ status: Int32 = 2, _ time: Any = 100.0, _ date: Date? = nil) -> TailscaleSnapshot {
            var d: [String: Any] = ["VPN": ["ConnectTime": time]]; if let date { d["LastStatusChangeTime"] = date };
            return .parse(id: "fixture", rawStatus: status, extended: d, now: now, uptime: 8000)
        }
        check(parsed().state == .connected, "Connected native status")
        check(parsed(0).state == .disconnected, "Disconnected native status")
        check(parsed(1).state == .connecting, "Connecting native status")
        check(parsed(3).state == .disconnecting, "Disconnecting native status")
        check(parsed(42).state == .unavailable, "Unknown status honest")
        check(parsed().duration(uptime: 3761) == "01:01:01", "Native active time, not app uptime")
        check(parsed().duration(uptime: 100100) == "27:46:40", "Long connection hours")
        check(parsed().duration(uptime: 50) == "--:--:--", "Counter from previous boot invalid")
        check(parsed(0).duration() == "--:--:--", "No disconnected timer")
        for invalid: Any in [Double.nan, Double.infinity, -1, 0, 9000, true, "100"] {
            check(parsed(2, invalid).startUptime == nil, "Invalid native time rejected")
        }
        let fallback = parsed(2, 0, now.addingTimeInterval(-62))
        check(fallback.duration(uptime: 8000, now: now) == "00:01:02", "Timestamp fallback")
        check(parsed(2, 0, now.addingTimeInterval(100)).connectedSince == nil, "Future timestamp rejected")
        var stale = parsed(); stale.readAt = now.addingTimeInterval(-46)
        check(
            !stale.canChange && stale.duration() == "--:--:--", "Stale readings do not allow control or running timer")
        check(!parsed(1).canChange && !parsed(3).canChange, "Transition controls disabled")
        check(!TailscaleSnapshot().canChange, "No configuration control")
        let stopped = TailscaleSnapshot.reconcile(parsed(), backendState: "Stopped")
        check(stopped.state == .disconnected, "Stopped backend overrides connected macOS")
        check(!stopped.canChange, "Mismatched control disabled")
        check(stopped.duration() == "--:--:--", "Stopped backend has no connected timer")
        check(
            TailscaleSnapshot.reconcile(parsed(0), backendState: "Running").state == .connected,
            "Running backend overrides disconnected macOS")
        check(
            TailscaleSnapshot.reconcile(parsed(), backendState: nil).state == .unavailable,
            "Missing backend is unavailable")
        check(
            TailscaleSnapshot.reconcile(parsed(), backendState: "FutureState").state == .unavailable,
            "Unknown backend is unavailable")
        check(
            TailscaleSnapshot.reconcile(parsed(), backendState: "Running").canChange,
            "Matching connected states allow control")
        let config: [String: Any] = ["Interface": ["Type": "VPN", "SubType": "io.tailscale.ipn.macsys"]]
        check(NativeTailscaleBackend.isTailscale(config), "Installed provider match")
        check(
            !NativeTailscaleBackend.isTailscale([
                "UserDefinedName": "Tailscale", "Interface": ["Type": "VPN", "SubType": "com.nordvpn.NordVPN"],
            ]), "Renamed unrelated VPN rejected")
        check(
            !NativeTailscaleBackend.isTailscale([
                "Interface": ["Type": "Ethernet", "SubType": "io.tailscale.ipn.macsys"]
            ]), "Non VPN rejected")
        let fake = FakeTailscale(), controller = SoundlessController.make(fake)
        controller.refresh(); pump { controller.snapshot.state == .connected }
        controller.setConnected(true)
        check(fake.requests.isEmpty, "Already connected no start arbitration")
        controller.setConnected(false); controller.setConnected(false)
        pump { !controller.busy && controller.snapshot.state == .disconnected }
        check(fake.requests == [false], "Duplicate clicks produce one disconnect")
        controller.setConnected(true); pump { !controller.busy && controller.snapshot.state == .connected }
        check(fake.requests == [false, true], "Reconnect uses same fake service")
        fake.fail = true; controller.setConnected(false); pump { !controller.busy && controller.error != nil }
        check(controller.snapshot.state == .connected, "Rejected change retains observed truth")
        controller.snapshot = stale; let before = fake.requests.count; controller.setConnected(false)
        check(fake.requests.count == before, "Stale request rejected before backend")
        let preview = TailscaleController(backend: fake, snapshot: parsed()); preview.start(); preview.setVisible(true);
        preview.setConnected(false)
        check(fake.requests.count == before, "Preview never changes network")
        let quiet = FakeTailscale(), observed = SoundlessController.make(quiet)
        var published = 0
        let subscription = observed.objectWillChange.sink { published += 1 }
        observed.refresh(); pump { quiet.readCount() == 1 && observed.snapshot.state == .connected }
        published = 0
        var readAt = observed.snapshot.readAt
        observed.refresh(); pump { observed.snapshot.readAt > readAt }
        check(published == 0, "Unchanged reading renews its time without a redraw")
        check(observed.snapshot.fresh && observed.snapshot.canChange, "Renewed reading keeps control available")
        quiet.set(.disconnected); readAt = observed.snapshot.readAt
        observed.refresh(); pump { observed.snapshot.readAt > readAt }
        check(published == 1 && observed.snapshot.state == .disconnected, "Changed reading redraws once")
        var aged = observed.snapshot; aged.readAt = Date().addingTimeInterval(-50); observed.snapshot = aged
        published = 0; readAt = aged.readAt
        observed.refresh(); pump { observed.snapshot.readAt > readAt }
        check(published == 1 && observed.snapshot.fresh, "Fresh reading after a stale one redraws")
        observed.setVisible(true); pump { quiet.readCount() == 5 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let settled = quiet.readCount()
        observed.setVisible(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        check(quiet.readCount() == settled, "Repeated visibility calls start no extra read")
        observed.setVisible(false); subscription.cancel()
        print("\(count) Tailscale checks passed. All connection mutations used an injected fixture.")
    }
}
// Named factory makes the test's mutation boundary explicit.
enum SoundlessController {
    static func make(_ backend: FakeTailscale) -> TailscaleController { TailscaleController(backend: backend) }
}
