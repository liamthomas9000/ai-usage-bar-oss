import AppKit
import Combine
import Foundation
import ImageIO

enum ClipKind: String, Codable, CaseIterable { case text, links, images, files }
struct ClipPayload: Codable, Hashable { let type: String; let data: Data }
struct ClipEntry: Codable, Identifiable {
    let id: UUID
    var copiedAt: Date
    let kind: ClipKind
    let title: String
    let source: String
    let payloads: [ClipPayload]
    var decodedThumbnail: CGImage? {
        guard
            let data = payloads.first(where: {
                [NSPasteboard.PasteboardType.png.rawValue, NSPasteboard.PasteboardType.tiff.rawValue].contains($0.type)
            })?.data,
            // Do not let ImageIO keep a full-size decode alongside the thumbnail.
            let source = CGImageSourceCreateWithData(
                data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
            let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 256,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                ] as CFDictionary)
        else { return nil }
        return thumbnail
    }
    var image: NSImage? {
        decodedThumbnail.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
    }
    var searchableText: String {
        payloads.first(where: { $0.type == NSPasteboard.PasteboardType.string.rawValue }).flatMap {
            String(data: $0.data, encoding: .utf8)
        } ?? title
    }
    var payloadBytes: Int { payloads.reduce(0) { $0 + $1.data.count } }
}

// At most one immutable snapshot being encoded and one waiting. Never hold
// the lock during encoding or disk I/O. A clear replaces any pending save.
final class ClipboardWriter {
    private let queue = DispatchQueue(label: "com.aiusagebar.app.clipboard", qos: .utility)
    private let lock = NSLock()
    private let writes = DispatchGroup()
    private var pending: (() -> Void)?

    func submit(_ save: @escaping () -> Void) {
        lock.lock()
        let start = pending == nil
        pending = save
        if start { writes.enter() }
        lock.unlock()
        guard start else { return }
        queue.async { [self] in
            lock.lock()
            let next = pending
            pending = nil
            lock.unlock()
            autoreleasepool { next?() }
            writes.leave()
        }
    }

    func flush() { writes.wait() }
}

final class ClipboardStore: ObservableObject {
    private final class CachedThumbnail {
        let payload: ClipPayload
        let image: NSImage?
        init(payload: ClipPayload, image: NSImage?) { self.payload = payload; self.image = image }
    }

    @Published private(set) var entries: [ClipEntry] = []
    @Published var paused = false {
        didSet {
            // A copy made while paused must not slip through before the next timer tick.
            if oldValue && !paused { lastChange = pasteboard.changeCount }
        }
    }
    @Published private(set) var status = "History starts with your next copy"
    let maxItems: Int
    let retention: TimeInterval
    let maxBytes = 2_000_000
    // Whole history (held in memory and re-encoded as base64 JSON on every
    // save), so this bounds both steady-state and save-time peak memory.
    let totalBytes = 12_000_000
    private let pasteboard: NSPasteboard
    private let storage: URL?
    private let writer = ClipboardWriter()
    private let readerQueue = DispatchQueue(label: "com.aiusagebar.app.clipboard-read", qos: .userInitiated)
    private let pendingReads = DispatchGroup()
    private let completedLock = NSLock()
    private var completedCaptures: [(Int, CaptureOutcome, String, Date)] = []
    private var captureGeneration = 0
    private var saveGeneration = 0
    // Written once by the worker, consumed after group completion on main.
    private final class Restore {
        let group = DispatchGroup()
        var history: [ClipEntry]?
        var permissionError = false
        var pruned = false

        func read(_ url: URL, retention: TimeInterval, maxItems: Int, maxBytes: Int, totalBytes: Int) {
            dispatchPrecondition(condition: .notOnQueue(.main))
            if FileManager.default.fileExists(atPath: url.path) {
                do {
                    try FileManager.default.setAttributes(
                        [.posixPermissions: 0o700], ofItemAtPath: url.deletingLastPathComponent().path)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                } catch { permissionError = true }
            }
            let limit = 30_000_000
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit,
                let file = try? FileHandle(forReadingFrom: url)
            else { return }
            defer { try? file.close() }
            guard let data = try? file.read(upToCount: limit + 1), data.count <= limit,
                let loaded = try? JSONDecoder().decode([ClipEntry].self, from: data)
            else { return }
            let now = Date()
            var seen = Set<[ClipPayload]>()
            var ids = Set<UUID>()
            var kept = [ClipEntry]()
            var remaining = totalBytes
            for entry in loaded {
                if kept.count >= maxItems { break }
                let age = now.timeIntervalSince(entry.copiedAt)
                guard age >= -60, age <= retention, entry.payloadBytes <= maxBytes,
                    ids.insert(entry.id).inserted, seen.insert(entry.payloads).inserted
                else { continue }
                remaining -= entry.payloadBytes
                if remaining < 0 { break }
                kept.append(entry)
            }
            history = kept
            pruned = kept.count != loaded.count
        }
    }
    private var restore: Restore?
    private var pendingSave = false
    private var deletedDuringRestore = Set<[ClipPayload]>()
    var retentionDescription: String {
        storage == nil
            ? "This session only · \(maxItems) items"
            : "\(retention >= 604800 ? "7 days" : "24 hours") · \(maxItems) items"
    }
    private var lastChange: Int
    private var lastPrune = Date.distantPast
    private var timer: Timer?
    private let thumbnails: NSCache<NSUUID, CachedThumbnail> = {
        let cache = NSCache<NSUUID, CachedThumbnail>()
        cache.countLimit = 64
        cache.totalCostLimit = 16_000_000
        return cache
    }()
    private let suppressed: Set<String> = [
        "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword", "de.petermaurer.TransientPasteboardType", "com.typeit4me.clipping",
        "Pasteboard generator type",
    ]

    init(
        pasteboard: NSPasteboard = .general,
        storage: URL? = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            ".config/aiusagebar/clipboard/history.json"), retention: TimeInterval = 86400, maxItems: Int = 200,
        loadQueue: DispatchQueue = .global(qos: .utility)
    ) {
        self.pasteboard = pasteboard; self.storage = storage; self.retention = retention; self.maxItems = maxItems
        self.lastChange = pasteboard.changeCount
        guard let storage else { return }
        let job = Restore()
        restore = job
        loadQueue.async(group: job.group) { [maxBytes, totalBytes] in
            job.read(storage, retention: retention, maxItems: maxItems, maxBytes: maxBytes, totalBytes: totalBytes)
        }
        job.group.notify(queue: .main) { [weak self] in self?.finishRestore(job) }
    }

    private func finishRestore(_ job: Restore) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard restore === job else { return }  // already cleared or flushed
        restore = nil
        let dirty = pendingSave
        pendingSave = false
        var seen = deletedDuringRestore
        deletedDuringRestore.removeAll()
        if let history = job.history {
            for entry in entries { seen.insert(entry.payloads) }
            let now = max(Date(), lastPrune)
            var remaining = totalBytes - entries.reduce(0) { $0 + $1.payloadBytes }
            var merged = entries
            for entry in history {
                if merged.count >= maxItems { break }
                guard now.timeIntervalSince(entry.copiedAt) <= retention, !seen.contains(entry.payloads) else {
                    continue
                }
                remaining -= entry.payloadBytes
                if remaining < 0 { break }
                merged.append(entry)
            }
            if merged.count != entries.count { entries = merged }
            if dirty || job.pruned || merged.count != history.count { persist() }
            if job.permissionError {
                status = "History is available in memory; local save failed"
            } else if status.hasSuffix(" saved locally") {
                status = "\(entries.count) saved locally"
            }
        } else {
            if dirty { persist() }
            if job.permissionError {
                status = "History is available in memory; local save failed"
            }
        }
    }
    func start() {
        guard timer == nil else { return }
        // macOS has no pasteboard change notification, so history capture polls
        // changeCount (one cheap read per tick) even while the popover is closed.
        // Tolerance lets the wakeup coalesce with other timers.
        let timer = Timer(timeInterval: 0.75, repeats: true) { [weak self] _ in self?.poll() }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }
    func stop() {
        if let timer {
            timer.invalidate()
            self.timer = nil
            // A copy since the last timer tick would become the next launch's
            // baseline. Use the same change counter and privacy rules off the UI thread.
            poll()
        }
        _ = pendingReads.wait(timeout: .now() + 0.5)
        drainCompletedCaptures()
        flush()
    }
    // Only explicit flush/termination waits. The worker never waits on main.
    func flush() {
        if let job = restore { job.group.wait(); finishRestore(job) }
        writer.flush()
    }
    deinit { timer?.invalidate() }

    static func looksSensitive(_ text: String) -> Bool {
        let patterns = [
            "sk-(?:ant|proj|live|test)-[A-Za-z0-9_-]{12,}", "-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----",
            "(?i)bearer\\s+[A-Za-z0-9._-]{24,}",
        ]
        return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }
    private enum CaptureOutcome {
        case empty
        case sensitive
        case tooLarge
        case entry(ClipKind, String, [ClipPayload])
    }

    private static func readCapture(from pasteboard: NSPasteboard, maxBytes: Int) -> CaptureOutcome {
        var kind: ClipKind = .text; var title = ""; var payloads: [ClipPayload] = []
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            as? [URL], !urls.isEmpty
        {
            kind = .files; title = urls.map(\.lastPathComponent).joined(separator: ", ")
            payloads = urls.map {
                ClipPayload(type: NSPasteboard.PasteboardType.fileURL.rawValue, data: Data($0.absoluteString.utf8))
            }
        } else if let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) {
            kind = .images; title = "Copied image"
            let type: NSPasteboard.PasteboardType = pasteboard.availableType(from: [.png]) == .png ? .png : .tiff
            payloads = [ClipPayload(type: type.rawValue, data: data)]
        } else if let text = pasteboard.string(forType: .string), !text.isEmpty {
            guard !Self.looksSensitive(text) else { return .sensitive }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: trimmed), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                url.host != nil
            {
                kind = .links
            }
            title = String(text.prefix(512))
            payloads = [ClipPayload(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(text.utf8))]
        }
        guard !payloads.isEmpty else { return .empty }
        guard payloads.reduce(0, { $0 + $1.data.count }) <= maxBytes else { return .tooLarge }
        return .entry(kind, title, payloads)
    }

    private func applyCapture(_ outcome: CaptureOutcome, sourceApp: String, now: Date) {
        switch outcome {
        case .empty:
            return
        case .sensitive:
            status = "Credential copy skipped"
            return
        case .tooLarge:
            status = "Copy over 2 MB skipped"
            return
        case .entry(let kind, let title, let payloads):
            let entry = ClipEntry(
                id: UUID(), copiedAt: now, kind: kind, title: String(title.prefix(512)), source: sourceApp,
                payloads: payloads)
            var updated = entries
            updated.removeAll {
                // Data equality compares lengths first, so this is cheap.
                guard $0.payloads == payloads else { return false }
                thumbnails.removeObject(forKey: $0.id as NSUUID)
                return true
            }
            updated.insert(entry, at: 0); entries = updated
            if !prune(now: now) { persist() }
            status = "\(entries.count) saved locally"
        }
    }

    private func drainCompletedCaptures() {
        completedLock.lock()
        let ready = completedCaptures
        completedCaptures.removeAll()
        completedLock.unlock()
        for (gen, outcome, sourceApp, now) in ready {
            guard !paused, gen == captureGeneration else { continue }
            applyCapture(outcome, sourceApp: sourceApp, now: now)
        }
    }

    func poll(source: String? = nil, now: Date = Date()) {
        // Expiry has minute-scale granularity; no need to rescan every tick.
        if abs(now.timeIntervalSince(lastPrune)) >= 30 { prune(now: now) }
        let change = pasteboard.changeCount
        guard change != lastChange else { return }
        lastChange = change
        guard !paused else { return }
        let types = Set((pasteboard.pasteboardItems ?? []).flatMap { $0.types.map(\.rawValue) })
        let sourceApp = source ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let passwordManager = ["1password", "bitwarden", "lastpass", "dashlane", "enpass", "keychainaccess"].contains {
            sourceApp.lowercased().contains($0)
        }
        guard types.isDisjoint(with: suppressed), !passwordManager else { status = "Private copy skipped"; return }
        if source != nil {
            applyCapture(Self.readCapture(from: pasteboard, maxBytes: maxBytes), sourceApp: sourceApp, now: now)
            return
        }
        // Live timer ticks read potentially lazy/promised pasteboard payloads off the UI thread.
        let board = pasteboard
        let limit = maxBytes
        let suppressedTypes = suppressed
        let gen = captureGeneration
        pendingReads.enter()
        readerQueue.async { [weak self] in
            defer { self?.pendingReads.leave() }
            guard board.changeCount == change else { return }
            let liveTypes = Set((board.pasteboardItems ?? []).flatMap { $0.types.map(\.rawValue) })
            guard liveTypes.isDisjoint(with: suppressedTypes) else { return }
            let outcome = Self.readCapture(from: board, maxBytes: limit)
            guard board.changeCount == change else { return }
            guard let self else { return }
            self.completedLock.lock()
            self.completedCaptures.append((gen, outcome, sourceApp, now))
            self.completedLock.unlock()
            DispatchQueue.main.async { [weak self] in
                self?.drainCompletedCaptures()
            }
        }
    }
    @discardableResult func prune(now: Date = Date()) -> Bool {
        lastPrune = now
        func keep(_ entry: ClipEntry) -> Bool {
            now.timeIntervalSince(entry.copiedAt) <= retention && entry.copiedAt.timeIntervalSince(now) <= 60
                && entry.payloadBytes <= maxBytes
        }
        // Fast path without allocating: nothing expired and within both caps.
        var total = 0
        if entries.count <= maxItems,
            entries.allSatisfy({
                total += $0.payloadBytes; return keep($0)
            }), total <= totalBytes
        {
            return false
        }
        var retained = entries.filter(keep)
        if retained.count > maxItems { retained = Array(retained.prefix(maxItems)) }
        total = retained.reduce(0) { $0 + $1.payloadBytes }
        while total > totalBytes, let last = retained.popLast() { total -= last.payloadBytes }
        guard retained.count != entries.count else { return false }
        let retainedIDs = Set(retained.map(\.id))
        for entry in entries where !retainedIDs.contains(entry.id) {
            thumbnails.removeObject(forKey: entry.id as NSUUID)
        }
        entries = retained; persist()
        return true
    }
    private let imageQueue = DispatchQueue(label: "com.aiusagebar.app.thumbnail", qos: .userInitiated)

    @MainActor func loadThumbnail(for entry: ClipEntry) async -> NSImage? {
        guard let payload = entry.payloads.first else { return nil }
        if let cached = thumbnails.object(forKey: entry.id as NSUUID), cached.payload == payload { return cached.image }
        let decoded: CGImage? = await withCheckedContinuation { continuation in
            imageQueue.async { continuation.resume(returning: entry.decodedThumbnail) }
        }
        guard !Task.isCancelled, entries.contains(where: { $0.id == entry.id && $0.payloads == entry.payloads }) else {
            return nil
        }
        let image = decoded.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        return cacheThumbnail(image, payload: payload, key: entry.id as NSUUID)
    }

    func thumbnail(for entry: ClipEntry) -> NSImage? {
        let key = entry.id as NSUUID
        guard
            let payload = entry.payloads.first(where: {
                [NSPasteboard.PasteboardType.png.rawValue, NSPasteboard.PasteboardType.tiff.rawValue].contains($0.type)
            })
        else {
            thumbnails.removeObject(forKey: key)
            return nil
        }
        if let cached = thumbnails.object(forKey: key), cached.payload == payload { return cached.image }
        return cacheThumbnail(entry.image, payload: payload, key: key)
    }

    private func cacheThumbnail(_ image: NSImage?, payload: ClipPayload, key: NSUUID) -> NSImage? {
        let imageBytes = image.map { Int($0.size.width) * Int($0.size.height) * 4 } ?? 0
        // The wrapper also retains failed decodes, so malformed data is not retried
        // on every render. Encoded data contributes to the bounded cache cost.
        thumbnails.setObject(
            CachedThumbnail(payload: payload, image: image), forKey: key, cost: payload.data.count + imageBytes)
        return image
    }
    func copy(_ entry: ClipEntry) {
        guard !entry.payloads.isEmpty else { return }
        pasteboard.clearContents()
        if entry.kind == .files {
            let items = entry.payloads.map { payload -> NSPasteboardItem in
                let item = NSPasteboardItem();
                item.setData(payload.data, forType: NSPasteboard.PasteboardType(payload.type)); return item
            }
            pasteboard.writeObjects(items)
        } else {
            for payload in entry.payloads {
                pasteboard.setData(payload.data, forType: NSPasteboard.PasteboardType(payload.type))
            }
        }
        lastChange = pasteboard.changeCount; status = "Copied. Paste wherever you need it."
    }
    func delete(_ id: UUID) {
        thumbnails.removeObject(forKey: id as NSUUID)
        if restore != nil, let removed = entries.first(where: { $0.id == id }) {
            deletedDuringRestore.insert(removed.payloads)
        }
        let retained = entries.filter { $0.id != id }
        guard retained.count != entries.count else { return }
        entries = retained; persist()
    }
    func clear() {
        captureGeneration += 1
        completedLock.lock()
        completedCaptures.removeAll()
        completedLock.unlock()
        thumbnails.removeAllObjects()
        if !entries.isEmpty || restore != nil {
            restore = nil
            deletedDuringRestore.removeAll()
            pendingSave = false
            entries = []
            persist()
        }
        status = "History cleared"
    }
    func filtered(kind: ClipKind?, search: String) -> [ClipEntry] {
        entries.filter {
            (kind == nil || $0.kind == kind)
                && (search.isEmpty || $0.searchableText.localizedCaseInsensitiveContains(search))
        }
    }
    private func persist() {
        guard let storage = storage else { return }
        if restore != nil { pendingSave = true; return }
        saveGeneration += 1
        writer.submit { [weak self, entries, generation = saveGeneration] in
            do {
                let directory = storage.deletingLastPathComponent()
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                let data = try JSONEncoder().encode(entries)
                try data.write(to: storage, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storage.path)
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.saveGeneration == generation else { return }
                    self.status = "History is available in memory; local save failed"
                }
            }
        }
    }
}
