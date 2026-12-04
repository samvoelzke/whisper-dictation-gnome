import AppKit
import Observation

// "Aufgaben": tasks from meetings, pasted mails / to-do lists and own tasks
// (GNOME recorder.py extract_tasks / inbox_add / task_answer + memory.py task sources).

nonisolated struct TaskChat: Codable, Hashable, Sendable {
    var q: String
    var title: String
    var a: String
    var at: String
}

nonisolated struct TaskItem: Codable, Hashable, Sendable {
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
    var chat: [TaskChat]?
    var edited: Bool?
    var confirmedBy: String?
    var created: String?

    enum CodingKeys: String, CodingKey {
        case task, priority, mine, owner, from, due, time, done, order, note, chat, edited, created
        case dueDate = "due_date"
        case confirmedBy = "confirmed_by"
    }

    init(task: String) { self.task = task }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        task = (try? c.decode(String.self, forKey: .task)) ?? ""
        priority = try? c.decode(String.self, forKey: .priority)
        mine = try? c.decode(Bool.self, forKey: .mine)
        owner = try? c.decode(String.self, forKey: .owner)
        from = try? c.decode(String.self, forKey: .from)
        due = try? c.decode(String.self, forKey: .due)
        dueDate = try? c.decode(String.self, forKey: .dueDate)
        time = try? c.decode(String.self, forKey: .time)
        done = try? c.decode(Bool.self, forKey: .done)
        order = try? c.decode(Int.self, forKey: .order)
        note = try? c.decode(String.self, forKey: .note)
        chat = try? c.decode([TaskChat].self, forKey: .chat)
        edited = try? c.decode(Bool.self, forKey: .edited)
        confirmedBy = try? c.decode(String.self, forKey: .confirmedBy)
        created = try? c.decode(String.self, forKey: .created)
    }

    var isMine: Bool { mine ?? true }
    var isDone: Bool { done ?? false }
    var prio: String { ["hoch", "mittel", "niedrig"].contains(priority ?? "") ? priority! : "mittel" }
    var prioRank: Int { prio == "hoch" ? 0 : prio == "niedrig" ? 2 : 1 }
}

nonisolated struct TaskFile: Codable, Sendable {
    var tasks: [TaskItem] = []
    var created: String?
    var provider: String?
}

nonisolated struct InboxListEntry: Codable, Hashable, Sendable {
    var task: String
    var status: String
    var order: Int?
    var dueDate: String?
    var id: String?
    enum CodingKeys: String, CodingKey { case task, status, order, id; case dueDate = "due_date" }
}

nonisolated struct InboxItem: Codable, Sendable {
    var id: String
    var created: String
    var title: String
    var text: String
    var image: String
    var imageText: String
    var summary: String
    var tasks: [TaskItem]
    var list: [InboxListEntry]
    var provider: String
    enum CodingKeys: String, CodingKey {
        case id, created, title, text, image, summary, tasks, list, provider
        case imageText = "image_text"
    }
}

nonisolated enum TaskSource: String, Sendable { case recording, inbox, manual }

/// One task with where it lives.
nonisolated struct TaskRef: Identifiable, Hashable, Sendable {
    var source: TaskSource
    var ref: String
    var title: String
    var created: String
    var index: Int
    var task: TaskItem
    var id: String { "\(prefix)#\(index)" }

    var prefix: String {
        switch source {
        case .recording: "rec:\(ref)"
        case .inbox: "inbox:\(ref)"
        case .manual: "manual"
        }
    }

    var fileURL: URL {
        switch source {
        case .recording: RecordingLibrary.url(ref, "tasks.json")
        case .inbox: AppPaths.inbox.appending(path: "\(ref).json")
        case .manual: AppPaths.tasksFile
        }
    }

    var sourceLabel: String {
        switch source {
        case .recording: title
        case .inbox: "✉ " + title
        case .manual: "Eigene Aufgabe"
        }
    }
}

struct InboxResult: Sendable {
    var id: String
    var title: String
    var mine: Int
    var updated: Int
    var summary: String
    var list: [InboxListEntry]

    var toastText: String {
        var bits: [String] = []
        if mine > 0 { bits.append("\(mine) neue Aufgabe\(mine == 1 ? "" : "n")") }
        if updated > 0 { bits.append("\(updated) bekannte aktualisiert") }
        return (bits.isEmpty ? "Keine Aufgaben gefunden" : bits.joined(separator: ", ")) + " · „\(title)“ ✓"
    }
}

@Observable
final class TaskStore {
    static let shared = TaskStore()

    private(set) var items: [TaskRef] = []
    private(set) var revision = 0

    private init() { reload() }

    var openCount: Int { items.filter { $0.task.isMine && !$0.task.isDone }.count }

    // MARK: Loading (nonisolated helpers usable from background)

    nonisolated static func readTaskFile(_ url: URL) -> TaskFile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TaskFile.self, from: data)
    }

    nonisolated static func writeTaskFile(_ file: TaskFile, to url: URL) { RecordingLibrary.writeJSON(file, to: url) }

    nonisolated static func readInbox(_ id: String) -> InboxItem? {
        guard let data = try? Data(contentsOf: AppPaths.inbox.appending(path: "\(id).json")) else { return nil }
        return try? JSONDecoder().decode(InboxItem.self, from: data)
    }

    nonisolated static func inboxIDs() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: AppPaths.inbox.path)) ?? [])
            .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
    }

    /// Every task from every source (GNOME `collect_tasks`).
    nonisolated static func collect() -> [TaskRef] {
        var out: [TaskRef] = []
        for rec in RecordingLibrary.shared_recordingsSnapshot() {
            guard let f = readTaskFile(RecordingLibrary.url(rec.base, "tasks.json")) else { continue }
            for (i, t) in f.tasks.enumerated() where !t.task.trimmingCharacters(in: .whitespaces).isEmpty {
                out.append(TaskRef(source: .recording, ref: rec.base, title: rec.title, created: rec.created, index: i, task: t))
            }
        }
        for id in inboxIDs() {
            guard let item = readInbox(id) else { continue }
            for (i, t) in item.tasks.enumerated() where !t.task.trimmingCharacters(in: .whitespaces).isEmpty {
                out.append(TaskRef(source: .inbox, ref: id, title: item.title.isEmpty ? "Nachricht" : item.title, created: item.created, index: i, task: t))
            }
        }
        if let f = readTaskFile(AppPaths.tasksFile) {
            for (i, t) in f.tasks.enumerated() where !t.task.trimmingCharacters(in: .whitespaces).isEmpty {
                out.append(TaskRef(source: .manual, ref: "", title: "Eigene Aufgabe", created: t.created ?? "", index: i, task: t))
            }
        }
        return out
    }

    func reload() {
        items = Self.collect()
        revision += 1
    }

    func tasks(forRecording base: String) -> [TaskRef] { items.filter { $0.source == .recording && $0.ref == base } }

    // MARK: Saving

    /// Write one task back into its file (by index).
    func save(_ ref: TaskRef) {
        switch ref.source {
        case .inbox:
            guard var item = Self.readInbox(ref.ref), item.tasks.indices.contains(ref.index) else { return }
            item.tasks[ref.index] = ref.task
            RecordingLibrary.writeJSON(item, to: ref.fileURL)
        default:
            guard var f = Self.readTaskFile(ref.fileURL), f.tasks.indices.contains(ref.index) else { return }
            f.tasks[ref.index] = ref.task
            Self.writeTaskFile(f, to: ref.fileURL)
        }
        reload()
    }

    func setDone(_ ref: TaskRef, _ done: Bool) -> Toast {
        var r = ref
        r.task.done = done
        save(r)
        return Toast(text: done ? "Erledigt ✓" : "Wieder offen") { [weak self] in
            var back = r
            back.task.done = !done
            self?.save(back)
        }
    }

    func addManual(_ text: String, priority: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        var f = Self.readTaskFile(AppPaths.tasksFile) ?? TaskFile()
        var item = TaskItem(task: t)
        item.priority = priority; item.mine = true; item.owner = "Ich"; item.from = ""; item.due = ""; item.time = ""
        item.done = false; item.created = RecordingLibrary.nowISO()
        f.tasks.append(item)
        Self.writeTaskFile(f, to: AppPaths.tasksFile)
        reload()
    }

    func deleteManual(_ ref: TaskRef) -> Toast {
        guard var f = Self.readTaskFile(AppPaths.tasksFile), f.tasks.indices.contains(ref.index) else { return Toast(text: "Nicht gefunden") }
        let removed = f.tasks.remove(at: ref.index)
        Self.writeTaskFile(f, to: AppPaths.tasksFile)
        reload()
        return Toast(text: "Aufgabe gelöscht") { [weak self] in
            var g = Self.readTaskFile(AppPaths.tasksFile) ?? TaskFile()
            g.tasks.insert(removed, at: min(ref.index, g.tasks.count))
            Self.writeTaskFile(g, to: AppPaths.tasksFile)
            self?.reload()
        }
    }

    // MARK: Dates

    nonisolated static let weekdays = ["Montag", "Dienstag", "Mittwoch", "Donnerstag", "Freitag", "Samstag", "Sonntag"]

    nonisolated static func weekdayName(_ date: Date) -> String {
        weekdays[(Calendar(identifier: .gregorian).component(.weekday, from: date) + 5) % 7]
    }

    nonisolated static func dateContext(_ when: Date, _ what: String) -> String {
        let f = DateFormatter(); f.dateFormat = "dd.MM.yyyy"
        let iso = DateFormatter(); iso.dateFormat = "yyyy-MM-dd"
        return "\(what) ist vom \(weekdayName(when)), \(f.string(from: when)) (ISO \(iso.string(from: when))). Heute ist \(f.string(from: .now))."
    }

    nonisolated static func isoDate(_ y: Int, _ m: Int, _ d: Int) -> String {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d
        let cal = Calendar(identifier: .gregorian)
        guard let date = cal.date(from: c), cal.component(.day, from: date) == d, cal.component(.month, from: date) == m else { return "" }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// Model output → ISO date or "".
    nonisolated static func normDueDate(_ value: String?) -> String {
        let t = (value ?? "").trimmingCharacters(in: .whitespaces)
        if let m = t.firstMatch(of: /^(\d{4})-(\d{2})-(\d{2})/) { return isoDate(Int(m.1)!, Int(m.2)!, Int(m.3)!) }
        if let m = t.firstMatch(of: /^(\d{1,2})\.(\d{1,2})\.(\d{4})/) { return isoDate(Int(m.3)!, Int(m.2)!, Int(m.1)!) }
        return ""
    }

    /// User input → ISO date or "".
    nonisolated static func parseDue(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespaces)
        if let m = t.firstMatch(of: /^(\d{4})-(\d{1,2})-(\d{1,2})/) { return isoDate(Int(m.1)!, Int(m.2)!, Int(m.3)!) }
        if let m = t.firstMatch(of: /(\d{1,2})\.(\d{1,2})\.(\d{2,4})?/) {
            var y = m.3.flatMap { Int($0) } ?? Calendar.current.component(.year, from: .now)
            if y < 100 { y += 2000 }
            return isoDate(y, Int(m.2)!, Int(m.1)!)
        }
        return ""
    }

    nonisolated static func dateFromISO(_ s: String) -> Date? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        return f.date(from: String(s.prefix(10)))
    }

    enum DueStyle { case none, over, today, soon }

    /// Human due text + urgency (GNOME `due_info`).
    nonisolated static func dueInfo(_ task: TaskItem) -> (String, DueStyle) {
        guard let iso = task.dueDate, !iso.isEmpty, let date = dateFromISO(iso) else { return (task.due ?? "", .none) }
        let cal = Calendar.current
        let delta = cal.dateComponents([.day], from: cal.startOfDay(for: .now), to: cal.startOfDay(for: date)).day ?? 0
        let f = DateFormatter(); f.dateFormat = "dd.MM."
        let short = "\(weekdayName(date).prefix(2)). \(f.string(from: date))"
        if delta < 0 { return ("überfällig seit \(short)", .over) }
        if delta == 0 { return ("heute fällig", .today) }
        if delta == 1 { return ("morgen fällig", .soon) }
        if delta < 7 { return ("fällig \(weekdayName(date))", .soon) }
        return ("fällig \(short)", .none)
    }

    nonisolated static func recordingDate(_ base: String) -> Date {
        if let meta = RecordingLibrary.readMeta(base), let d = RecordingLibrary.parseCreated(meta.created) { return d }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
        return f.date(from: String(base.prefix(15))) ?? .now
    }

    // MARK: Extraction from a recording

    nonisolated static let tasksSystem = """
    Du liest das Transkript einer Besprechung und listest die konkreten Aufgaben (To-dos), die darin vergeben oder zugesagt werden. Antworte nur mit JSON: {"tasks": [{"task", "priority", "mine", "owner", "from", "due", "due_date", "time"}]}.
    - task: eine klare, umsetzbare Aufgabe, beginnend mit einem Verb, max. 15 Wörter.
    - mine: true, wenn der Nutzer ('Ich' im Transkript) die Aufgabe erledigen soll oder sie zugesagt hat. Ohne Sprechermarkierung: true, wenn sie den Zuhörer betrifft.
    - owner: wer sie erledigt ('Ich' oder Name). from: wer sie vergeben hat, sonst ''.
    - priority: 'hoch' = ausdrücklich dringend, wichtig oder mit naher Frist, oder vom Chef/Kunden klar gefordert; 'mittel' = normale Arbeitsaufgabe; 'niedrig' = nice to have, optional, 'wenn Zeit ist'.
    - due: genannte Frist wörtlich ('bis Freitag'), sonst ''.
    - due_date: dieselbe Frist als Datum YYYY-MM-DD. Relative Angaben rechnest du vom Datum der Aufnahme aus um (es steht unten): 'heute', 'morgen', 'bis Freitag' (der naechste Freitag), 'naechste Woche' (Freitag der Folgewoche), 'Ende des Monats', 'in zwei Wochen'. Sagt jemand 'moeglichst heute' oder 'asap', ist es das Datum der Aufnahme. Keine Frist genannt: ''.
    - time: [mm:ss]-Marke der Stelle im Transkript, sonst ''.
    Nur echte Aufgaben, keine bloßen Themen oder Feststellungen. Keine Duplikate. Leere Liste, wenn es keine gibt.
    """

    nonisolated static let tasksSchema = #"{"type": "object", "properties": {"tasks": {"type": "array", "items": {"type": "object", "properties": {"task": {"type": "string"}, "priority": {"type": "string", "enum": ["hoch", "mittel", "niedrig"]}, "mine": {"type": "boolean"}, "owner": {"type": "string"}, "from": {"type": "string"}, "due": {"type": "string"}, "due_date": {"type": "string"}, "time": {"type": "string"}}, "required": ["task", "priority", "mine", "owner", "from", "due", "due_date", "time"], "additionalProperties": false}}}, "required": ["tasks"], "additionalProperties": false}"#

    nonisolated static func parseTaskList(_ json: String) -> [[String: Any]] {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) else { return [] }
        let list = (obj as? [String: Any])?["tasks"] as? [[String: Any]] ?? (obj as? [[String: Any]]) ?? []
        return list.filter { !(($0["task"] as? String) ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    }

    nonisolated static func str(_ v: Any?) -> String { ((v as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    nonisolated static func normPriority(_ v: Any?) -> String {
        let p = str(v).lowercased()
        return ["hoch", "mittel", "niedrig"].contains(p) ? p : "mittel"
    }

    /// Returns the number of tasks for the user.
    @discardableResult
    func extract(_ base: String) async throws -> Int {
        let transcript = RecordingLibrary.transcript(base).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else { throw LLMError.claudeFailed("Kein Transkript") }
        let client = LLMClient.current
        let when = Self.dateContext(Self.recordingDate(base), "Die Aufnahme")
        var raw: [[String: Any]] = []
        for block in Transcript.splitWords(transcript, size: 6000) {
            let json = try await client.chat([.system(Self.tasksSystem + Transcript.speakerHint(transcript)),
                                              .user(when + "\n\nTranskript:\n" + block)],
                                             temperature: 0.2, timeout: 300, jsonSchema: Self.tasksSchema)
            raw += Self.parseTaskList(json)
        }
        let url = RecordingLibrary.url(base, "tasks.json")
        var kept: [String: TaskItem] = [:]
        for t in Self.readTaskFile(url)?.tasks ?? [] { kept[t.task.trimmingCharacters(in: .whitespaces).lowercased()] = t }
        var seen = Set<String>()
        var tasks: [TaskItem] = []
        for d in raw {
            let text = Self.str(d["task"])
            let key = text.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            var t = TaskItem(task: text)
            t.priority = Self.normPriority(d["priority"])
            t.mine = (d["mine"] as? Bool) ?? true
            t.owner = Self.str(d["owner"]); t.from = Self.str(d["from"]); t.due = Self.str(d["due"]); t.time = Self.str(d["time"])
            t.dueDate = Self.normDueDate(d["due_date"] as? String)
            t.done = false
            if let old = kept[key] {
                t.done = old.done; t.note = old.note; t.chat = old.chat; t.order = old.order; t.confirmedBy = old.confirmedBy
                if old.edited == true { t.priority = old.priority; t.due = old.due; t.dueDate = old.dueDate; t.edited = true }
            }
            tasks.append(t)
        }
        Self.writeTaskFile(TaskFile(tasks: tasks, created: RecordingLibrary.nowISO(), provider: client.provider.rawValue), to: url)
        reload()
        return tasks.filter(\.isMine).count
    }

    // MARK: Open tasks for prompts

    struct OpenTask: Sendable { var id: String; var ref: TaskRef }

    nonisolated static func openTasks(limit: Int = 80) -> [OpenTask] {
        let all = collect().filter { $0.task.isMine && !$0.task.isDone }
        let mtimes = Dictionary(grouping: all, by: \.fileURL).mapValues { refs in
            (try? refs[0].fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        return all.sorted { (mtimes[$0.fileURL] ?? .distantPast) > (mtimes[$1.fileURL] ?? .distantPast) }
            .prefix(limit).map { OpenTask(id: $0.id, ref: $0) }
    }

    nonisolated static func sourceTitle(_ r: TaskRef) -> String {
        switch r.source {
        case .recording: r.title
        case .inbox: "Nachricht: " + r.title
        case .manual: "eigene Aufgabe"
        }
    }

    /// Up to 25 open tasks as text for the assistant.
    nonisolated static func openTasksText(limit: Int = 25) -> String {
        let open = collect().filter { $0.task.isMine && !$0.task.isDone }
        let sorted = open.enumerated().sorted { ($0.element.task.prioRank, $0.offset) < ($1.element.task.prioRank, $1.offset) }.map(\.element)
        return sorted.prefix(limit).map { r in
            var extras: [String] = []
            if let f = r.task.from, !f.isEmpty { extras.append("von \(f)") }
            let due = (r.task.dueDate?.isEmpty == false ? r.task.dueDate : r.task.due) ?? ""
            if !due.isEmpty { extras.append("bis \(due)") }
            if let o = r.task.order, o > 0 { extras.append("Reihenfolge \(o)") }
            return "- [\(r.task.priority ?? "mittel")] \(r.task.task)\(extras.isEmpty ? "" : " (\(extras.joined(separator: ", ")))") — aus \(sourceTitle(r))"
        }.joined(separator: "\n")
    }

    // MARK: Mails / to-do lists → tasks

    nonisolated static var inboxSystem: String { """
    Du bekommst eine Arbeitsanweisung, die \(Persona.name) eingefuegt hat: meist eine E-Mail, Chatnachricht oder To-do-Liste (oft von seinem Chef), als Text und/oder Screenshot. Dazu bekommst du \(Persona.genitive) bereits bekannte offene Aufgaben mit ihrer id. Antworte nur mit JSON: {title, image_text, summary, tasks: [{task, priority, mine, owner, from, due, due_date, order, existing_id}]}.
    - title: kurzer Betreff (max. 8 Woerter), z. B. 'Mail Björn: Reports freischalten'.
    - image_text: bei einem Bild der erkannte Text (auf das Wesentliche gekuerzt), sonst ''.
    - summary: 1-2 Saetze fuer \(Persona.name): was neu ist, was schon bekannt war, in welcher Reihenfolge er vorgehen soll.
    - Jede Aufgabe aus der Nachricht genau einmal. task: klar, beginnt mit Verb, max. 15 Woerter. mine: true fuer \(Persona.genitive) Aufgaben, false fuer andere (owner = Name). from: Absender.
    - existing_id: Ist die Aufgabe schon bekannt (dieselbe Sache, auch anders formuliert), die id der bekannten Aufgabe, sonst ''. Lieber zuordnen als doppelt anlegen, aber nur bei wirklich derselben Sache.
    - order: Reihenfolge, in der \(Persona.name) die Aufgaben dieser Nachricht erledigen soll (1 = zuerst). Gibt die Nachricht eine vor (Nummerierung, 'zuerst', 'danach', 'am wichtigsten'), uebernimm sie; sonst leite eine sinnvolle ab (Fristen, Abhaengigkeiten, was der Absender betont). Aufgaben anderer: 0.
    - priority: 'hoch' = dringend, nahe Frist, vom Chef klar gefordert oder ganz vorne in der Reihenfolge; 'mittel' = normal; 'niedrig' = optional.
    - due: Frist wie genannt, sonst ''. due_date: als YYYY-MM-DD, relative Angaben vom Datum der Nachricht aus umrechnen ('bis Freitag' = naechster Freitag, 'naechste Woche' = Freitag der Folgewoche, 'asap'/'heute' = Datum der Nachricht), sonst ''. Hat eine bekannte Aufgabe noch keine Frist und die Nachricht nennt eine, setze sie.
    """ }

    nonisolated static let inboxSchema = #"{"type": "object", "properties": {"title": {"type": "string"}, "image_text": {"type": "string"}, "summary": {"type": "string"}, "tasks": {"type": "array", "items": {"type": "object", "properties": {"task": {"type": "string"}, "priority": {"type": "string", "enum": ["hoch", "mittel", "niedrig"]}, "mine": {"type": "boolean"}, "owner": {"type": "string"}, "from": {"type": "string"}, "due": {"type": "string"}, "due_date": {"type": "string"}, "order": {"type": "integer"}, "existing_id": {"type": "string"}}, "required": ["task", "priority", "mine", "owner", "from", "due", "due_date", "order", "existing_id"], "additionalProperties": false}}}, "required": ["title", "image_text", "summary", "tasks"], "additionalProperties": false}"#

    func inboxAdd(text: String, image: URL?) async throws -> InboxResult {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || image != nil else { throw LLMError.claudeFailed("Nichts eingefügt") }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd-HHmmss"
        let id = f.string(from: .now)
        var imageName = ""
        var imageURL: URL?
        if let image {
            imageName = id + "." + (image.pathExtension.isEmpty ? "png" : image.pathExtension)
            let dest = AppPaths.inbox.appending(path: imageName)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: image, to: dest)
            imageURL = dest
        }
        let known = Self.openTasks(limit: 80)
        let knownText = known.isEmpty ? "(keine)" : known.map { o in
            var line = "[\(o.id)] \(o.ref.task.task)"
            if let from = o.ref.task.from, !from.isEmpty { line += " (von \(from))" }
            let due = (o.ref.task.dueDate?.isEmpty == false ? o.ref.task.dueDate : o.ref.task.due) ?? ""
            if !due.isEmpty { line += " (Frist \(due))" }
            return line + " - aus \(Self.sourceTitle(o.ref))"
        }.joined(separator: "\n")
        let background = await Memory.shared.context(for: text.isEmpty ? "E-Mail Chef Aufgabe" : text, excluding: nil, passages: 2)
        let user = "\(Self.dateContext(.now, "Die Nachricht"))\(background)\n\nBekannte offene Aufgaben:\n\(knownText)\n\nEingefuegte Nachricht:\n\(text.isEmpty ? "(nur Bild)" : text)"
        let client = LLMClient.current
        let json = try await client.chat([.system(Self.inboxSystem), .user(user)], temperature: 0.2, timeout: 600,
                                         jsonSchema: Self.inboxSchema, images: imageURL.map { [$0] } ?? [])
        let data = (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]) ?? [:]
        let title = String((Self.str(data["title"]).isEmpty ? "Nachricht" : Self.str(data["title"])).prefix(80))
        let knownIDs = Dictionary(uniqueKeysWithValues: known.map { ($0.id, $0.ref) })
        var tasks: [TaskItem] = []
        var listing: [InboxListEntry] = []
        var updated = 0
        for d in (data["tasks"] as? [[String: Any]]) ?? [] {
            let taskText = Self.str(d["task"])
            guard !taskText.isEmpty else { continue }
            let priority = Self.normPriority(d["priority"])
            let order = (d["order"] as? Int) ?? Int(Self.str(d["order"])) ?? 0
            let due = Self.str(d["due"])
            let dueDate = Self.normDueDate(d["due_date"] as? String)
            let existing = Self.str(d["existing_id"])
            if var ref = knownIDs[existing] {
                if order > 0 { ref.task.order = order }
                ref.task.confirmedBy = "\(id):\(title)"
                if !dueDate.isEmpty { ref.task.due = due; ref.task.dueDate = dueDate }
                if priority == "hoch" { ref.task.priority = "hoch" }
                save(ref)
                updated += 1
                listing.append(InboxListEntry(task: ref.task.task, status: "bekannt", order: order, dueDate: dueDate, id: existing))
                continue
            }
            var t = TaskItem(task: taskText)
            t.priority = priority; t.mine = (d["mine"] as? Bool) ?? true
            t.owner = Self.str(d["owner"]); t.from = Self.str(d["from"]); t.due = due; t.dueDate = dueDate
            t.order = order > 0 ? order : nil; t.time = ""; t.done = false
            tasks.append(t)
            listing.append(InboxListEntry(task: taskText, status: "neu", order: order, dueDate: dueDate, id: nil))
        }
        listing.sort { ($0.order.flatMap { $0 > 0 ? $0 : nil } ?? 999) < ($1.order.flatMap { $0 > 0 ? $0 : nil } ?? 999) }
        let item = InboxItem(id: id, created: RecordingLibrary.nowISO(), title: title, text: text, image: imageName,
                             imageText: Self.str(data["image_text"]), summary: Self.str(data["summary"]),
                             tasks: tasks, list: listing, provider: client.provider.rawValue)
        RecordingLibrary.writeJSON(item, to: AppPaths.inbox.appending(path: "\(id).json"))
        reload()
        Task { await Memory.shared.syncAndLearn("inbox:\(id)") }
        return InboxResult(id: id, title: title, mine: tasks.filter(\.isMine).count, updated: updated,
                           summary: item.summary, list: listing)
    }

    // MARK: AI help on one task

    nonisolated static var taskSystem: String { "Du hilfst \(Persona.name), eine konkrete Aufgabe zu erledigen. Du bekommst die Aufgabe, die Stelle in der Quelle (Transkript-Ausschnitt oder Nachricht), passendes Wissen aus \(Persona.genitive) Gedaechtnis und weitere Fundstellen [Q1], [Q2] ... Antworte auf Deutsch, konkret und handlungsorientiert. Stuetze Aussagen auf die Quelle bzw. die Fundstellen und nenne Zeitmarken [mm:ss] oder [Qn]. Erfinde keine Fakten; was unklar ist, benennst du als offene Frage. Auftraege (Mail entwerfen, Schritte planen, Code-Skizze) fuehrst du direkt aus." }

    /// Transcript around a stamp (−120 s … +240 s, ≤ 900 words).
    nonisolated static func transcriptWindow(_ base: String, stamp: String?) -> String {
        let transcript = RecordingLibrary.transcript(base)
        guard let stamp, let t = Transcript.seconds(stamp) else {
            return transcript.split(whereSeparator: \.isWhitespace).prefix(900).joined(separator: " ")
        }
        var out: [String] = []
        var words = 0
        for p in Transcript.rawParagraphs(transcript) {
            guard let m = p.firstMatch(of: /^\[(\d+:\d{2}(?::\d{2})?)\]/), let pt = Transcript.seconds(String(m.1)),
                  pt >= t - 120, pt <= t + 240 else { continue }
            let n = Transcript.wordCount(p)
            if words + n > 900 { break }
            out.append(p); words += n
        }
        return out.joined(separator: "\n\n")
    }

    /// Short excerpt for the task sheet (−20 s … +70 s, ≤ 700 chars).
    nonisolated static func transcriptExcerpt(_ base: String, seconds: Double?) -> String {
        guard let secs = seconds else { return "" }
        var out: [String] = []
        var total = 0
        for p in Transcript.parse(RecordingLibrary.transcript(base)) {
            guard let t = p.seconds, t >= secs - 20, t <= secs + 70 else { continue }
            let line = "[\(p.stamp ?? "")] " + (p.speaker.map { "\($0): " } ?? "") + p.body
            if out.isEmpty { out.append(String(line.prefix(700))); total = min(700, line.count); continue }
            if total + line.count > 700 { break }
            out.append(line); total += line.count
        }
        return out.joined(separator: "\n\n")
    }

    func answer(_ ref: TaskRef, question: String) async throws -> String {
        let t = ref.task
        var desc = ["Aufgabe: \(t.task)", "Wichtigkeit: \(t.priority ?? "mittel")"]
        if let f = t.from, !f.isEmpty { desc.append("Vergeben von: \(f)") }
        if let d = t.due, !d.isEmpty { desc.append("Frist: \(d)") }
        if let n = t.note, !n.isEmpty { desc.append("Notiz von \(Persona.name): \(n)") }
        let origin: String
        var exclude: String?
        switch ref.source {
        case .recording:
            origin = "Quelle: Aufnahme '\(ref.title)'\n" + Self.transcriptWindow(ref.ref, stamp: t.time)
            exclude = "rec:\(ref.ref)"
        case .inbox:
            let item = Self.readInbox(ref.ref)
            origin = "Quelle: Nachricht '\(item?.title ?? ref.title)'\n\(item?.text ?? "")\n\(item?.imageText ?? "")"
            exclude = "inbox:\(ref.ref)"
        case .manual:
            origin = "Quelle: eigene Aufgabe von \(Persona.name)"
        }
        let memory = Memory.shared
        await memory.sync()
        let query = "\(t.task)\n\(question)"
        let facts = await memory.relevantFacts(query, k: 12)
        let hits = await memory.search(query, k: 6, excludeItem: exclude)
        var parts = [desc.joined(separator: "\n"), origin]
        if !facts.isEmpty { parts.append("Wissen aus dem Gedaechtnis:\n" + facts.map { "- \($0.subject): \($0.text)" }.joined(separator: "\n")) }
        if !hits.isEmpty { parts.append("Weitere Fundstellen:\n\n" + hits.enumerated().map { Memory.formatPassage($0.offset + 1, $0.element) }.joined(separator: "\n\n")) }
        let history = (t.chat ?? []).suffix(4)
        if !history.isEmpty { parts.append("Bisher zu dieser Aufgabe besprochen:\n" + history.map { "\(Persona.name): \($0.q)\nDu: \($0.a.prefix(600))" }.joined(separator: "\n")) }
        let user = parts.joined(separator: "\n\n") + "\n\n\(Persona.genitive) Frage: \(question)"
        return try await LLMClient.current.chat([.system(Self.taskSystem), .user(user)], temperature: 0.3, timeout: 600)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension RecordingLibrary {
    /// Thread-safe snapshot of (base, title, created) read straight from disk.
    nonisolated static func shared_recordingsSnapshot() -> [(base: String, title: String, created: String)] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return files.filter { $0.hasSuffix(".meta.json") }.sorted().compactMap { name in
            let base = String(name.dropLast(".meta.json".count))
            guard let meta = readMeta(base) else { return nil }
            return (base, meta.title.isEmpty ? base : meta.title, meta.created)
        }
    }
}
