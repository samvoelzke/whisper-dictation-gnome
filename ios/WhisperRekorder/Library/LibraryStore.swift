import Foundation
import Observation

/// One recording on the hub, from the local cache.
struct HubRecording: Identifiable, Hashable {
    let base: String
    var meta: RecordingMeta
    var progress: TranscribeProgress?
    var hasTranscript: Bool
    var summary: String?
    var openTasks: Int
    var id: String { base }

    var created: Date { Format.parseCreated(meta.created) ?? .distantPast }
    var title: String { meta.title.isEmpty ? "Aufnahme" : meta.title }

    var stage: RecordingStage {
        switch progress?.status {
        case "done": return .done
        case "loading", "running", "transcribing": return .transcribing(progress?.fraction)
        case "error", "failed": return hasTranscript ? .done : .failed
        case "queued": return .onServer
        default: return hasTranscript ? .done : .onServer
        }
    }
}

/// Lifecycle shown per recording: lokal / wird hochgeladen / auf dem Server / wird transkribiert / fertig.
enum RecordingStage: Hashable {
    case local, uploading, onServer, transcribing(Double?), done, failed

    var label: String {
        switch self {
        case .local: "lokal"
        case .uploading: "wird hochgeladen"
        case .onServer: "auf dem Server"
        case .transcribing(let f): f.map { "wird transkribiert · \(Int($0 * 100)) %" } ?? "wird transkribiert"
        case .done: "fertig"
        case .failed: "Fehler bei der Transkription"
        }
    }

    var symbol: String {
        switch self {
        case .local: "iphone"
        case .uploading: "arrow.up.circle"
        case .onServer: "server.rack"
        case .transcribing: "waveform"
        case .done: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }
}

/// Mirror of the hub's recordings (`/changes` + `/files`), cached on disk so the library works offline.
@Observable
final class LibraryStore {
    static let shared = LibraryStore()

    nonisolated struct FileEntry: Codable, Sendable { var rev: Int; var sha256: String; var size: Int; var deleted: Bool }
    nonisolated struct Index: Codable, Sendable {
        var rev = 0
        var files: [String: FileEntry] = [:]
        /// sha256 of the copy in the cache
        var cached: [String: String] = [:]
    }

    private(set) var recordings: [HubRecording] = []
    private(set) var searchText: [String: String] = [:]
    /// Bumped whenever cached files change, so open detail pages reload.
    private(set) var revision = 0
    private(set) var syncing = false
    private(set) var lastSync: Date?
    private(set) var syncError: String?

    private var index: Index
    private var loop: Task<Void, Never>?
    private let connection = HubConnection.shared

    nonisolated static let wantedSuffixes = [".meta.json", ".progress.json", ".notes.json", ".chapters.json", ".tasks.json",
                                 ".chat.json", ".txt", ".summary.md", ".speakers.json"]

    /// Files mirrored eagerly (audio and images are fetched on demand).
    nonisolated static func isWanted(_ path: String) -> Bool {
        if path.hasPrefix("recordings/") { return wantedSuffixes.contains { path.hasSuffix($0) } }
        if path == "tasks.json" || path == "assistant.json" || path == "memory/facts.json" { return true }
        if path.hasPrefix("inbox/") && !path.hasPrefix("inbox/uploads/") && path.hasSuffix(".json") { return true }
        return false
    }

    private init() {
        index = Paths.readJSON(Index.self, from: Paths.indexFile) ?? Index()
        rebuild()
    }

    // MARK: Cache access

    nonisolated static func cacheURL(_ path: String) -> URL { Paths.cache.appending(path: path) }

    func data(_ base: String, _ ext: String) -> Data? {
        let path = "recordings/\(base).\(ext)"
        guard let entry = index.files[path], !entry.deleted else { return nil }
        return try? Data(contentsOf: Self.cacheURL(path))
    }

    /// Any cached hub file by path (e.g. "tasks.json", "inbox/<id>.json").
    func data(path: String) -> Data? {
        guard let entry = index.files[path], !entry.deleted else { return nil }
        return try? Data(contentsOf: Self.cacheURL(path))
    }

    /// Paths of cached files below a folder (e.g. "inbox/").
    func paths(prefix: String, suffix: String) -> [String] {
        index.files.filter { !$0.value.deleted && $0.key.hasPrefix(prefix) && $0.key.hasSuffix(suffix) }.map(\.key).sorted()
    }

    func text(_ base: String, _ ext: String) -> String? { data(base, ext).flatMap { String(data: $0, encoding: .utf8) } }

    func decode<T: Decodable>(_ type: T.Type, _ base: String, _ ext: String) -> T? {
        data(base, ext).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    func rev(of path: String) -> Int? { index.files[path].flatMap { $0.deleted ? nil : $0.rev } }

    func recording(_ base: String) -> HubRecording? { recordings.first { $0.base == base } }

    func notes(_ base: String) -> [RecordingNote] {
        var notes = decode([RecordingNote].self, base, "notes.json") ?? []
        if let legacy = text(base, "summary.md"), !legacy.isEmpty {
            notes.insert(RecordingNote(label: "Zusammenfassung", focus: "", created: "", text: legacy), at: 0)
        }
        return notes
    }

    /// Cached audio of a hub recording, if already downloaded.
    func cachedAudio(_ meta: RecordingMeta) -> URL? {
        guard !meta.audio.isEmpty else { return nil }
        let url = Self.cacheURL("recordings/" + meta.audio)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: Rebuild

    private func rebuild() {
        var items: [HubRecording] = []
        var search: [String: String] = [:]
        for (path, entry) in index.files where !entry.deleted && path.hasPrefix("recordings/") && path.hasSuffix(".meta.json") {
            let base = String(path.dropFirst("recordings/".count).dropLast(".meta.json".count))
            guard let meta = decode(RecordingMeta.self, base, "meta.json") else { continue }
            let notes = notes(base)
            let summary = notes.last { $0.displayLabel == "Zusammenfassung" } ?? notes.last
            let tasks = TaskItem.list(data(base, "tasks.json")).map(TaskItem.init)
            let transcript = text(base, "txt") ?? ""
            items.append(HubRecording(base: base, meta: meta, progress: decode(TranscribeProgress.self, base, "progress.json"),
                                      hasTranscript: !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                      summary: summary.flatMap { Transcript.plainLines($0.text).first },
                                      openTasks: tasks.filter { !$0.isDone && $0.isMine && !$0.task.isEmpty }.count))
            search[base] = (meta.title + "\n" + (summary?.text ?? "") + "\n" + Transcript.stripMarkers(transcript)).lowercased()
        }
        items.sort { ($0.meta.created, $0.base) > ($1.meta.created, $1.base) }
        recordings = items
        searchText = search
        revision += 1
        TaskStore.shared.reload(from: self)
        AssistantStore.shared.reload(from: self)
    }

    // MARK: Sync

    /// Long-polls `/changes` while the app is in the foreground.
    func startSync() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled, let self {
                guard self.connection.isPaired else { try? await Task.sleep(for: .seconds(5)); continue }
                do {
                    try await self.syncOnce(wait: failures == 0 && self.lastSync != nil ? 25 : 0)
                    failures = 0
                } catch is CancellationError {
                    break
                } catch {
                    failures += 1
                    self.connection.reportFailure(error)
                    try? await Task.sleep(for: .seconds(min(60, 5 * failures)))
                }
            }
        }
    }

    func stopSync() {
        loop?.cancel()
        loop = nil
    }

    /// Pull-to-refresh / after an upload.
    func refreshNow() async {
        do { try await syncOnce(wait: 0) } catch { connection.reportFailure(error); syncError = error.localizedDescription }
    }

    private var inFlight = false

    func syncOnce(wait: Int) async throws {
        let client = try await connection.client()
        let changes = try await client.changes(since: index.rev, wait: wait)
        try Task.checkCancellation()
        if inFlight { return }
        inFlight = true
        syncing = true
        defer { inFlight = false; syncing = false }

        for f in changes.files {
            index.files[f.path] = FileEntry(rev: f.rev, sha256: f.sha256, size: f.size, deleted: f.deleted)
        }
        // The hub returns at most 5000 files per call; continue from the last one we got.
        index.rev = changes.files.count >= 5000 ? (changes.files.map(\.rev).max() ?? changes.rev) : changes.rev

        // Drop cached copies of deleted files (incl. downloaded audio).
        for f in changes.files where f.deleted {
            try? FileManager.default.removeItem(at: Self.cacheURL(f.path))
            index.cached[f.path] = nil
        }

        let wanted = index.files.filter { path, entry in
            !entry.deleted && Self.isWanted(path) && index.cached[path] != entry.sha256
        }.map(\.key).sorted()

        if !wanted.isEmpty {
            let results = await withTaskGroup(of: (String, Data?).self) { group in
                var out: [(String, Data?)] = []
                var iterator = wanted.makeIterator()
                for _ in 0..<4 {
                    guard let path = iterator.next() else { break }
                    group.addTask { (path, try? await client.file(path)) }
                }
                while let r = await group.next() {
                    out.append(r)
                    if let path = iterator.next() { group.addTask { (path, try? await client.file(path)) } }
                }
                return out
            }
            for (path, data) in results {
                guard let data else { continue }
                let url = Self.cacheURL(path)
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
                index.cached[path] = HubSecurity.sha256Hex(data)
            }
        }
        Paths.writeJSON(index, to: Paths.indexFile)
        lastSync = .now
        syncError = nil
        if !changes.files.isEmpty || !wanted.isEmpty { rebuild() }
    }

    /// Writes a file that was just PUT so the UI shows it without waiting for `/changes`.
    func storeLocal(_ path: String, data: Data, rev: Int) {
        let url = Self.cacheURL(path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        let sha = HubSecurity.sha256Hex(data)
        index.files[path] = FileEntry(rev: rev, sha256: sha, size: data.count, deleted: false)
        index.cached[path] = sha
        Paths.writeJSON(index, to: Paths.indexFile)
        rebuild()
    }

    /// Fetches one file now (e.g. after a 409) and updates the cache.
    func fetch(_ path: String) async throws -> (Data, Int?) {
        let client = try await connection.client()
        let changes = try await client.changes(since: index.rev, wait: 0)
        for f in changes.files { index.files[f.path] = FileEntry(rev: f.rev, sha256: f.sha256, size: f.size, deleted: f.deleted) }
        index.rev = max(index.rev, changes.files.count >= 5000 ? (changes.files.map(\.rev).max() ?? index.rev) : changes.rev)
        guard let data = try await client.file(path) else { return (Data(), nil) }
        let url = Self.cacheURL(path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        index.cached[path] = HubSecurity.sha256Hex(data)
        Paths.writeJSON(index, to: Paths.indexFile)
        rebuild()
        return (data, index.files[path]?.rev)
    }

    // MARK: Mutations

    /// Read-modify-write of one hub file with optimistic locking: PUT with If-Match; on 409 the
    /// current version is fetched and the change applied again.
    func update(_ path: String, _ transform: (Data?) throws -> Data?) async throws {
        var current = data(path: path)
        var rev = rev(of: path)
        let client = try await connection.client()
        for attempt in 0..<4 {
            guard let updated = try transform(current) else { return }
            do {
                let newRev = try await client.put(path, data: updated, ifMatch: rev)
                storeLocal(path, data: updated, rev: newRev)
                return
            } catch HubError.conflict {
                if attempt == 3 { throw HubError.conflict(nil) }
                let fresh = try? await fetch(path)
                current = fresh.flatMap { $0.0.isEmpty ? nil : $0.0 }
                rev = fresh?.1
            }
        }
    }

    /// Mutates a JSON object file (meta.json, tasks.json …) and writes it back.
    func updateJSON(_ path: String, create: [String: Any]? = nil, _ change: @escaping (inout [String: Any]) -> Void) async throws {
        try await update(path) { data in
            var root: [String: Any]
            if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { root = obj }
            else if let create { root = create }
            else { throw HubError.badResponse }
            change(&root)
            return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys])
        }
    }

    /// Downloads any file (e.g. an inbox screenshot) into the cache once.
    func file(_ path: String) async throws -> URL {
        let url = Self.cacheURL(path)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let client = try await connection.client()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await client.download(path, to: url)
        return url
    }

    /// Uploads a new file (no locking).
    func upload(_ path: String, data: Data) async throws {
        let rev = try await connection.client().put(path, data: data, ifMatch: nil)
        storeLocal(path, data: data, rev: rev)
    }

    func deleteRecording(_ base: String) async throws {
        let client = try await connection.client()
        try await client.deleteRecording(base)
        for (path, _) in index.files where path.hasPrefix("recordings/\(base).") {
            index.files[path]?.deleted = true
            try? FileManager.default.removeItem(at: Self.cacheURL(path))
            index.cached[path] = nil
        }
        Paths.writeJSON(index, to: Paths.indexFile)
        rebuild()
    }

    /// Downloads the audio of a hub recording into the cache (once).
    func audio(for meta: RecordingMeta) async throws -> URL {
        if let url = cachedAudio(meta) { return url }
        let client = try await connection.client()
        let path = "recordings/" + meta.audio
        let url = Self.cacheURL(path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await client.download(path, to: url)
        return url
    }

    /// Forget everything cached (after unpairing).
    func clear() {
        stopSync()
        try? FileManager.default.removeItem(at: Paths.cache)
        try? FileManager.default.removeItem(at: Paths.indexFile)
        index = Index()
        rebuild()
    }
}
