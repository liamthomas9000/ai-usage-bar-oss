import AppKit
import Combine
import Foundation

private final class ClipboardFixture {
    let pasteboard = NSPasteboard.withUniqueName()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "aiusage-clipboard-performance-" + UUID().uuidString)
    let now = Date()
    var storage: URL { directory.appendingPathComponent("history.json") }
    lazy var store = ClipboardStore(pasteboard: pasteboard, storage: storage, retention: 60, maxItems: 200)

    deinit {
        store.stop()
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: directory)
    }

    func put(_ text: String, at date: Date? = nil) {
        _ = store
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        store.poll(source: "synthetic.performance.test", now: date ?? now)
    }

    func putImage(_ data: Data, type: NSPasteboard.PasteboardType = .png) -> ClipEntry {
        _ = store
        pasteboard.clearContents()
        pasteboard.setData(data, forType: type)
        store.poll(source: "synthetic.performance.test", now: now)
        return store.entries[0]
    }

    func markStorage() throws -> Date {
        store.flush()
        let stamp = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: storage.path)
        return try modificationDate()
    }

    func modificationDate() throws -> Date {
        store.flush()
        return try FileManager.default.attributesOfItem(atPath: storage.path)[.modificationDate] as! Date
    }
}

private final class WeakThumbnail {
    weak var image: NSImage?
    init(_ image: NSImage?) { self.image = image }
}

struct ClipboardPerformanceTests {
    static var checks = 0
    static var failures = 0

    static func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        checks += 1
        if condition() { print("PASS: \(name)") } else { failures += 1; print("FAIL: \(name)") }
    }

    static func imageData(width: Int = 16, height: Int = 8, type: NSBitmapImageRep.FileType = .png) -> Data {
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32)!
        bitmap.bitmapData!.initialize(repeating: 0xFF, count: bitmap.bytesPerRow * height)
        return bitmap.representation(using: type, properties: [:])!
    }

    static func imageEntry(_ data: Data, id: UUID = UUID(), type: NSPasteboard.PasteboardType = .png) -> ClipEntry {
        ClipEntry(
            id: id, copiedAt: Date(), kind: .images, title: "Synthetic image", source: "synthetic.performance.test",
            payloads: [ClipPayload(type: type.rawValue, data: data)])
    }

    static func idlePollAndPruneAreSilent() throws {
        // A published removeAll with no removals invalidates the visible panel.
        let fixture = ClipboardFixture()
        fixture.put("Synthetic retained text")
        let stamp = try fixture.markStorage()
        var publications = 0
        let subscription = fixture.store.$entries.dropFirst().sink { _ in publications += 1 }
        for _ in 0..<100 {
            fixture.store.poll(source: "synthetic.performance.test", now: fixture.now)
            fixture.store.prune(now: fixture.now)
        }
        check(publications == 0, "Unchanged populated poll/prune publishes no entries")
        let modificationDate = try fixture.modificationDate()
        check(modificationDate == stamp, "Unchanged poll/prune does not rewrite history")
        check(fixture.store.entries.count == 1, "Idle pruning retains unexpired content")
        withExtendedLifetime(subscription) {}

        fixture.store.clear()
        publications = 0
        fixture.store.poll(source: "synthetic.performance.test", now: fixture.now)
        fixture.store.prune(now: fixture.now)
        check(publications == 0, "Unchanged empty poll/prune publishes no entries")
    }

    static func loadedHistoryIsQuiet() throws {
        // Re-encoding an already valid history wastes IO at every launch.
        let fixture = ClipboardFixture()
        fixture.put("Synthetic persisted text")
        let stamp = try fixture.markStorage()
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.storage.path)
        let loaded = ClipboardStore(pasteboard: fixture.pasteboard, storage: fixture.storage, retention: 60)
        loaded.flush()
        check(loaded.entries.count == 1, "Valid stored history reloads")
        let modificationDate = try fixture.modificationDate()
        check(modificationDate == stamp, "Reloading valid history does not rewrite it")
        let permissions =
            try FileManager.default.attributesOfItem(atPath: fixture.storage.path)[.posixPermissions] as? NSNumber
        check(permissions?.intValue == 0o600, "Reload still tightens history permissions")
        var publications = 0
        let subscription = loaded.$entries.dropFirst().sink { _ in publications += 1 }
        loaded.poll(source: "synthetic.performance.test", now: fixture.now)
        loaded.prune(now: fixture.now)
        check(publications == 0, "Loaded history remains silent on unchanged poll/prune")
        withExtendedLifetime(subscription) {}
    }

    static func mutationsStillPublishAndPersist() throws {
        // A blanket suppression of publication/persistence would hide real changes.
        let fixture = ClipboardFixture()
        var publications = 0
        let subscription = fixture.store.$entries.dropFirst().sink { _ in publications += 1 }
        fixture.put("First synthetic copy")
        check(publications > 0 && fixture.store.entries.count == 1, "New copy publishes captured content")
        fixture.store.flush()
        var saved = try JSONDecoder().decode([ClipEntry].self, from: Data(contentsOf: fixture.storage))
        check(saved.count == 1 && saved[0].searchableText == "First synthetic copy", "New copy persists exact content")
        publications = 0
        let stamp = try fixture.markStorage()
        fixture.store.prune(now: fixture.now.addingTimeInterval(61))
        check(publications == 1 && fixture.store.entries.isEmpty, "Expiry publishes the removal once")
        fixture.store.flush()
        saved = try JSONDecoder().decode([ClipEntry].self, from: Data(contentsOf: fixture.storage))
        let modificationDate = try fixture.modificationDate()
        check(saved.isEmpty && modificationDate != stamp, "Expiry persists the removal")
        publications = 0
        let emptyStamp = try fixture.markStorage()
        fixture.store.prune(now: fixture.now.addingTimeInterval(62))
        check(publications == 0, "Repeated expiry is silent")
        let emptyModificationDate = try fixture.modificationDate()
        check(emptyModificationDate == emptyStamp, "Repeated expiry does not rewrite history")
        fixture.put("Second synthetic copy")
        let id = fixture.store.entries[0].id
        publications = 0
        fixture.store.delete(id)
        fixture.store.flush()
        saved = try JSONDecoder().decode([ClipEntry].self, from: Data(contentsOf: fixture.storage))
        check(publications == 1 && saved.isEmpty, "Deleting an existing entry publishes and persists")
        publications = 0
        let deletionStamp = try fixture.markStorage()
        fixture.store.delete(id)
        let deletedModificationDate = try fixture.modificationDate()
        check(
            publications == 0 && deletedModificationDate == deletionStamp,
            "Deleting an absent entry is silent and does not rewrite")
        fixture.put("Third synthetic copy")
        publications = 0
        fixture.store.clear()
        fixture.store.flush()
        saved = try JSONDecoder().decode([ClipEntry].self, from: Data(contentsOf: fixture.storage))
        check(publications == 1 && saved.isEmpty, "Clear publishes and persists removed content")
        check(
            fixture.pasteboard.string(forType: .string) == "Third synthetic copy",
            "Clear preserves the current synthetic pasteboard")
        publications = 0
        let clearStamp = try fixture.markStorage()
        fixture.store.clear()
        let clearedModificationDate = try fixture.modificationDate()
        check(
            publications == 0 && clearedModificationDate == clearStamp,
            "Clearing an empty history is silent and does not rewrite")
        withExtendedLifetime(subscription) {}
    }

    static func thumbnailIdentityAndPayloadValidation() {
        // Rebuilding an NSImage for an unchanged entry repeats ImageIO decoding.
        let fixture = ClipboardFixture()
        let png = imageEntry(imageData(width: 512, height: 256))
        let first = fixture.store.thumbnail(for: png)
        let second = fixture.store.thumbnail(for: png)
        check(first != nil && first === second, "Repeated PNG thumbnail requests reuse the NSImage instance")
        check(first?.size == NSSize(width: 256, height: 128), "PNG thumbnails keep their 256-pixel bound")
        let tiff = imageEntry(imageData(type: .tiff), type: .tiff)
        let tiffFirst = fixture.store.thumbnail(for: tiff)
        check(
            tiffFirst != nil && tiffFirst === fixture.store.thumbnail(for: tiff),
            "Repeated TIFF thumbnail requests reuse the NSImage instance")
        let changed = imageEntry(imageData(width: 32, height: 24), id: png.id)
        let changedImage = fixture.store.thumbnail(for: changed)
        check(
            changedImage != nil && changedImage !== first && changedImage?.size == NSSize(width: 32, height: 24),
            "Reused IDs decode their changed immutable payload")
        check(changedImage === fixture.store.thumbnail(for: changed), "Changed payload is subsequently reused")
        let corrupt = imageEntry(Data("synthetic invalid image".utf8), id: png.id)
        check(fixture.store.thumbnail(for: corrupt) == nil, "A corrupt reused ID never returns its old thumbnail")
        check(
            (0..<50).allSatisfy { _ in fixture.store.thumbnail(for: corrupt) == nil },
            "Repeated corrupt image requests return nil safely")
        let restored = fixture.store.thumbnail(for: changed)
        check(
            restored != nil && restored === fixture.store.thumbnail(for: changed),
            "A valid payload replaces a prior failed decode")
    }

    static func thumbnailCacheIsBounded() {
        // Retaining every decoded object would grow memory with history churn.
        let fixture = ClipboardFixture()
        let data = imageData()
        var images: [WeakThumbnail] = []
        for _ in 0..<256 {
            autoreleasepool { images.append(WeakThumbnail(fixture.store.thumbnail(for: imageEntry(data)))) }
        }
        check(images.last?.image != nil, "Cache retains a recent thumbnail between renders")
        check(images.filter { $0.image == nil }.count > 0, "Cache releases older thumbnails as entries accumulate")
    }

    static func thumbnailCleanup() {
        // Removed entries must not retain decoded image memory until cache pressure.
        for action in ["delete", "clear", "prune", "deduplicate"] {
            let fixture = ClipboardFixture()
            let data = imageData()
            let entry = fixture.putImage(data)
            var reference: WeakThumbnail!
            autoreleasepool { reference = WeakThumbnail(fixture.store.thumbnail(for: entry)) }
            check(reference.image != nil, "\(action): cached thumbnail is retained before removal")
            autoreleasepool {
                switch action {
                case "delete": fixture.store.delete(entry.id)
                case "clear": fixture.store.clear()
                case "prune": fixture.store.prune(now: fixture.now.addingTimeInterval(61))
                default: _ = fixture.putImage(data)
                }
            }
            check(reference.image == nil, "\(action): removed thumbnail memory is released")
        }
    }

    static func coalescesPendingWrites() {
        let writer = ClipboardWriter()
        let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        var saved: [Int] = []
        var onMain = false
        writer.submit {
            onMain = Thread.isMainThread
            started.signal()
            resume.wait()
            saved.append(0)
        }
        check(started.wait(timeout: .now() + 2) == .success, "Writer starts independently of the UI")
        for i in 1...100 { writer.submit { saved.append(i) } }
        resume.signal()
        writer.flush()
        check(!onMain && saved == [0, 100], "One active and one latest save for 101 submissions")
    }

    static func burstThenClear() throws {
        let fixture = ClipboardFixture()
        for i in 0..<80 { fixture.put("Synthetic copy \(i)") }
        fixture.store.clear()
        fixture.put("Retained after clear")
        fixture.store.stop()
        let restored = ClipboardStore(pasteboard: fixture.pasteboard, storage: fixture.storage)
        restored.flush()
        check(
            restored.entries.map(\.title) == ["Retained after clear"],
            "Only post-clear items survive a burst and restart")
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.directory.path)
        check((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700, "Private history folder")
    }

    static func pendingRestore() throws {
        let fixture = ClipboardFixture()
        fixture.put("older")
        fixture.put("duplicate")
        fixture.store.flush()
        let queue = DispatchQueue(label: "test.restore")
        queue.suspend()
        let store = ClipboardStore(pasteboard: fixture.pasteboard, storage: fixture.storage, loadQueue: queue)
        func put(_ text: String) {
            fixture.pasteboard.clearContents()
            fixture.pasteboard.setString(text, forType: .string)
            store.poll(source: "test")
        }
        check(store.entries.isEmpty, "Construction returns while the disk queue is blocked")
        put("duplicate")
        store.delete(store.entries[0].id)
        put("new")
        let prior = try JSONDecoder().decode([ClipEntry].self, from: Data(contentsOf: fixture.storage))
        check(prior.count == 2, "Early captures cannot overwrite unloaded history")
        var mainPublication = false
        let subscription = store.$entries.dropFirst().sink { _ in mainPublication = Thread.isMainThread }
        queue.resume()
        let end = Date().addingTimeInterval(3)
        while !mainPublication && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        check(mainPublication, "Background load publishes automatically on main")
        store.flush()
        check(store.entries.map(\.title) == ["new", "older"], "Merge keeps early copy and deletion")
        withExtendedLifetime(subscription) {}

        queue.suspend()
        let clearing = ClipboardStore(pasteboard: fixture.pasteboard, storage: fixture.storage, loadQueue: queue)
        clearing.clear()
        queue.resume()
        clearing.flush()
        queue.sync {}
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        let saved = try JSONDecoder().decode([ClipEntry].self, from: Data(contentsOf: fixture.storage))
        check(saved.isEmpty && clearing.entries.isEmpty, "Clear during load wins even before publication")
        fixture.put("persisted")
        fixture.store.flush()
        let quitting = ClipboardStore(pasteboard: fixture.pasteboard, storage: fixture.storage)
        fixture.pasteboard.clearContents()
        fixture.pasteboard.setString("early", forType: .string)
        quitting.poll(source: "test")
        quitting.stop()
        let final = try JSONDecoder().decode([ClipEntry].self, from: Data(contentsOf: fixture.storage))
        check(
            final.map(\.title) == ["early", "persisted", "duplicate", "older"],
            "Immediate exit drains restore and merged save")
    }

    static func asynchronousPreviews() {
        let fixture = ClipboardFixture()
        let entry = fixture.putImage(imageData())
        var finished = false
        Task { @MainActor in
            let image = await fixture.store.loadThumbnail(for: entry)
            let repeated = await fixture.store.loadThumbnail(for: entry)
            check(image != nil && image === repeated, "Async thumbnail returns one cached preview")
            fixture.store.clear()
            let deleted = await fixture.store.loadThumbnail(for: entry)
            check(deleted == nil, "A removed image cannot return from a queued decode")
            finished = true
        }
        let deadline = Date().addingTimeInterval(3)
        while !finished && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        check(finished, "Preview callbacks complete on main")
    }

    static func main() throws {
        asynchronousPreviews()
        try pendingRestore()
        coalescesPendingWrites()
        try burstThenClear()
        try idlePollAndPruneAreSilent()
        try loadedHistoryIsQuiet()
        try mutationsStillPublishAndPersist()
        thumbnailIdentityAndPayloadValidation()
        thumbnailCacheIsBounded()
        thumbnailCleanup()
        print(
            "\(checks - failures)/\(checks) clipboard performance checks passed; \(failures) failures. Synthetic pasteboards and temporary storage only."
        )
        if failures > 0 { exit(1) }
    }
}
