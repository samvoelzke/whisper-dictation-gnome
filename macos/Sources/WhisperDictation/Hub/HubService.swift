import CryptoKit
import Foundation
import Observation

// Two-way mirror of the library with the Whisper Hub, plus the worker that takes jobs
// (transcribe / post / ask) for recordings uploaded from the iPhone or other machines.

/// File-level sync state, persisted in Application Support/hub-state.json.
actor HubSyncEngine {
    struct Entry: Codable { var rev: Int; var sha: String; var size: Int; var mtime: Double }
    struct State: Codable { var rev = 0; var files: [String: Entry] = [:] }

    private var state: State
    private static var stateURL: URL { AppPaths.support.appending(path: "hub-state.json") }

    init() {
        state = (try? JSONDecoder().decode(State.self, from: Data(contentsOf: Self.stateURL))) ?? State()
    }

    func reset() {
        state = State()
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: Self.stateURL, options: .atomic) }
    }

    // MARK: Paths

    static func localURL(_ path: String) -> URL? {
        let parts = path.split(separator: "/", maxSplits: 1).map(String.init)
        if parts.count == 2, parts[1].contains("/") == false {
            switch parts[0] {
            case "recordings": return AppPaths.recordings.appending(path: parts[1])
            case "inbox": return AppPaths.inbox.appending(path: parts[1])
            default: return nil
            }
        }
        switch path {
        case "tasks.json": return AppPaths.tasksFile
        case "assistant.json": return AppPaths.assistantFile
        case "memory/facts.json": return AppPaths.memoryFactsExport
        default: return nil
        }
    }

    static func syncable(_ name: String) -> Bool {
        !name.hasPrefix(".") && !name.hasSuffix(".part") && !name.contains(".conflict-")
    }

    /// Every local file that belongs on the hub, minus recordings that are still being written.
    static func localPaths(skipBases: Set<String>) -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        for name in (try? fm.contentsOfDirectory(atPath: AppPaths.recordings.path)) ?? [] where syncable(name) {
            let base = name.components(separatedBy: ".").first ?? name
            if skipBases.contains(base) || name.hasSuffix(".caf") { continue }
            out.append("recordings/\(name)")
        }
        for name in (try? fm.contentsOfDirectory(atPath: AppPaths.inbox.path)) ?? [] where syncable(name) {
            out.append("inbox/\(name)")
        }
        if fm.fileExists(atPath: AppPaths.tasksFile.path) { out.append("tasks.json") }
        if fm.fileExists(atPath: AppPaths.assistantFile.path) { out.append("assistant.json") }
        if fm.fileExists(atPath: AppPaths.memoryFactsExport.path) { out.append("memory/facts.json") }
        return out
    }

    /// SHA-256 with a size+mtime cache, so unchanged audio is never re-hashed.
    private func info(_ path: String, _ url: URL) -> (sha: String, size: Int, mtime: Double)? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (a[.size] as? NSNumber)?.intValue, let m = a[.modificationDate] as? Date else { return nil }
        let mtime = m.timeIntervalSince1970
        if let e = state.files[path], e.size == size, e.mtime == mtime { return (e.sha, size, mtime) }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), size, mtime)
    }

    private func record(_ path: String, rev: Int, url: URL) {
        if let i = info(path, url) { state.files[path] = Entry(rev: rev, sha: i.sha, size: i.size, mtime: i.mtime) }
    }

    private func keepConflictCopy(_ url: URL) {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let copy = url.deletingLastPathComponent().appending(path: url.lastPathComponent + ".conflict-" + f.string(from: .now))
        try? FileManager.default.copyItem(at: url, to: copy)
        LogFileWriter.append("[warn] Heimserver: Konflikt bei \(url.lastPathComponent) – Server-Fassung übernommen, lokale als \(copy.lastPathComponent) behalten\n")
    }

    // MARK: Pull / push

    /// Applies remote changes. Returns the number of local files that changed.
    func pull(_ client: HubClient, wait: Int) async throws -> Int {
        var changed = 0
        var firstPage = true
        while true {
            let (rev, files) = try await client.changes(since: state.rev, wait: firstPage ? wait : 0)
            firstPage = false
            for f in files {
                guard let url = Self.localURL(f.path) else { continue }
                let local = FileManager.default.fileExists(atPath: url.path) ? info(f.path, url) : nil
                let known = state.files[f.path]
                if f.deleted {
                    if let local, known == nil || local.sha == known?.sha {
                        try? FileManager.default.removeItem(at: url)
                        changed += 1
                    }
                    state.files[f.path] = nil
                    continue
                }
                if let local, local.sha == f.sha256 {
                    state.files[f.path] = Entry(rev: f.rev, sha: local.sha, size: local.size, mtime: local.mtime)
                    continue
                }
                if let local, local.sha != known?.sha { keepConflictCopy(url) }
                let data = try await client.download(f.path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                record(f.path, rev: f.rev, url: url)
                changed += 1
            }
            state.rev = max(state.rev, files.map(\.rev).max() ?? rev)
            save()
            if files.count < 5000 { break }
        }
        return changed
    }

    /// Uploads local changes and deletions. Returns the number of files sent.
    func push(_ client: HubClient, skipBases: Set<String>) async throws -> Int {
        var sent = 0
        let paths = Self.localPaths(skipBases: skipBases)
        for path in paths {
            guard let url = Self.localURL(path), let local = info(path, url) else { continue }
            let known = state.files[path]
            if known?.sha == local.sha {
                state.files[path]?.mtime = local.mtime
                continue
            }
            let data = try Data(contentsOf: url)
            if let rev = try await client.upload(path, data: data, ifMatch: known?.rev) {
                state.files[path] = Entry(rev: rev, sha: local.sha, size: local.size, mtime: local.mtime)
                sent += 1
            } else {
                // Someone else changed it first: server wins, keep ours as a copy.
                keepConflictCopy(url)
                let remote = try await client.download(path)
                try remote.write(to: url, options: .atomic)
                state.files[path] = nil
            }
            save()
        }
        // Local deletions (only files that were in sync before).
        let present = Set(paths)
        for (path, _) in state.files where !present.contains(path) {
            guard let url = Self.localURL(path), !FileManager.default.fileExists(atPath: url.path) else { continue }
            let base = path.split(separator: "/").last.map { String($0).components(separatedBy: ".").first ?? "" } ?? ""
            if skipBases.contains(base) { continue }
            try await client.delete(path)
            state.files[path] = nil
            sent += 1
        }
        save()
        return sent
    }
}

@Observable
final class HubService {
    static let shared = HubService()

    enum Status: Equatable { case off, connecting, online, offline(String) }

    private(set) var status: Status = .off
    private(set) var lastSync: Date?
    private(set) var workers: [(name: String, speed: Double, online: Bool)] = []
    private(set) var currentJob: String?
    private(set) var syncing = false

    @ObservationIgnored let engine = HubSyncEngine()
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var workerTask: Task<Void, Never>?
    private let log = LogStore.shared

    private init() {}

    var config: AppConfig { ConfigStore.shared.config }
    var isPaired: Bool { !config.hubHost.isEmpty && !config.hubFingerprint.isEmpty && HubKeychain.load() != nil }

    // MARK: Lifecycle

    func start() {
        stop()
        guard config.hubEnabled, isPaired else { status = .off; return }
        status = .connecting
        Task { await exportFacts() }
        syncTask = Task { [weak self] in await self?.syncLoop() }
        if config.hubWorker { workerTask = Task { [weak self] in await self?.workerLoop() } }
    }

    func stop() {
        syncTask?.cancel(); syncTask = nil
        workerTask?.cancel(); workerTask = nil
        status = .off
    }

    /// Run a sync round now (after local changes).
    func syncSoon() {
        guard config.hubEnabled, config.hubSync else { return }
        Task { try? await syncNow() }
    }

    // MARK: Pairing

    func pair(link: String) async throws {
        guard let (endpoint, code) = HubEndpoint.parse(link: link) else { throw HubError.badLink }
        try await pair(endpoint: endpoint, code: code)
    }

    func pair(endpoint: HubEndpoint, code: String) async throws {
        let client = try HubClient(endpoint: endpoint, token: nil)
        let name = config.hubDeviceName.isEmpty ? (Host.current().localizedName ?? "Mac") : config.hubDeviceName
        let token = try await client.pair(code: code.trimmingCharacters(in: .whitespaces), device: name)
        HubKeychain.save(token)
        var c = ConfigStore.shared.config
        c.hubHost = endpoint.host; c.hubPort = endpoint.port; c.hubFingerprint = endpoint.fingerprint
        c.hubEnabled = true; c.hubDeviceName = name
        ConfigStore.shared.config = c
        await engine.reset()
        log.info("Mit Heimserver \(endpoint.host) gekoppelt als „\(name)“")
        start()
    }

    func unpair() {
        stop()
        HubKeychain.delete()
        var c = ConfigStore.shared.config
        c.hubEnabled = false; c.hubFingerprint = ""
        ConfigStore.shared.config = c
        Task { await engine.reset() }
        log.info("Vom Heimserver entkoppelt")
    }

    // MARK: Sync

    private var skipBases: Set<String> {
        var s = Set<String>()
        if let b = RecorderController.shared.active?.base { s.insert(b) }
        for (base, job) in RecorderController.shared.jobs where job.kind == .transcribe { s.insert(base) }
        return s
    }

    func syncNow(wait: Int = 0) async throws {
        guard let client = HubClient.current() else { throw HubError.notPaired }
        syncing = true
        defer { syncing = false }
        let pulled = try await engine.pull(client, wait: wait)
        let pushed = config.hubSync ? try await engine.push(client, skipBases: skipBases) : 0
        if pulled > 0 {
            RecordingLibrary.shared.reload()
            TaskStore.shared.reload()
        }
        if pulled + pushed > 0 { log.info("Heimserver-Abgleich: \(pulled) geholt, \(pushed) gesendet") }
        lastSync = .now
    }

    private func syncLoop() async {
        var backoff = 5.0
        while !Task.isCancelled {
            guard let client = HubClient.current() else { status = .off; return }
            do {
                if let h = try? await client.health(), let list = h["workers"] as? [[String: Any]] {
                    workers = list.map { ($0["name"] as? String ?? "?", $0["speed"] as? Double ?? 0, $0["online"] as? Bool ?? false) }
                }
                if config.hubSync { try await syncNow(wait: 15) } else { _ = try await client.health() }
                status = .online
                backoff = 5
                if !config.hubSync { try? await Task.sleep(for: .seconds(20)) }
            } catch {
                status = .offline(error.localizedDescription)
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(backoff * 2, 120)
            }
        }
    }

    // MARK: Memory export

    /// Publishes the learned facts as memory/facts.json (read-only view for the iPhone).
    func exportFacts() async {
        let facts = await Memory.shared.allFacts()
        let list = facts.map { ["id": String($0.id), "subject": $0.subject, "text": $0.text, "updated": $0.updated] }
        guard let data = try? JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .sortedKeys]) else { return }
        if (try? Data(contentsOf: AppPaths.memoryFactsExport)) != data {
            try? data.write(to: AppPaths.memoryFactsExport, options: .atomic)
        }
    }

    // MARK: Worker

    /// Rough speed of this Mac relative to real time (used by the hub to pick the fastest worker).
    var speed: Double {
        let m = config.recorderModel
        if m.contains("turbo") { return 7 }
        if m.contains("947MB") { return 2.8 }
        if m.contains("large") { return 0.9 }
        return 5
    }

    private func workerLoop() async {
        let name = (config.hubDeviceName.isEmpty ? (Host.current().localizedName ?? "Mac") : config.hubDeviceName)
        while !Task.isCancelled {
            guard config.hubWorker, let client = HubClient.current() else { return }
            do {
                // Don't take outside work while recording or transcribing locally.
                let busy = RecorderController.shared.isRecording || RecorderController.shared.jobs.contains { $0.value.kind == .transcribe }
                if !busy, let job = try await client.claim(worker: name, kinds: ["transcribe", "post", "ask", "assistant", "inbox",
                                                                              "task_ask", "forget_fact", "memory_learn"], speed: speed) {
                    await run(job, client: client)
                    continue
                }
            } catch {
                log.warn("Heimserver-Rechner: \(error.localizedDescription)")
            }
            try? await Task.sleep(for: .seconds(10))
        }
    }

    private func run(_ job: HubJob, client: HubClient) async {
        let base = job.base
        let recorder = RecorderController.shared
        currentJob = "\(job.kind): \(RecordingLibrary.readMeta(base)?.title ?? base)"
        log.info("Heimserver-Auftrag \(job.id) übernommen: \(job.kind) \(base)")
        defer { currentJob = nil }
        let heartbeat = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                try? await client.heartbeat(job.id)
            }
        }
        defer { heartbeat.cancel() }
        do {
            try await syncNow()
            switch job.kind {
            case "transcribe":
                guard RecordingLibrary.audioURL(base) != nil else { throw HubError.http(404, "Audio fehlt") }
                recorder.transcribe(base, restart: true)
                while recorder.jobs[base] != nil { try await Task.sleep(for: .seconds(2)) }
                guard RecordingLibrary.readProgress(base)?.status == "done" else { throw HubError.http(500, "Transkription fehlgeschlagen") }
                try await syncNow()
                try await client.done(job.id, postDone: true)
            case "post":
                await recorder.postProcess(base)
                try await syncNow()
                try await client.done(job.id, postDone: true)
            case "ask":
                let question = job.params?["question"] ?? ""
                guard !question.isEmpty else { throw HubError.http(400, "Frage fehlt") }
                _ = await recorder.ask(base, question: question, title: job.params?["title"] ?? "")
                try await syncNow()
                try await client.done(job.id, postDone: true)
            case "assistant":
                let question = job.params?["question"] ?? ""
                guard !question.isEmpty else { throw HubError.http(400, "Frage fehlt") }
                let entry = try await AssistantService.answer(question, client: LLMClient.current, passages: config.memoryPassages)
                await exportFacts()
                try await syncNow()
                let encoded = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(entry))) as? [String: Any] ?? [:]
                try await client.done(job.id, postDone: true, result: ["entry": encoded])
            case "inbox":
                var image: URL?
                if let path = job.params?["image"], !path.isEmpty {
                    let data = try await client.download(path)
                    let tmp = FileManager.default.temporaryDirectory.appending(path: "hub-\(UUID().uuidString).\((path as NSString).pathExtension.isEmpty ? "png" : (path as NSString).pathExtension)")
                    try data.write(to: tmp)
                    image = tmp
                }
                let r = try await TaskStore.shared.inboxAdd(text: job.params?["text"] ?? "", image: image)
                if let image { try? FileManager.default.removeItem(at: image) }
                try await syncNow()
                let list = r.list.map { ["task": $0.task, "status": $0.status, "order": $0.order ?? 0, "due_date": $0.dueDate ?? ""] as [String: Any] }
                try await client.done(job.id, postDone: true, result: ["id": r.id, "title": r.title, "mine": r.mine,
                                                                        "updated": r.updated, "summary": r.summary, "list": list])
            case "task_ask":
                let id = job.params?["task"] ?? ""
                let question = job.params?["question"] ?? ""
                TaskStore.shared.reload()
                guard var ref = TaskStore.shared.items.first(where: { $0.id == id }), !question.isEmpty else {
                    throw HubError.http(404, "Aufgabe nicht gefunden")
                }
                let answer = try await TaskStore.shared.answer(ref, question: question)
                ref.task.chat = (ref.task.chat ?? []) + [TaskChat(q: question, title: job.params?["title"] ?? "", a: answer, at: RecordingLibrary.nowISO())]
                TaskStore.shared.save(ref)
                try await syncNow()
                try await client.done(job.id, postDone: true, result: ["answer": answer])
            case "forget_fact":
                if let id = Int64(job.params?["id"] ?? "") { await Memory.shared.deleteFact(id) }
                await exportFacts()
                try await syncNow()
                try await client.done(job.id, postDone: true, result: [:])
            case "memory_learn":
                await Memory.shared.syncAndLearn(nil)
                await exportFacts()
                try await syncNow()
                try await client.done(job.id, postDone: true, result: ["facts": await Memory.shared.factCount()])
            default:
                throw HubError.http(400, "Unbekannter Auftrag \(job.kind)")
            }
            log.info("Heimserver-Auftrag \(job.id) erledigt")
        } catch {
            log.warn("Heimserver-Auftrag \(job.id) fehlgeschlagen: \(error.localizedDescription)")
            try? await client.fail(job.id, error: error.localizedDescription)
        }
    }
}
