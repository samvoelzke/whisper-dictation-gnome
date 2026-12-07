import CryptoKit
import Foundation
import NaturalLanguage
import SQLite3

// Long-term memory (GNOME memory.py): every recording, mail, task list and assistant chat is
// chunked into SQLite with FTS5 (BM25) plus embeddings; facts are distilled by the LLM.

nonisolated struct MemoryFact: Identifiable, Hashable, Sendable {
    var id: Int64
    var subject: String
    var text: String
    var sources: String = ""
    var updated: String = ""
}

nonisolated struct MemoryPassage: Hashable, Sendable {
    var chunkID: Int64
    var itemID: String
    var part: String
    var start: Double?
    var speakers: String
    var text: String
    var kind: String
    var ref: String
    var title: String
    var created: String
    var score: Double
}

nonisolated private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Embedding backend: Ollama model if installed, else Apple's on-device German sentence embedding.
nonisolated struct Embedder: Sendable {
    enum Kind: Sendable { case ollama(host: String, model: String), apple }
    let kind: Kind
    var name: String {
        switch kind {
        case .ollama(_, let m): "ollama:\(m)"
        case .apple: "apple-sentence-de"
        }
    }

    static func select(_ cfg: AppConfig) async -> Embedder? {
        guard cfg.memoryEmbeddings else { return nil }
        if let models = try? await OllamaClient(host: cfg.ollamaHost).models() {
            let want = cfg.memoryEmbedModel.split(separator: ":").first.map(String.init) ?? cfg.memoryEmbedModel
            if models.contains(where: { $0.name.split(separator: ":").first.map(String.init) == want }) {
                return Embedder(kind: .ollama(host: cfg.ollamaHost, model: cfg.memoryEmbedModel))
            }
        }
        return NLEmbedding.sentenceEmbedding(for: .german) != nil ? Embedder(kind: .apple) : nil
    }

    func embed(_ texts: [String]) async throws -> [[Float]] {
        switch kind {
        case .ollama(let host, let model):
            guard let url = URL(string: host.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/embed") else { return [] }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 300
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "input": texts])
            let (data, _) = try await URLSession.shared.data(for: request)
            struct R: Decodable { let embeddings: [[Float]] }
            return try JSONDecoder().decode(R.self, from: data).embeddings.map(Self.normalize)
        case .apple:
            guard let e = NLEmbedding.sentenceEmbedding(for: .german) else { return [] }
            return texts.map { t in Self.normalize((e.vector(for: String(t.prefix(2000))) ?? Array(repeating: 0, count: e.dimension)).map(Float.init)) }
        }
    }

    static func normalize(_ v: [Float]) -> [Float] {
        let n = max(v.reduce(0) { $0 + $1 * $1 }.squareRoot(), 1e-9)
        return v.map { $0 / n }
    }
}

actor Memory {
    static let shared = Memory()

    static let chunkWords = 110, chunkStep = 90, perItemCap = 3, rrfK = 60.0, maxFacts = 2000
    static let stopwords: Set<String> = Set("aber alle allem allen aller alles als also am an ander andere anderen auch auf aus bei bin bis bist da dabei damit dann das dass dein deine dem den denn der des dich die dies diese diesem diesen dieser dieses dir doch dort du durch eben eigentlich ein eine einem einen einer eines er es etwas euch euer für genau gerade gibt hab habe haben halt hat hatte hier hin hinter ich ihm ihn ihnen ihr im in indem ins ist ja jede jedem jeden jeder jedes jetzt kann kein keine können mal man manche mein meine mich mir mit muss musste nach nicht nichts noch nun nur ob oder ohne okay schon sehr sein seine sich sie sind so solche soll sollte sondern sonst um und uns unser unter vom von vor war waren warum was weil welche wenn wer werde werden wie wieder will wir wird wo wurde zu zum zur zwar zwischen über".split(separator: " ").map(String.init))

    private var db: OpaquePointer?
    private var embedder: Embedder?
    private var embedderChecked = false
    private var matrix: (ids: [Int64], vecs: [[Float]])?
    private(set) var busy = false

    private init() {}

    // MARK: SQLite plumbing

    private func open() -> OpaquePointer? {
        if let db { return db }
        var handle: OpaquePointer?
        guard sqlite3_open(AppPaths.memoryDB.path, &handle) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(handle, 30_000)
        db = handle
        exec("PRAGMA journal_mode=WAL")
        exec("""
        CREATE TABLE IF NOT EXISTS items(id TEXT PRIMARY KEY, kind TEXT, ref TEXT, title TEXT, created TEXT, sig TEXT, learned TEXT);
        CREATE TABLE IF NOT EXISTS chunks(id INTEGER PRIMARY KEY, item_id TEXT, part TEXT, start REAL, speakers TEXT, text TEXT, vec BLOB);
        CREATE INDEX IF NOT EXISTS chunks_item ON chunks(item_id);
        CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(text, title, tokenize='unicode61 remove_diacritics 2');
        CREATE TABLE IF NOT EXISTS facts(id INTEGER PRIMARY KEY, subject TEXT, text TEXT, sources TEXT, created TEXT, updated TEXT, hits INTEGER DEFAULT 0, vec BLOB);
        CREATE VIRTUAL TABLE IF NOT EXISTS facts_fts USING fts5(subject, text, tokenize='unicode61 remove_diacritics 2');
        CREATE TABLE IF NOT EXISTS kv(k TEXT PRIMARY KEY, v TEXT);
        """)
        return db
    }

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    enum Value { case text(String), int(Int64), real(Double), blob(Data), null }

    private func bind(_ stmt: OpaquePointer?, _ values: [Value]) {
        for (i, v) in values.enumerated() {
            let idx = Int32(i + 1)
            switch v {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT)
            case .int(let n): sqlite3_bind_int64(stmt, idx, n)
            case .real(let d): sqlite3_bind_double(stmt, idx, d)
            case .blob(let data): _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(data.count), SQLITE_TRANSIENT) }
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }
    }

    @discardableResult
    private func run(_ sql: String, _ values: [Value] = []) -> Int64 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(open(), sql, -1, &stmt, nil) == SQLITE_OK else { return -1 }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, values)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { return -1 }
        return sqlite3_last_insert_rowid(db)
    }

    private func query(_ sql: String, _ values: [Value] = [], _ row: (OpaquePointer?) -> Void) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(open(), sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, values)
        while sqlite3_step(stmt) == SQLITE_ROW { row(stmt) }
    }

    private func col(_ stmt: OpaquePointer?, _ i: Int32) -> String {
        sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
    }

    private func vecData(_ v: [Float]) -> Data { v.withUnsafeBufferPointer { Data(buffer: $0) } }

    private func vecFrom(_ stmt: OpaquePointer?, _ i: Int32) -> [Float]? {
        guard let p = sqlite3_column_blob(stmt, i) else { return nil }
        let n = Int(sqlite3_column_bytes(stmt, i)) / 4
        guard n > 0 else { return nil }
        return Array(UnsafeBufferPointer(start: p.assumingMemoryBound(to: Float.self), count: n))
    }

    // MARK: Chunking

    struct Chunk { var part: String; var start: Double?; var speakers: String; var text: String }

    static func chunkTranscript(_ text: String) -> [Chunk] {
        var words: [(String, Double, String)] = []
        for p in Transcript.parse(text) {
            let start = p.seconds ?? words.last?.1 ?? 0
            let speaker = p.speaker ?? ""
            for (i, w) in p.body.split(whereSeparator: \.isWhitespace).enumerated() {
                words.append((i == 0 && !speaker.isEmpty ? "\(speaker): \(w)" : String(w), start, speaker))
            }
        }
        var out: [Chunk] = []
        var s = 0
        while s < words.count {
            let window = words[s..<min(words.count, s + chunkWords)]
            out.append(Chunk(part: "transcript", start: window.first?.1,
                             speakers: Set(window.map(\.2).filter { !$0.isEmpty }).sorted().joined(separator: ", "),
                             text: window.map(\.0).joined(separator: " ")))
            if s + chunkWords >= words.count { break }
            s += chunkStep
        }
        return out
    }

    static func chunkPlain(_ text: String, part: String) -> [Chunk] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        return stride(from: 0, to: words.count, by: chunkStep).map {
            Chunk(part: part, start: nil, speakers: "", text: words[$0..<min(words.count, $0 + chunkWords)].joined(separator: " "))
        }
    }

    static func tasksText(_ tasks: [TaskItem]) -> String {
        tasks.map { t in
            var bits = [t.task.trimmingCharacters(in: .whitespaces)]
            if let f = t.from, !f.isEmpty { bits.append("von \(f)") }
            if let o = t.owner, !o.isEmpty, !t.isMine { bits.append("macht \(o)") }
            if let d = t.due, !d.isEmpty { bits.append("bis \(d)") }
            bits.append(t.isDone ? "erledigt" : "offen")
            return "- " + bits.filter { !$0.isEmpty }.joined(separator: ", ")
        }.joined(separator: "\n")
    }

    // MARK: Sources

    struct Source { var id: String; var kind: String; var ref: String; var title: String; var created: String; var paths: [URL]; var build: () -> [Chunk] }

    static func signature(_ paths: [URL]) -> String {
        var s = ""
        for p in paths {
            if let a = try? FileManager.default.attributesOfItem(atPath: p.path), let size = a[.size] as? Int, let m = a[.modificationDate] as? Date {
                s += "\(p.lastPathComponent):\(size):\(Int(m.timeIntervalSince1970))"
            } else { s += "\(p.lastPathComponent):-" }
        }
        return Insecure.SHA1.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func sources() -> [Source] {
        var out: [Source] = []
        for rec in RecordingLibrary.shared_recordingsSnapshot() {
            let b = rec.base
            let paths = ["meta.json", "txt", "notes.json", "summary.md", "tasks.json", "chat.json"].map { RecordingLibrary.url(b, $0) }
            out.append(Source(id: "rec:\(b)", kind: "recording", ref: b, title: rec.title, created: rec.created, paths: paths) {
                var chunks = chunkTranscript(RecordingLibrary.transcript(b))
                if let data = try? Data(contentsOf: RecordingLibrary.url(b, "notes.json")),
                   let notes = try? JSONDecoder().decode([RecordingNote].self, from: data) {
                    for n in notes where !n.text.isEmpty { chunks += chunkPlain("\(n.label.isEmpty ? "Notiz" : n.label): \(n.text)", part: "note") }
                }
                if let legacy = try? String(contentsOf: RecordingLibrary.url(b, "summary.md"), encoding: .utf8) { chunks += chunkPlain(legacy, part: "note") }
                if let f = TaskStore.readTaskFile(RecordingLibrary.url(b, "tasks.json")), !f.tasks.isEmpty {
                    chunks += chunkPlain("Aufgaben: " + tasksText(f.tasks), part: "tasks")
                }
                for c in RecordingLibrary.readChat(b) where !c.a.isEmpty { chunks += chunkPlain("Frage: \(c.q)\nAntwort: \(c.a)", part: "chat") }
                return chunks
            })
        }
        for id in TaskStore.inboxIDs() {
            guard let item = TaskStore.readInbox(id) else { continue }
            out.append(Source(id: "inbox:\(id)", kind: "inbox", ref: id, title: item.title.isEmpty ? "Nachricht" : item.title,
                              created: item.created, paths: [AppPaths.inbox.appending(path: "\(id).json")]) {
                chunkPlain("\(item.title)\n\(item.text)\n\(item.imageText)\nAufgaben:\n\(tasksText(item.tasks))", part: "inbox")
            })
        }
        if FileManager.default.fileExists(atPath: AppPaths.tasksFile.path) {
            out.append(Source(id: "tasks:manual", kind: "tasks", ref: "", title: "Eigene Aufgaben", created: "", paths: [AppPaths.tasksFile]) {
                chunkPlain("Eigene Aufgaben: " + tasksText(TaskStore.readTaskFile(AppPaths.tasksFile)?.tasks ?? []), part: "tasks")
            })
        }
        if FileManager.default.fileExists(atPath: AppPaths.assistantFile.path) {
            out.append(Source(id: "assistant", kind: "assistant", ref: "", title: "Assistent", created: "", paths: [AppPaths.assistantFile]) {
                AssistantHistory.load().filter { !$0.a.isEmpty }.flatMap { chunkPlain("[\($0.at.prefix(10))] Frage: \($0.q)\nAntwort: \($0.a)", part: "assistant") }
            })
        }
        return out
    }

    // MARK: Sync

    private func ensureEmbedder() async {
        guard !embedderChecked else { return }
        embedderChecked = true
        embedder = await Embedder.select(await MainActor.run { ConfigStore.shared.config })
    }

    /// Re-check the embedding backend on the next sync (e.g. after Ollama started).
    func resetEmbedder() { embedderChecked = false; embedder = nil; matrix = nil }

    @discardableResult
    func sync() async -> Int {
        guard open() != nil else { return 0 }
        await ensureEmbedder()
        var existing: [String: (sig: String, learned: String)] = [:]
        query("SELECT id, sig, learned FROM items") { existing[col($0, 0)] = (col($0, 1), col($0, 2)) }
        var seen = Set<String>()
        var changed = 0
        for src in Self.sources() {
            seen.insert(src.id)
            let sig = Self.signature(src.paths)
            if existing[src.id]?.sig == sig { continue }
            let chunks = src.build()
            exec("BEGIN")
            deleteChunks(src.id)
            run("INSERT OR REPLACE INTO items(id, kind, ref, title, created, sig, learned) VALUES(?,?,?,?,?,?,?)",
                [.text(src.id), .text(src.kind), .text(src.ref), .text(src.title), .text(src.created), .text(sig),
                 existing[src.id].map { .text($0.learned) } ?? .null])
            for c in chunks {
                let id = run("INSERT INTO chunks(item_id, part, start, speakers, text) VALUES(?,?,?,?,?)",
                             [.text(src.id), .text(c.part), c.start.map { .real($0) } ?? .null, .text(c.speakers), .text(c.text)])
                run("INSERT INTO chunks_fts(rowid, text, title) VALUES(?,?,?)", [.int(id), .text(c.text), .text(src.title)])
            }
            exec("COMMIT")
            changed += 1
        }
        for id in existing.keys where !seen.contains(id) {
            deleteChunks(id)
            run("DELETE FROM items WHERE id=?", [.text(id)])
            changed += 1
        }
        let embedded = await embedMissing()
        if changed > 0 || embedded > 0 { matrix = nil }
        return changed
    }

    private func deleteChunks(_ itemID: String) {
        run("DELETE FROM chunks_fts WHERE rowid IN (SELECT id FROM chunks WHERE item_id=?)", [.text(itemID)])
        run("DELETE FROM chunks WHERE item_id=?", [.text(itemID)])
    }

    private func embedMissing() async -> Int {
        guard let embedder else { return 0 }
        var stored = ""
        query("SELECT v FROM kv WHERE k='embed_model'") { stored = col($0, 0) }
        if stored != embedder.name {
            run("UPDATE chunks SET vec=NULL"); run("UPDATE facts SET vec=NULL")
            run("INSERT OR REPLACE INTO kv(k, v) VALUES('embed_model', ?)", [.text(embedder.name)])
        }
        var done = 0
        for table in ["chunks", "facts"] {
            while true {
                var batch: [(Int64, String)] = []
                query("SELECT id, text FROM \(table) WHERE vec IS NULL LIMIT 64") { batch.append((sqlite3_column_int64($0, 0), col($0, 1))) }
                guard !batch.isEmpty else { break }
                guard let vecs = try? await embedder.embed(batch.map(\.1)), vecs.count == batch.count else {
                    LogFileWriter.append("[warn] Gedächtnis: Vektoren fehlgeschlagen\n")
                    return done
                }
                exec("BEGIN")
                for (row, v) in zip(batch, vecs) { run("UPDATE \(table) SET vec=? WHERE id=?", [.blob(vecData(v)), .int(row.0)]) }
                exec("COMMIT")
                done += batch.count
            }
        }
        return done
    }

    private func loadMatrix() -> (ids: [Int64], vecs: [[Float]]) {
        if let matrix { return matrix }
        var ids: [Int64] = [], vecs: [[Float]] = []
        query("SELECT id, vec FROM chunks WHERE vec IS NOT NULL ORDER BY id") { s in
            if let v = vecFrom(s, 1) { ids.append(sqlite3_column_int64(s, 0)); vecs.append(v) }
        }
        matrix = (ids, vecs)
        return (ids, vecs)
    }

    // MARK: Search

    static func ftsQuery(_ text: String) -> String? {
        var tokens: [String] = []
        for m in text.lowercased().matches(of: /[\wäöüÄÖÜß]{3,}/) {
            let t = String(m.output)
            if stopwords.contains(t) || tokens.contains(t) { continue }
            tokens.append(t)
            if tokens.count == 12 { break }
        }
        guard !tokens.isEmpty else { return nil }
        return tokens.map { $0.count >= 5 ? "\"\($0)\"*" : "\"\($0)\"" }.joined(separator: " OR ")
    }

    private static func dot(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return -1 }
        var s: Float = 0
        for i in 0..<a.count { s += a[i] * b[i] }
        return s
    }

    func search(_ text: String, k: Int = 10, kinds: Set<String>? = nil, excludeItem: String? = nil, recency: Double = 0.15) async -> [MemoryPassage] {
        guard open() != nil else { return [] }
        var score: [Int64: Double] = [:]
        if let fts = Self.ftsQuery(text) {
            var r = 0
            query("SELECT rowid FROM chunks_fts WHERE chunks_fts MATCH ? ORDER BY bm25(chunks_fts) LIMIT 80", [.text(fts)]) {
                score[sqlite3_column_int64($0, 0), default: 0] += 1 / (Self.rrfK + Double(r)); r += 1
            }
        }
        await ensureEmbedder()
        if let embedder, let q = try? await embedder.embed([text]).first {
            let m = loadMatrix()
            if let first = m.vecs.first, first.count == q.count {
                let sims = m.vecs.enumerated().map { ($0.offset, Self.dot($0.element, q)) }.sorted { $0.1 > $1.1 }.prefix(80)
                for (r, s) in sims.enumerated() { score[m.ids[s.0], default: 0] += 1 / (Self.rrfK + Double(r)) }
            }
        }
        guard !score.isEmpty else { return [] }
        var passages: [MemoryPassage] = []
        let ids = score.keys.map(String.init).joined(separator: ",")
        query("SELECT c.id, c.item_id, c.part, c.start, c.speakers, c.text, i.kind, i.ref, i.title, i.created FROM chunks c JOIN items i ON i.id = c.item_id WHERE c.id IN (\(ids))") { s in
            let id = sqlite3_column_int64(s, 0)
            passages.append(MemoryPassage(chunkID: id, itemID: col(s, 1), part: col(s, 2),
                                          start: sqlite3_column_type(s, 3) == SQLITE_NULL ? nil : sqlite3_column_double(s, 3),
                                          speakers: col(s, 4), text: col(s, 5), kind: col(s, 6), ref: col(s, 7), title: col(s, 8),
                                          created: col(s, 9), score: score[id] ?? 0))
        }
        passages = passages.filter { (kinds == nil || kinds!.contains($0.kind)) && $0.itemID != excludeItem }
        for i in passages.indices {
            if let d = RecordingLibrary.parseCreated(passages[i].created) {
                let age = max(Date().timeIntervalSince(d) / 86400, 0)
                passages[i].score *= 1 + recency * pow(0.5, age / 90)
            }
        }
        passages.sort { $0.score > $1.score }
        var perItem: [String: Int] = [:]
        var out: [MemoryPassage] = []
        for p in passages where (perItem[p.itemID] ?? 0) < Self.perItemCap {
            perItem[p.itemID, default: 0] += 1
            out.append(p)
            if out.count == k { break }
        }
        return out
    }

    func relevantFacts(_ text: String, k: Int = 15) async -> [MemoryFact] {
        guard open() != nil else { return [] }
        var score: [Int64: Double] = [:]
        if let fts = Self.ftsQuery(text) {
            var r = 0
            query("SELECT rowid FROM facts_fts WHERE facts_fts MATCH ? ORDER BY bm25(facts_fts) LIMIT 40", [.text(fts)]) {
                score[sqlite3_column_int64($0, 0), default: 0] += 1 / (Self.rrfK + Double(r)); r += 1
            }
        }
        await ensureEmbedder()
        if let embedder, let q = try? await embedder.embed([text]).first {
            var all: [(Int64, Float)] = []
            query("SELECT id, vec FROM facts WHERE vec IS NOT NULL") { s in
                if let v = vecFrom(s, 1) { all.append((sqlite3_column_int64(s, 0), Self.dot(v, q))) }
            }
            for (r, f) in all.sorted(by: { $0.1 > $1.1 }).prefix(40).enumerated() { score[f.0, default: 0] += 1 / (Self.rrfK + Double(r)) }
        }
        query("SELECT id FROM facts ORDER BY hits DESC, updated DESC LIMIT 6") { score[sqlite3_column_int64($0, 0), default: 0] += 0.5 / Self.rrfK }
        let top = score.sorted { $0.value > $1.value }.prefix(k).map(\.key)
        var out: [MemoryFact] = []
        for id in top {
            query("SELECT id, subject, text, updated FROM facts WHERE id=?", [.int(id)]) { s in
                out.append(MemoryFact(id: sqlite3_column_int64(s, 0), subject: col(s, 1), text: col(s, 2), updated: col(s, 3)))
            }
            run("UPDATE facts SET hits = hits + 1 WHERE id=?", [.int(id)])
        }
        return out
    }

    func allFacts() -> [MemoryFact] {
        guard open() != nil else { return [] }
        var out: [MemoryFact] = []
        query("SELECT id, subject, text, sources, updated FROM facts ORDER BY subject, id") { s in
            out.append(MemoryFact(id: sqlite3_column_int64(s, 0), subject: col(s, 1), text: col(s, 2), sources: col(s, 3), updated: col(s, 4)))
        }
        return out
    }

    /// Adds a fact directly (assistant tool). Returns its id.
    func addFact(subject: String, text: String) async -> Int64 {
        guard open() != nil else { return -1 }
        let now = RecordingLibrary.nowISO()
        let id = run("INSERT INTO facts(subject, text, sources, created, updated) VALUES(?,?,?,?,?)",
                     [.text(String(subject.prefix(60))), .text(text), .text("assistant"), .text(now), .text(now)])
        run("INSERT INTO facts_fts(rowid, subject, text) VALUES(?,?,?)", [.int(id), .text(subject), .text(text)])
        _ = await embedMissing()
        return id
    }

    func deleteFact(_ id: Int64) {
        run("DELETE FROM facts WHERE id=?", [.int(id)])
        run("DELETE FROM facts_fts WHERE rowid=?", [.int(id)])
    }

    nonisolated static func formatPassage(_ i: Int, _ p: MemoryPassage) -> String {
        var place = p.title
        if let s = p.start, p.kind == "recording" { place += " bei " + Transcript.stamp(s) }
        let label = ["recording": "Aufnahme", "inbox": "Nachricht", "assistant": "frueheres Gespraech", "tasks": "Aufgabenliste"][p.kind] ?? p.kind
        return "[Q\(i)] \(label): \(place) (\(p.created.prefix(10)))\n\(p.text)"
    }

    /// Background block for other prompts ("" if nothing relevant).
    func context(for question: String, excluding: String?, passages: Int) async -> String {
        guard await MainActor.run(body: { ConfigStore.shared.config.memoryEnabled }) else { return "" }
        let facts = await relevantFacts(question, k: 8)
        let hits = await search(question, k: passages, excludeItem: excluding)
        guard !facts.isEmpty || !hits.isEmpty else { return "" }
        var lines = ["", "", "Hintergrundwissen aus \(Persona.genitive) Gedaechtnis (nur nutzen, wenn es zur Frage passt; kennzeichne es dann als 'aus anderer Aufnahme/Nachricht'):"]
        lines += facts.map { "- \($0.subject): \($0.text)" }
        lines += hits.enumerated().map { Self.formatPassage($0.offset + 1, $0.element) }
        return lines.joined(separator: "\n")
    }

    // MARK: Learning facts

    static var factsSystem: String { "Du pflegst das Langzeitgedaechtnis eines persoenlichen Arbeits-Assistenten fuer \(Persona.name) (im Text oft 'Ich'). Aus neuem Material ziehst du nur DAUERHAFT nuetzliches Wissen: Personen und ihre Rolle/Beziehung zu \(Persona.name), Firmen, Projekte, Systeme und Werkzeuge, getroffene Entscheidungen, Zustaendigkeiten, wiederkehrende Ablaeufe, feste Termine und Fristen. KEINE Kleinigkeiten aus dem Gespraechsverlauf, keine einmaligen Aufgaben (die werden separat verwaltet), keine Vermutungen. Jeder Fakt ist ein kurzer, eigenstaendiger deutscher Satz mit Namen statt Pronomen. 'subject' ist die Person, Firma oder das Projekt, um das es geht. Wenn ein bekannter Fakt (mit id) sich aendert oder genauer wird, liefere op='update' mit dieser id und dem neuen Text, statt einen neuen anzulegen. Liefere hoechstens 8 Fakten; lieber keinen als einen unwichtigen." }

    static let factsSchema = #"{"type": "object", "properties": {"facts": {"type": "array", "items": {"type": "object", "properties": {"op": {"type": "string", "enum": ["add", "update"]}, "id": {"type": "integer"}, "subject": {"type": "string"}, "text": {"type": "string"}}, "required": ["op", "subject", "text"]}}}, "required": ["facts"]}"#

    private func digest(_ itemID: String, maxWords: Int = 2500) -> (String, String, String) {
        var title = "", created = ""
        query("SELECT title, created FROM items WHERE id=?", [.text(itemID)]) { title = col($0, 0); created = col($0, 1) }
        var rows: [(String, String)] = []
        query("SELECT part, text FROM chunks WHERE item_id=? ORDER BY CASE part WHEN 'note' THEN 0 WHEN 'tasks' THEN 1 WHEN 'inbox' THEN 1 ELSE 2 END, id", [.text(itemID)]) {
            rows.append((col($0, 0), col($0, 1)))
        }
        var out: [String] = []
        var words = 0
        var seenTranscript = false
        for (part, text) in rows {
            var t = text
            if part == "transcript" {
                if seenTranscript { t = t.split(whereSeparator: \.isWhitespace).dropFirst(20).joined(separator: " ") }
                seenTranscript = true
            }
            let n = Transcript.wordCount(t)
            if words + n > maxWords { break }
            out.append(t); words += n
        }
        return (title, created, out.joined(separator: "\n"))
    }

    @discardableResult
    func learn(_ itemID: String) async throws -> Int {
        guard open() != nil else { return 0 }
        let (title, created, text) = digest(itemID)
        guard Transcript.wordCount(text) >= 30 else { return 0 }
        let known = await relevantFacts("\(title)\n\(text.prefix(1500))", k: 25)
        let knownText = known.isEmpty ? "(noch keine)" : known.map { "[id \($0.id)] \($0.subject): \($0.text)" }.joined(separator: "\n")
        let user = "Bekannte Fakten:\n\(knownText)\n\nNeues Material (\(title), \(created.prefix(10))):\n\(text)"
        let client = await MainActor.run { LLMClient.current }
        let json = try await client.chat([.system(Self.factsSystem), .user(user)], temperature: 0.1, timeout: 600, jsonSchema: Self.factsSchema)
        let facts = ((try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["facts"] as? [[String: Any]]) ?? []
        let knownIDs = Set(known.map(\.id))
        let now = RecordingLibrary.nowISO()
        var n = 0
        exec("BEGIN")
        for f in facts.prefix(8) {
            let text = ((f["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let subject = String(((f["subject"] as? String) ?? "").trimmingCharacters(in: .whitespaces).prefix(60))
            if (f["op"] as? String) == "update", let id = (f["id"] as? NSNumber)?.int64Value, knownIDs.contains(id) {
                var sources = ""
                query("SELECT sources FROM facts WHERE id=?", [.int(id)]) { sources = col($0, 0) }
                let merged = Set(sources.split(separator: ",").map(String.init) + [itemID]).filter { !$0.isEmpty }.sorted().joined(separator: ",")
                run("UPDATE facts SET subject=?, text=?, sources=?, updated=?, vec=NULL WHERE id=?",
                    [.text(subject), .text(text), .text(merged), .text(now), .int(id)])
                run("DELETE FROM facts_fts WHERE rowid=?", [.int(id)])
                run("INSERT INTO facts_fts(rowid, subject, text) VALUES(?,?,?)", [.int(id), .text(subject), .text(text)])
            } else {
                var exists = false
                query("SELECT id FROM facts WHERE lower(text)=lower(?)", [.text(text)]) { _ in exists = true }
                if exists { continue }
                let id = run("INSERT INTO facts(subject, text, sources, created, updated) VALUES(?,?,?,?,?)",
                             [.text(subject), .text(text), .text(itemID), .text(now), .text(now)])
                run("INSERT INTO facts_fts(rowid, subject, text) VALUES(?,?,?)", [.int(id), .text(subject), .text(text)])
            }
            n += 1
        }
        run("UPDATE items SET learned=? WHERE id=?", [.text(now), .text(itemID)])
        var total = 0
        query("SELECT COUNT(*) FROM facts") { total = Int(sqlite3_column_int64($0, 0)) }
        if total > Self.maxFacts {
            var drop: [Int64] = []
            query("SELECT id FROM facts ORDER BY hits, updated LIMIT ?", [.int(Int64(total - Self.maxFacts))]) { drop.append(sqlite3_column_int64($0, 0)) }
            for id in drop { deleteFact(id) }
        }
        exec("COMMIT")
        _ = await embedMissing()
        return n
    }

    func unlearnedItems() -> [String] {
        guard open() != nil else { return [] }
        var out: [String] = []
        query("SELECT id FROM items WHERE kind IN ('recording','inbox') AND (learned IS NULL OR learned='') ORDER BY created") { out.append(col($0, 0)) }
        return out
    }

    /// Sync, then learn one item (or the first `maxLearn` unlearned items when `item` is nil).
    func syncAndLearn(_ item: String?, maxLearn: Int = 20) async {
        guard await MainActor.run(body: { ConfigStore.shared.config.memoryEnabled }) else { return }
        while busy { try? await Task.sleep(for: .milliseconds(400)) }
        busy = true
        defer { busy = false }
        await sync()
        let targets = item.map { [$0] } ?? Array(unlearnedItems().prefix(maxLearn))
        for id in targets {
            do { try await learn(id) } catch { LogFileWriter.append("[warn] Gedächtnis lernen (\(id)): \(error.localizedDescription)\n") }
        }
    }

    func factCount() -> Int {
        guard open() != nil else { return 0 }
        var n = 0
        query("SELECT COUNT(*) FROM facts") { n = Int(sqlite3_column_int64($0, 0)) }
        return n
    }
}
