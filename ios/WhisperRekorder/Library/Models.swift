import Foundation

// Same files and JSON keys as the Mac / GNOME library (see hub/API.md).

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
    var durationSeconds: Double
    var kind: RecordingKind?
    var folder: String?

    enum CodingKeys: String, CodingKey {
        case title, source, created, audio, kind, folder
        case durationSeconds = "duration_seconds"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = (try? c.decode(String.self, forKey: .title)) ?? "Aufnahme"
        source = (try? c.decode(String.self, forKey: .source)) ?? ""
        created = (try? c.decode(String.self, forKey: .created)) ?? ""
        audio = (try? c.decode(String.self, forKey: .audio)) ?? ""
        durationSeconds = (try? c.decode(Double.self, forKey: .durationSeconds)) ?? 0
        kind = try? c.decode(RecordingKind.self, forKey: .kind)
        folder = try? c.decode(String.self, forKey: .folder)
    }
}

nonisolated struct RecordingNote: Codable, Hashable, Sendable {
    var label: String
    var focus: String
    var created: String
    var text: String

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = (try? c.decode(String.self, forKey: .label)) ?? ""
        focus = (try? c.decode(String.self, forKey: .focus)) ?? ""
        created = (try? c.decode(String.self, forKey: .created)) ?? ""
        text = (try? c.decode(String.self, forKey: .text)) ?? ""
    }

    init(label: String, focus: String, created: String, text: String) {
        self.label = label; self.focus = focus; self.created = created; self.text = text
    }

    /// Display label (Mac `NotePresetDef.displayLabel`).
    var displayLabel: String {
        if label == "Action-Items" { return "Aufgaben" }
        if !label.isEmpty && label != "Notiz" { return label }
        let presets = ["die wichtigsten Inhalte und Kernaussagen — als kompakte Zusammenfassung": "Zusammenfassung"]
        if let p = presets[focus] { return p }
        let t = text.lowercased()
        if t.contains("protokoll") { return "Protokoll" }
        if t.contains("action-item") || t.contains("aufgaben") { return "Aufgaben" }
        if t.contains("lernnotizen") || t.contains("prüfungsrelevant") { return "Vorlesungsnotizen" }
        return "Zusammenfassung"
    }

    var symbol: String {
        switch displayLabel {
        case "Zusammenfassung": "text.alignleft"
        case "Protokoll": "list.bullet.clipboard"
        case "Vorlesungsnotizen": "book"
        case "Aufgaben": "checklist"
        default: "sparkles"
        }
    }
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

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        q = (try? c.decode(String.self, forKey: .q)) ?? ""
        a = (try? c.decode(String.self, forKey: .a)) ?? ""
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        at = (try? c.decode(String.self, forKey: .at)) ?? ""
    }
}

nonisolated struct TranscribeProgress: Codable, Hashable, Sendable {
    var status: String
    var percent: Double?
    var secondsDone: Double?
    var duration: Double?
    var model: String?

    enum CodingKeys: String, CodingKey {
        case status, percent, duration, model
        case secondsDone = "seconds_done"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = (try? c.decode(String.self, forKey: .status)) ?? ""
        percent = try? c.decode(Double.self, forKey: .percent)
        secondsDone = try? c.decode(Double.self, forKey: .secondsDone)
        duration = try? c.decode(Double.self, forKey: .duration)
        model = try? c.decode(String.self, forKey: .model)
    }

    /// 0…1 if known.
    var fraction: Double? {
        if let percent { return min(1, max(0, percent / 100)) }
        if let s = secondsDone, let d = duration, d > 0 { return min(1, s / d) }
        return nil
    }
}

// MARK: - Tasks (same keys as the Mac `TaskItem`)

nonisolated struct TaskChat: Hashable, Sendable {
    var q: String
    var title: String
    var a: String
    var at: String
}

/// One task as stored in `tasks.json`, `<base>.tasks.json` or `inbox/<id>.json`. Writes go through the
/// raw JSON so unknown keys survive.
nonisolated struct TaskItem: Hashable, Sendable {
    var task: String
    var priority: String?
    var mine: Bool?
    var owner: String?
    var from: String?
    var due: String?
    var dueDate: String?
    var time: String?
    var done: Bool?
    var order: Int?
    var note: String?
    var chat: [TaskChat]
    var edited: Bool?
    var created: String?

    init(_ d: [String: Any]) {
        func s(_ k: String) -> String? { d[k] as? String }
        task = s("task") ?? ""
        priority = s("priority"); mine = d["mine"] as? Bool; owner = s("owner"); from = s("from")
        due = s("due"); dueDate = s("due_date"); time = s("time"); done = d["done"] as? Bool
        order = (d["order"] as? NSNumber)?.intValue; note = s("note"); edited = d["edited"] as? Bool; created = s("created")
        chat = ((d["chat"] as? [[String: Any]]) ?? []).map {
            TaskChat(q: $0["q"] as? String ?? "", title: $0["title"] as? String ?? "", a: $0["a"] as? String ?? "", at: $0["at"] as? String ?? "")
        }
    }

    var isMine: Bool { mine ?? true }
    var isDone: Bool { done ?? false }
    var prio: String { ["hoch", "mittel", "niedrig"].contains(priority ?? "") ? priority! : "mittel" }
    var prioRank: Int { prio == "hoch" ? 0 : prio == "niedrig" ? 2 : 1 }

    static func list(_ data: Data?) -> [[String: Any]] {
        guard let data, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        return root["tasks"] as? [[String: Any]] ?? []
    }
}

nonisolated struct InboxListEntry: Hashable, Sendable {
    var task: String
    var status: String
    var order: Int?
    var dueDate: String?

    init(_ d: [String: Any]) {
        task = d["task"] as? String ?? ""; status = d["status"] as? String ?? ""
        order = (d["order"] as? NSNumber)?.intValue; dueDate = d["due_date"] as? String
    }
}

nonisolated struct InboxItem: Sendable {
    var id: String
    var created: String
    var title: String
    var text: String
    var image: String
    var imageText: String
    var summary: String
    var tasks: [TaskItem]
    var list: [InboxListEntry]

    init?(_ data: Data?) {
        guard let data, let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func s(_ k: String) -> String { d[k] as? String ?? "" }
        id = s("id"); created = s("created"); title = s("title"); text = s("text"); image = s("image")
        imageText = s("image_text"); summary = s("summary")
        tasks = ((d["tasks"] as? [[String: Any]]) ?? []).map(TaskItem.init)
        list = ((d["list"] as? [[String: Any]]) ?? []).map(InboxListEntry.init)
    }
}

// MARK: - Assistant & memory

nonisolated struct AssistantSource: Codable, Hashable, Sendable {
    var n: Int?
    var kind: String
    var ref: String
    var title: String
    var start: Double?
    var created: String?

    init(n: Int?, kind: String, ref: String, title: String, start: Double? = nil) {
        self.n = n; self.kind = kind; self.ref = ref; self.title = title; self.start = start
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        n = try? c.decode(Int.self, forKey: .n)
        kind = (try? c.decode(String.self, forKey: .kind)) ?? ""
        ref = (try? c.decode(String.self, forKey: .ref)) ?? ""
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        start = try? c.decode(Double.self, forKey: .start)
        created = try? c.decode(String.self, forKey: .created)
    }
}

nonisolated struct AssistantEntry: Codable, Hashable, Sendable {
    var q: String
    var a: String
    var sources: [AssistantSource]
    var at: String

    init(q: String, a: String, sources: [AssistantSource], at: String) {
        self.q = q; self.a = a; self.sources = sources; self.at = at
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        q = (try? c.decode(String.self, forKey: .q)) ?? ""
        a = (try? c.decode(String.self, forKey: .a)) ?? ""
        sources = (try? c.decode([AssistantSource].self, forKey: .sources)) ?? []
        at = (try? c.decode(String.self, forKey: .at)) ?? ""
    }
}

nonisolated struct MemoryFact: Identifiable, Hashable, Sendable {
    var id: String
    /// The id exactly as it appears in facts.json (number or string), for `forget_fact`.
    var rawID: String
    var isNumeric: Bool
    var subject: String
    var text: String
    var updated: String

    static func parse(_ data: Data?) -> [MemoryFact] {
        guard let data, let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return list.compactMap { d in
            let numeric = d["id"] is NSNumber && !(d["id"] is String)
            let id = (d["id"] as? String) ?? (d["id"] as? NSNumber)?.stringValue ?? ""
            guard !id.isEmpty else { return nil }
            return MemoryFact(id: id, rawID: id, isNumeric: numeric, subject: d["subject"] as? String ?? "",
                              text: d["text"] as? String ?? "", updated: d["updated"] as? String ?? "")
        }
    }
}

// MARK: - Hub API responses

nonisolated struct HubHealth: Codable, Sendable, Hashable {
    struct Worker: Codable, Sendable, Hashable { var name: String; var speed: Double?; var online: Bool }
    var ok: Bool
    var version: String
    var rev: Int
    var workers: [Worker]

    /// A laptop worker (not the NAS fallback) is online – needed for asks and post steps.
    var laptopOnline: Bool { workers.contains { $0.online && $0.name != "hub" } }
}

nonisolated struct HubChanges: Codable, Sendable {
    struct File: Codable, Sendable { var path: String; var rev: Int; var sha256: String; var size: Int; var deleted: Bool }
    var rev: Int
    var files: [File]
}

nonisolated struct HubJob: Codable, Sendable {
    var id: Int
    var kind: String
    var base: String
    var status: String
    var worker: String?
    var error: String?
}

nonisolated struct PairResponse: Codable, Sendable { var token: String; var deviceId: String
    enum CodingKeys: String, CodingKey { case token; case deviceId = "device_id" }
}

nonisolated struct CreateRecordingResponse: Codable, Sendable { var base: String; var rev: Int?; var jobId: Int?
    enum CodingKeys: String, CodingKey { case base, rev; case jobId = "job_id" }
}
