import AppKit
import Combine
import Foundation

struct DictationEntry: Decodable, Identifiable, Equatable {
    let id: UUID
    let timestamp: Date
    let rawText: String
    let processedText: String
    let appName: String
    let wasAIProcessed: Bool

    var text: String { processedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? rawText : processedText }

    private enum CodingKeys: String, CodingKey { case id, timestamp, rawText, processedText, appName, wasAIProcessed }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        timestamp = try values.decode(Date.self, forKey: .timestamp)
        rawText = try values.decodeIfPresent(String.self, forKey: .rawText) ?? ""
        processedText = try values.decodeIfPresent(String.self, forKey: .processedText) ?? ""
        appName = try values.decodeIfPresent(String.self, forKey: .appName) ?? ""
        wasAIProcessed = try values.decodeIfPresent(Bool.self, forKey: .wasAIProcessed) ?? false
    }
}

enum DictationHistoryError: Error { case invalidFormat, oversized }
struct DictationHistory {
    let entries: [DictationEntry]
    let skipped: Int
    static let maximumBytes = 32_000_000

    /// One history row: must be a JSON object; an unreadable object is skipped, not fatal.
    private struct Row: Decodable {
        private struct AnyKey: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }
        let entry: DictationEntry?
        init(from decoder: Decoder) throws {
            _ = try decoder.container(keyedBy: AnyKey.self)
            entry = try? DictationEntry(from: decoder)
        }
    }

    // FluidVoice 1.6.9 uses JSON Data inside its preferences plist. Read only
    // this history key; never import settings, credentials, audio or window titles.
    static func parse(_ data: Data) throws -> DictationHistory {
        guard data.count <= maximumBytes else { throw DictationHistoryError.oversized }
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw DictationHistoryError.invalidFormat
        }
        guard let history = plist["TranscriptionHistoryEntries"] else {
            return DictationHistory(entries: [], skipped: 0)
        }
        // Decode rows straight from the JSON; no per-row re-serialization.
        guard let json = history as? Data, let rows = try? JSONDecoder().decode([Row].self, from: json),
            rows.count <= 50_000
        else { throw DictationHistoryError.invalidFormat }
        var entries: [DictationEntry] = [], skipped = 0, seen = Set<UUID>()
        for row in rows {
            guard let entry = row.entry,
                entry.timestamp.timeIntervalSinceReferenceDate.isFinite,
                !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { skipped += 1; continue }
            if seen.insert(entry.id).inserted { entries.append(entry) }
        }
        entries.sort {
            $0.timestamp == $1.timestamp ? $0.id.uuidString < $1.id.uuidString : $0.timestamp > $1.timestamp
        }
        return DictationHistory(entries: entries, skipped: skipped)
    }
}

final class FluidVoiceStore: ObservableObject {
    @Published private(set) var entries: [DictationEntry] = []
    @Published private(set) var error: String?
    @Published private(set) var loading = false
    @Published private(set) var skipped = 0
    @Published private(set) var copiedID: UUID?
    let source: URL
    private let pasteboard: NSPasteboard
    private let queue = DispatchQueue(label: "com.aiusagebar.app.fluidvoice", qos: .utility)
    private var timer: Timer?
    private var signature: String?
    private var inFlight = false
    /// An explicit refresh that arrived during a read runs right after it (value: force).
    private var queuedRefresh: Bool?
    private var copyingGeneration = 0
    private var generation = 0

    init(
        source: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Preferences/com.FluidApp.app.plist"), pasteboard: NSPasteboard = .general
    ) {
        self.source = source; self.pasteboard = pasteboard
    }
    deinit { timer?.invalidate() }

    func setVisible(_ visible: Bool) {
        timer?.invalidate(); timer = nil
        guard visible else {
            generation += 1
            queuedRefresh = nil
            inFlight = false
            if loading { loading = false }
            copyingGeneration += 1
            if copiedID != nil { copiedID = nil }
            return
        }
        refresh()
        // Only while the tab is on screen: a metadata check, re-parsing only on change.
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.read(force: false, showsProgress: false)
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common); self.timer = timer
    }

    func refresh(force: Bool = false) { read(force: force, showsProgress: true) }

    /// Background checks leave `loading` alone so an unchanged file publishes nothing.
    private func read(force: Bool, showsProgress: Bool) {
        guard !inFlight else {
            if showsProgress { loading = true; queuedRefresh = (queuedRefresh ?? false) || force }
            return
        }
        inFlight = true
        if showsProgress { loading = true }
        let source = source, previous = force ? nil : signature
        queue.async { [weak self, generation] in
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
                let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
                guard size <= DictationHistory.maximumBytes else { throw DictationHistoryError.oversized }
                let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                let current = "\(modified):\(size)"
                let history: DictationHistory?
                if current == previous {
                    history = nil
                } else {
                    let handle = try FileHandle(forReadingFrom: source)
                    defer { try? handle.close() }
                    history = try DictationHistory.parse(
                        try handle.read(upToCount: DictationHistory.maximumBytes + 1) ?? Data())
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == generation else { return }
                    if let history {
                        if history.entries != self.entries { self.entries = history.entries }
                        if history.skipped != self.skipped { self.skipped = history.skipped }
                    }
                    self.signature = current
                    if self.error != nil { self.error = nil }
                    self.finish()
                }
            } catch {
                let missing =
                    (error as NSError).domain == NSCocoaErrorDomain
                    && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains((error as NSError).code)
                let message =
                    missing
                    ? "No saved FluidVoice history found. Open FluidVoice and save a dictation first."
                    : "Could not read FluidVoice history. Open FluidVoice, then try Refresh."
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == generation else { return }
                    // Do not keep deleted or unreadable source text on screen.
                    if !self.entries.isEmpty { self.entries = [] }
                    if self.skipped != 0 { self.skipped = 0 }
                    self.signature = nil
                    if self.error != message { self.error = message }
                    self.finish()
                }
            }
        }
    }

    private func finish() {
        inFlight = false
        if let force = queuedRefresh { queuedRefresh = nil; read(force: force, showsProgress: true); return }
        if loading { loading = false }
    }

    func filtered(search: String) -> [DictationEntry] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return entries }
        return entries.filter {
            $0.text.localizedCaseInsensitiveContains(term) || $0.rawText.localizedCaseInsensitiveContains(term)
                || $0.appName.localizedCaseInsensitiveContains(term)
        }
    }

    @discardableResult func copy(_ entry: DictationEntry, original: Bool = false) -> Bool {
        guard entries.contains(where: { $0.id == entry.id }) else { return false }
        let text = original ? entry.rawText : entry.text
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else { return false }
        copiedID = entry.id; copyingGeneration += 1
        let generation = copyingGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            if self?.copyingGeneration == generation { self?.copiedID = nil }
        }
        return true
    }
}
