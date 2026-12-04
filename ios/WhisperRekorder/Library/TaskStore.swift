import Foundation
import Observation

// "Aufgaben": tasks from recordings, pasted mails / to-do lists and own tasks – read from the hub
// cache, written back to the hub file they live in (If-Match, raw JSON so unknown keys survive).

enum TaskSource: String, Sendable { case recording, inbox, manual }

/// One task with where it lives (Mac `TaskRef`).
struct TaskRef: Identifiable, Hashable {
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

    var path: String {
        switch source {
        case .recording: "recordings/\(ref).tasks.json"
        case .inbox: "inbox/\(ref).json"
        case .manual: "tasks.json"
        }
    }

    var sourceLabel: String {
        switch source {
        case .recording: title
        case .inbox: "✉ " + title
        case .manual: "Eigene Aufgabe"
        }
    }

    var symbol: String {
        switch source {
        case .recording: "waveform"
        case .inbox: "envelope"
        case .manual: "person"
        }
    }
}

enum Priority {
    static let all: [(String, String)] = [("hoch", "Sehr wichtig"), ("mittel", "Wichtig"), ("niedrig", "Nice to have")]
    static func label(_ p: String) -> String { all.first { $0.0 == p }?.1 ?? "Wichtig" }
    static func symbol(_ p: String) -> String {
        switch p {
        case "hoch": "exclamationmark.2"
        case "niedrig": "arrow.down"
        default: "exclamationmark"
        }
    }
}

@Observable
final class TaskStore {
    static let shared = TaskStore()

    private(set) var items: [TaskRef] = []
    /// Running AI questions per task id (survive closing the sheet).
    private(set) var pendingAsk: [String: (q: String, label: String, status: String)] = [:]
    private(set) var askError: [String: String] = [:]

    private init() {}

    var openCount: Int { items.filter { $0.task.isMine && !$0.task.isDone }.count }

    func reload(from library: LibraryStore) {
        var out: [TaskRef] = []
        for rec in library.recordings {
            for (i, d) in TaskItem.list(library.data(rec.base, "tasks.json")).enumerated() {
                let t = TaskItem(d)
                guard !t.task.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                out.append(TaskRef(source: .recording, ref: rec.base, title: rec.title, created: rec.meta.created, index: i, task: t))
            }
        }
        for path in library.paths(prefix: "inbox/", suffix: ".json") where !path.hasPrefix("inbox/uploads/") {
            guard let item = InboxItem(library.data(path: path)) else { continue }
            let id = item.id.isEmpty ? String(path.dropFirst("inbox/".count).dropLast(5)) : item.id
            for (i, t) in item.tasks.enumerated() where !t.task.trimmingCharacters(in: .whitespaces).isEmpty {
                out.append(TaskRef(source: .inbox, ref: id, title: item.title.isEmpty ? "Nachricht" : item.title, created: item.created, index: i, task: t))
            }
        }
        for (i, d) in TaskItem.list(library.data(path: "tasks.json")).enumerated() {
            let t = TaskItem(d)
            guard !t.task.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            out.append(TaskRef(source: .manual, ref: "", title: "Eigene Aufgabe", created: t.created ?? "", index: i, task: t))
        }
        if out != items { items = out }
    }

    func tasks(forRecording base: String) -> [TaskRef] { items.filter { $0.source == .recording && $0.ref == base } }

    func current(_ id: String) -> TaskRef? { items.first { $0.id == id } }

    // MARK: Writing

    /// Changes one task in its file. The task is found by index, or by its text if the list moved.
    func mutate(_ ref: TaskRef, _ change: @escaping (inout [String: Any]) -> Void) async throws {
        let text = ref.task.task
        try await LibraryStore.shared.updateJSON(ref.path) { root in
            var tasks = root["tasks"] as? [[String: Any]] ?? []
            let i = (tasks.indices.contains(ref.index) && (tasks[ref.index]["task"] as? String) == text)
                ? ref.index : tasks.firstIndex { ($0["task"] as? String) == text }
            guard let i else { return }
            change(&tasks[i])
            root["tasks"] = tasks
        }
    }

    func setDone(_ ref: TaskRef, _ done: Bool) async throws {
        try await mutate(ref) { $0["done"] = done }
    }

    func addManual(_ text: String, priority: String) async throws {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let item: [String: Any] = ["task": t, "priority": priority, "mine": true, "owner": "Ich", "from": "", "due": "",
                                   "time": "", "done": false, "created": Format.isoNow()]
        try await LibraryStore.shared.updateJSON("tasks.json", create: ["tasks": []]) { root in
            root["tasks"] = (root["tasks"] as? [[String: Any]] ?? []) + [item]
        }
    }

    /// Removes an own task; returns the removed raw entry for undo.
    func deleteManual(_ ref: TaskRef) async throws -> [String: Any]? {
        nonisolated(unsafe) var removed: [String: Any]?
        let text = ref.task.task
        try await LibraryStore.shared.updateJSON("tasks.json") { root in
            var tasks = root["tasks"] as? [[String: Any]] ?? []
            let i = (tasks.indices.contains(ref.index) && (tasks[ref.index]["task"] as? String) == text)
                ? ref.index : tasks.firstIndex { ($0["task"] as? String) == text }
            guard let i else { return }
            removed = tasks.remove(at: i)
            root["tasks"] = tasks
        }
        return removed
    }

    func restoreManual(_ entry: [String: Any], at index: Int) async throws {
        nonisolated(unsafe) let entry = entry
        try await LibraryStore.shared.updateJSON("tasks.json", create: ["tasks": []]) { root in
            var tasks = root["tasks"] as? [[String: Any]] ?? []
            tasks.insert(entry, at: min(index, tasks.count))
            root["tasks"] = tasks
        }
    }

    // MARK: AI help (`task_ask` job)

    func ask(_ ref: TaskRef, question: String, label: String) {
        let id = ref.id
        guard pendingAsk[id] == nil else { return }
        pendingAsk[id] = (question, label, "queued")
        askError[id] = nil
        let taskKey = ref.source == .manual ? "manual#\(ref.index)" : "\(ref.prefix)#\(ref.index)"
        Task {
            do {
                _ = try await HubJobs.run(kind: "task_ask", params: ["task": taskKey, "question": question, "title": label]) { status in
                    if let p = self.pendingAsk[id] { self.pendingAsk[id] = (p.q, p.label, status) }
                }
                await LibraryStore.shared.refreshNow()
            } catch {
                askError[id] = error.localizedDescription
            }
            pendingAsk[id] = nil
        }
    }

    // MARK: Dates (Mac `TaskStore`)

    static let weekdays = ["Montag", "Dienstag", "Mittwoch", "Donnerstag", "Freitag", "Samstag", "Sonntag"]

    static func weekdayName(_ date: Date) -> String {
        weekdays[(Calendar(identifier: .gregorian).component(.weekday, from: date) + 5) % 7]
    }

    static func isoDate(_ y: Int, _ m: Int, _ d: Int) -> String {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d
        let cal = Calendar(identifier: .gregorian)
        guard let date = cal.date(from: c), cal.component(.day, from: date) == d, cal.component(.month, from: date) == m else { return "" }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// User input → ISO date or "".
    static func parseDue(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespaces)
        if let m = t.firstMatch(of: /^(\d{4})-(\d{1,2})-(\d{1,2})/) { return isoDate(Int(m.1)!, Int(m.2)!, Int(m.3)!) }
        if let m = t.firstMatch(of: /(\d{1,2})\.(\d{1,2})\.(\d{2,4})?/) {
            var y = m.3.flatMap { Int($0) } ?? Calendar.current.component(.year, from: .now)
            if y < 100 { y += 2000 }
            return isoDate(y, Int(m.2)!, Int(m.1)!)
        }
        return ""
    }

    static func dateFromISO(_ s: String) -> Date? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        return f.date(from: String(s.prefix(10)))
    }

    enum DueStyle { case none, over, today, soon }

    /// Human due text + urgency (GNOME `due_info`).
    static func dueInfo(_ task: TaskItem) -> (String, DueStyle) {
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

    /// Transcript around the moment a task came up (Mac `transcriptExcerpt`).
    static func transcriptExcerpt(_ base: String, seconds: Double?) -> String {
        guard let secs = seconds else { return "" }
        var out: [String] = []
        var total = 0
        for p in Transcript.parse(LibraryStore.shared.text(base, "txt") ?? "") {
            guard let t = p.seconds, t >= secs - 20, t <= secs + 70 else { continue }
            let line = "[\(p.stamp ?? "")] " + (p.speaker.map { "\($0): " } ?? "") + p.body
            if out.isEmpty { out.append(String(line.prefix(700))); total = min(700, line.count); continue }
            if total + line.count > 700 { break }
            out.append(line); total += line.count
        }
        return out.joined(separator: "\n\n")
    }
}

/// "Mail einfügen" (`inbox` job).
nonisolated struct InboxResult: Sendable {
    var id: String
    var title: String
    var mine: Int
    var updated: Int
    var summary: String
    var list: [InboxListEntry]

    init(_ d: [String: Any]) {
        id = d["id"] as? String ?? ""
        title = d["title"] as? String ?? "Nachricht"
        mine = (d["mine"] as? NSNumber)?.intValue ?? 0
        updated = (d["updated"] as? NSNumber)?.intValue ?? 0
        summary = d["summary"] as? String ?? ""
        list = ((d["list"] as? [[String: Any]]) ?? []).map(InboxListEntry.init)
    }

    var toastText: String {
        var bits: [String] = []
        if mine > 0 { bits.append("\(mine) neue Aufgabe\(mine == 1 ? "" : "n")") }
        if updated > 0 { bits.append("\(updated) bekannte aktualisiert") }
        return (bits.isEmpty ? "Keine Aufgaben gefunden" : bits.joined(separator: ", ")) + " · „\(title)“ ✓"
    }
}
