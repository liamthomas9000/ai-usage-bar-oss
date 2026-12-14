import AppKit

// Run the launch path with separate gates on settings and saved history.
// Exercise the timer and the last observation on graceful shutdown.
struct ClipboardStartupTests {
    static func run(historyFirst: Bool) throws -> Bool {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.json")
        let prior = ClipboardStore(pasteboard: board, storage: url)
        board.clearContents()
        board.setString("older", forType: .string)
        prior.poll(source: "test")
        prior.stop()

        let history = DispatchQueue(label: "test.history")
        history.suspend()
        let store = ClipboardStore(pasteboard: board, storage: url, loadQueue: history)
        let config = DispatchSemaphore(value: 0)
        var ready = false
        AppDelegate.beginLaunch(
            clipboard: store,
            load: {
                config.wait()
                return (MenubarConfig(), [:])
            }
        ) { _, _ in ready = true }
        func waitFor(_ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(3)
            while !condition() && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return condition()
        }
        board.clearContents()
        board.setString("first", forType: .string)
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        let captured = !ready && store.entries.map(\.title) == ["first"]
        board.clearContents()
        board.setString("second", forType: .string)
        let expected = ["second", "first", "older"]
        let intermediate: Bool
        if historyFirst {
            history.resume()
            intermediate = waitFor { store.entries.map(\.title) == expected } && !ready
            config.signal()
        } else {
            config.signal()
            intermediate = waitFor { ready && store.entries.map(\.title) == ["second", "first"] }
            history.resume()
        }
        let published = waitFor { ready && store.entries.map(\.title) == expected }
        store.stop()
        let restarted = ClipboardStore(pasteboard: board, storage: url)
        restarted.flush()
        print(
            "historyFirst=\(historyFirst) early=\(captured) published=\(store.entries.map(\.title)) restart=\(restarted.entries.map(\.title))"
        )
        return captured && intermediate && published && restarted.entries.map(\.title) == expected
    }

    static func immediateRestart() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.json")
        func copy(_ text: String) {
            board.clearContents()
            board.setString(text, forType: .string)
        }

        copy("preexisting")
        let history = DispatchQueue(label: "test.suspended-history")
        history.suspend()
        let store = ClipboardStore(pasteboard: board, storage: url, loadQueue: history)
        let config = DispatchSemaphore(value: 0)
        defer { config.signal() }
        var ready = false
        AppDelegate.beginLaunch(
            clipboard: store,
            load: {
                config.wait()
                return (MenubarConfig(), [:])
            }
        ) { _, _ in ready = true }
        copy("first")
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        precondition(store.entries.map(\.title) == ["first"])
        copy("second")
        // No run loop turn between the copy and quit. Restore finishes during stop.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { history.resume() }
        store.stop()

        let restarted = ClipboardStore(pasteboard: board, storage: url)
        restarted.start()
        restarted.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        precondition(!ready && board.string(forType: .string) == "second")
        let titles = restarted.entries.map(\.title)
        precondition(titles == ["second", "first"], "Immediate restart restored \(titles)")
        restarted.stop()
    }

    static func stopRespectsPrivacy() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let paused = ClipboardStore(pasteboard: board, storage: nil)
        paused.paused = true
        board.clearContents()
        board.setString("during pause", forType: .string)
        paused.paused = false
        paused.poll(source: "test")
        precondition(paused.entries.isEmpty)
        for scenario in ["baseline", "paused", "concealed", "never started"] {
            board.clearContents()
            board.setString("existing", forType: .string)
            let store = ClipboardStore(pasteboard: board, storage: nil)
            if scenario != "never started" { store.start() }
            store.paused = scenario == "paused"
            if scenario != "baseline" {
                board.clearContents()
                board.setString("private", forType: .string)
                if scenario == "concealed" {
                    board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
                }
            }
            store.stop()
            board.clearContents()
            board.setString("after stop", forType: .string)
            store.stop()
            precondition(store.entries.isEmpty, "Unexpected capture for \(scenario)")
        }
    }

    static func main() throws {
        let historyFirst = try run(historyFirst: true)
        let configFirst = try run(historyFirst: false)
        if !historyFirst || !configFirst { exit(1) }
        stopRespectsPrivacy()
        try immediateRestart()
        print("Clipboard startup, both release orders, private exclusions and immediate restart passed")
    }
}
