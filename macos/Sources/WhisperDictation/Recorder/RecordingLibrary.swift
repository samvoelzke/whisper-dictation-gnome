import AppKit
import Observation

// The recordings library – same files and JSON keys as the GNOME version (one flat folder,
// every file of a recording shares `<base>`). Audio is AAC (.m4a) instead of Opus.

nonisolated enum RecordingKind: String, Codable, CaseIterable, Sendable {
    case meeting, vorlesung, memo

    var title: String {
        switch self {
        case .meeting: "Meeting"
        case .vorlesung: "Vorlesung"
        case .memo: "Sprachmemo"
        }
    }

    var plural: String {
        switch self {
        case .meeting: "Meetings"
        case .vorlesung: "Vorlesungen"
        case .memo: "Sprachmemos"
        }
    }

    var symbol: String {
        switch self {
        case .meeting: "person.2.fill"
        case .vorlesung: "book.fill"
        case .memo: "mic.fill"
        }
    }
}

nonisolated struct RecordingMeta: Codable, Hashable, Sendable {
    var title: String
    var source: String
    var created: String
    var audio: String
    var durationSeconds: Double = 0
    var importedFrom: String?
    var kind: RecordingKind?
    var titleSource: String?
    var folder: String?
    var folderSource: String?

    enum CodingKeys: String, CodingKey {
        case title, source, created, audio, kind, folder
        case durationSeconds = "duration_seconds"
        case importedFrom = "imported_from"
        case titleSource = "title_source"
        case folderSource = "folder_source"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = (try? c.decode(String.self, forKey: .title)) ?? "Aufnahme"
        source = (try? c.decode(String.self, forKey: .source)) ?? "mic"
        created = (try? c.decode(String.self, forKey: .created)) ?? ""
        audio = (try? c.decode(String.self, forKey: .audio)) ?? ""
        durationSeconds = (try? c.decode(Double.self, forKey: .durationSeconds)) ?? 0
        importedFrom = try? c.decode(String.self, forKey: .importedFrom)
        kind = try? c.decode(RecordingKind.self, forKey: .kind)
        titleSource = try? c.decode(String.self, forKey: .titleSource)
        folder = try? c.decode(String.self, forKey: .folder)
        folderSource = try? c.decode(String.self, forKey: .folderSource)
    }

    init(title: String, source: String, created: String, audio: String) {
        self.title = title; self.source = source; self.created = created; self.audio = audio
    }
}

nonisolated struct RecordingNote: Codable, Hashable, Sendable {
    var label: String
    var focus: String
    var created: String
    var text: String
}

nonisolated struct Chapter: Codable, Hashable, Sendable {
    var time: String
    var title: String
}

nonisolated struct ChatEntry: Codable, Hashable, Sendable {
    var q: String
    var a: String
    var title: String
    var at: String
}

nonisolated struct TranscribeProgress: Codable, Hashable, Sendable {
    var secondsDone: Double = 0
    var duration: Double = 0
    var percent: Int?
    var segments: Int = 0
    var chunkSeconds: Int = 300
    var status: String = "loading"
    var model: String = ""
    var backend: String = "whisperkit"

    enum CodingKeys: String, CodingKey {
        case duration, percent, segments, status, model, backend
        case secondsDone = "seconds_done"
        case chunkSeconds = "chunk_seconds"
    }
}

/// One row of the library.
nonisolated struct Recording: Identifiable, Hashable, Sendable {
    let base: String
    var meta: RecordingMeta
    var transcribed: Bool
    var progressStatus: String?
    var summarized: Bool
    var hasAudio: Bool
    var id: String { base }

    var createdDate: Date? { RecordingLibrary.parseCreated(meta.created) }
    var displayTitle: String { meta.title.isEmpty ? "Aufnahme" : meta.title }
}

@Observable
final class RecordingLibrary {
    static let shared = RecordingLibrary()

    private(set) var recordings: [Recording] = []
    private(set) var folders: [String] = []
    /// Bumped whenever files of a recording change, so open detail pages reload.
    private(set) var revision = 0

    nonisolated static var dir: URL { AppPaths.recordings }

    nonisolated static func url(_ base: String, _ ext: String) -> URL {
        dir.appending(path: "\(base).\(ext)")
    }

    private init() { reload() }

    // MARK: Loading

    func reload() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(atPath: Self.dir.path)) ?? []
        let bases = files.filter { $0.hasSuffix(".meta.json") }.map { String($0.dropLast(".meta.json".count)) }
        var items: [Recording] = []
        for base in bases {
            guard let meta = Self.readMeta(base) else { continue }
            let progress = Self.readProgress(base)
            let hasTxt = fm.fileExists(atPath: Self.url(base, "txt").path)
            let notes = Self.readNotes(base)
            items.append(Recording(
                base: base, meta: meta,
                transcribed: hasTxt && progress?.status == "done",
                progressStatus: progress?.status,
                summarized: !notes.isEmpty || fm.fileExists(atPath: Self.url(base, "summary.md").path),
                hasAudio: !meta.audio.isEmpty && fm.fileExists(atPath: Self.dir.appending(path: meta.audio).path)))
        }
        items.sort { ($0.meta.created, $0.base) > ($1.meta.created, $1.base) }
        recordings = items
        recomputeFolders()
        revision += 1
    }

    func recording(_ base: String) -> Recording? { recordings.first { $0.base == base } }

    private func recomputeFolders() {
        var set = Set<String>()
        for r in recordings { if let f = r.meta.folder, !f.isEmpty { set.insert(f) } }
        for f in ConfigStore.shared.config.recorderFolders { let n = Self.normalizeFolder(f); if !n.isEmpty { set.insert(n) } }
        for f in Array(set) {
            var parts = f.split(separator: "/").map(String.init)
            while parts.count > 1 { parts.removeLast(); set.insert(parts.joined(separator: "/")) }
        }
        folders = set.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    nonisolated static func normalizeFolder(_ folder: String) -> String {
        let n = folder.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "/")
        return String(n.replacingOccurrences(of: "\n", with: " ").prefix(200))
    }

    /// Recordings in `folder` or any of its subfolders.
    func count(inFolder folder: String) -> Int {
        recordings.filter { guard let f = $0.meta.folder else { return false }; return f == folder || f.hasPrefix(folder + "/") }.count
    }

    // MARK: Naming

    nonisolated static let createdFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    nonisolated static func parseCreated(_ s: String) -> Date? {
        createdFormatter.date(from: String(s.prefix(19)))
    }

    nonisolated static func nowISO() -> String { createdFormatter.string(from: .now) }

    nonisolated static func makeBase(title: String, date: Date = .now) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let safe = String(title.map { $0.isLetter || $0.isNumber || " -_".contains($0) ? $0 : "_" })
            .trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: "_")
        var base = "\(f.string(from: date))_\(safe.isEmpty ? "Aufnahme" : String(safe.prefix(60)))"
        let stem = base
        var n = 2
        while FileManager.default.fileExists(atPath: url(base, "meta.json").path) {
            base = "\(stem)-\(n)"; n += 1
        }
        return base
    }

    // MARK: File access (nonisolated – usable from background jobs)

    nonisolated static func readMeta(_ base: String) -> RecordingMeta? {
        guard let data = try? Data(contentsOf: url(base, "meta.json")) else { return nil }
        return try? JSONDecoder().decode(RecordingMeta.self, from: data)
    }

    nonisolated static func writeMeta(_ base: String, _ meta: RecordingMeta) {
        writeJSON(meta, to: url(base, "meta.json"))
    }

    nonisolated static func readProgress(_ base: String) -> TranscribeProgress? {
        guard let data = try? Data(contentsOf: url(base, "progress.json")) else { return nil }
        return try? JSONDecoder().decode(TranscribeProgress.self, from: data)
    }

    nonisolated static func writeProgress(_ base: String, _ progress: TranscribeProgress) {
        writeJSON(progress, to: url(base, "progress.json"))
    }

    nonisolated static func transcript(_ base: String) -> String {
        (try? String(contentsOf: url(base, "txt"), encoding: .utf8)) ?? ""
    }

    nonisolated static func writeTranscript(_ base: String, _ text: String) {
        try? Data(text.utf8).write(to: url(base, "txt"), options: .atomic)
    }

    nonisolated static func appendTranscript(_ base: String, _ text: String) {
        let u = url(base, "txt")
        if let handle = try? FileHandle(forWritingTo: u) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
        } else {
            try? Data(text.utf8).write(to: u)
        }
    }

    nonisolated static func readNotes(_ base: String) -> [RecordingNote] {
        var notes: [RecordingNote] = []
        if let data = try? Data(contentsOf: url(base, "notes.json")),
           let decoded = try? JSONDecoder().decode([RecordingNote].self, from: data) { notes = decoded }
        if let legacy = try? String(contentsOf: url(base, "summary.md"), encoding: .utf8), !legacy.isEmpty {
            notes.insert(RecordingNote(label: "Zusammenfassung", focus: "", created: "", text: legacy), at: 0)
        }
        return notes
    }

    nonisolated static func writeNotes(_ base: String, _ notes: [RecordingNote]) {
        writeJSON(notes, to: url(base, "notes.json"))
    }

    nonisolated static func appendNote(_ base: String, _ note: RecordingNote) {
        var notes: [RecordingNote] = []
        if let data = try? Data(contentsOf: url(base, "notes.json")),
           let decoded = try? JSONDecoder().decode([RecordingNote].self, from: data) { notes = decoded }
        notes.append(note)
        writeNotes(base, notes)
    }

    nonisolated static func readChapters(_ base: String) -> [Chapter] {
        guard let data = try? Data(contentsOf: url(base, "chapters.json")) else { return [] }
        return (try? JSONDecoder().decode([Chapter].self, from: data)) ?? []
    }

    nonisolated static func readChat(_ base: String) -> [ChatEntry] {
        guard let data = try? Data(contentsOf: url(base, "chat.json")) else { return [] }
        return (try? JSONDecoder().decode([ChatEntry].self, from: data)) ?? []
    }

    nonisolated static func writeChat(_ base: String, _ chat: [ChatEntry]) {
        writeJSON(Array(chat.suffix(50)), to: url(base, "chat.json"))
    }

    nonisolated static func segments(_ base: String) -> [TranscriptSegment] {
        guard let text = try? String(contentsOf: url(base, "segments.jsonl"), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let arr = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [Any], arr.count >= 3,
                  let s = (arr[0] as? NSNumber)?.doubleValue, let e = (arr[1] as? NSNumber)?.doubleValue,
                  let t = arr[2] as? String else { return nil }
            var words: [WordTime]?
            if arr.count > 3, let ws = arr[3] as? [[Any]] {
                words = ws.compactMap { w in
                    guard w.count >= 3, let a = (w[0] as? NSNumber)?.doubleValue, let b = (w[1] as? NSNumber)?.doubleValue,
                          let word = w[2] as? String else { return nil }
                    return WordTime(start: a, end: b, word: word)
                }
            }
            return TranscriptSegment(start: s, end: e, text: t, words: words)
        }
    }

    nonisolated static func segmentLine(_ seg: TranscriptSegment) -> String {
        func r(_ v: Double) -> Double { (v * 100).rounded() / 100 }
        var arr: [Any] = [r(seg.start), r(seg.end), seg.text.trimmingCharacters(in: .whitespacesAndNewlines)]
        if let words = seg.words, !words.isEmpty { arr.append(words.map { [r($0.start), r($0.end), $0.word] }) }
        let data = (try? JSONSerialization.data(withJSONObject: arr)) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    nonisolated static func appendSegments(_ base: String, _ segments: [TranscriptSegment]) {
        guard !segments.isEmpty else { return }
        appendText(segments.map(segmentLine).joined(separator: "\n") + "\n", to: url(base, "segments.jsonl"))
    }

    nonisolated static func writeSegments(_ base: String, _ segments: [TranscriptSegment]) {
        let text = segments.map(segmentLine).joined(separator: "\n") + (segments.isEmpty ? "" : "\n")
        try? Data(text.utf8).write(to: url(base, "segments.jsonl"), options: .atomic)
    }

    nonisolated static func appendText(_ text: String, to u: URL) {
        if let handle = try? FileHandle(forWritingTo: u) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(text.utf8))
        } else {
            try? Data(text.utf8).write(to: u)
        }
    }

    nonisolated static func writeJSON<T: Encodable>(_ value: T, to u: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        if let data = try? encoder.encode(value) { try? data.write(to: u, options: .atomic) }
    }

    nonisolated static func audioURL(_ base: String) -> URL? {
        guard let meta = readMeta(base), !meta.audio.isEmpty else { return nil }
        let u = dir.appending(path: meta.audio)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    // MARK: Mutations

    func rename(_ base: String, title: String) {
        guard var meta = Self.readMeta(base) else { return }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { meta.title = String(t.prefix(120)) }
        meta.titleSource = "user"
        Self.writeMeta(base, meta)
        reload()
    }

    func setFolder(_ base: String, folder: String) {
        guard var meta = Self.readMeta(base) else { return }
        let n = Self.normalizeFolder(folder)
        meta.folder = n.isEmpty ? nil : n
        meta.folderSource = "user"
        Self.writeMeta(base, meta)
        reload()
    }

    func createFolder(_ path: String) {
        let n = Self.normalizeFolder(path)
        guard !n.isEmpty else { return }
        var config = ConfigStore.shared.config
        if !config.recorderFolders.contains(n) { config.recorderFolders.append(n) }
        ConfigStore.shared.config = config
        recomputeFolders()
    }

    func delete(_ base: String) {
        let exts = ["m4a", "caf", "opus", "meta.json", "txt", "progress.json", "summary.md", "notes.json",
                    "chapters.json", "speakers.json", "tasks.json", "chat.json", "segments.jsonl"]
        if let meta = Self.readMeta(base), !meta.audio.isEmpty {
            try? FileManager.default.removeItem(at: Self.dir.appending(path: meta.audio))
        }
        for ext in exts { try? FileManager.default.removeItem(at: Self.url(base, ext)) }
        reload()
    }

    func removeAudio(_ base: String) {
        if let u = Self.audioURL(base) { try? FileManager.default.removeItem(at: u) }
        reload()
    }

    func touch() { reload() }

    // MARK: Export

    nonisolated static func obsidianMarkdown(_ base: String) -> String {
        let meta = readMeta(base)
        let date = String((meta?.created ?? "").prefix(10))
        var out = "# \(meta?.title ?? base)\n\nDatum: \(date) · Dauer: \(formatClock(meta?.durationSeconds ?? 0))\n\n"
        let notes = readNotes(base)
        if !notes.isEmpty {
            out += "## Notizen\n\n"
            for note in notes {
                if !note.focus.isEmpty { out += "### \(note.focus)\n\n" }
                out += note.text.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n"
            }
        }
        out += "## Transkript\n\n" + transcript(base)
        return out
    }
}
