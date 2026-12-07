import Foundation

nonisolated struct AssistantSource: Codable, Hashable, Sendable {
    var n: Int?
    var kind: String
    var ref: String
    var title: String
    var start: Double?
    var created: String?
}

nonisolated struct AssistantEntry: Codable, Hashable, Sendable {
    var q: String
    var a: String
    var sources: [AssistantSource]
    var at: String
    /// What the assistant changed with its tools (human readable), and the undo id.
    var changes: [String]? = nil
    var undo: String? = nil
    var undone: Bool? = nil
}

nonisolated enum AssistantHistory {
    static func load() -> [AssistantEntry] {
        guard let data = try? Data(contentsOf: AppPaths.assistantFile) else { return [] }
        return (try? JSONDecoder().decode([AssistantEntry].self, from: data)) ?? []
    }

    static func append(_ entry: AssistantEntry) {
        RecordingLibrary.writeJSON(Array((load() + [entry]).suffix(500)), to: AppPaths.assistantFile)
    }

    static func markUndone(_ undo: String) {
        var all = load()
        for i in all.indices where all[i].undo == undo { all[i].undone = true }
        RecordingLibrary.writeJSON(all, to: AppPaths.assistantFile)
    }
}

/// The assistant over everything (GNOME `assistant_answer`).
nonisolated enum AssistantService {
    static var system: String { "Du bist \(Persona.genitive) persoenlicher Arbeits-Assistent mit Gedaechtnis. \(Persona.about)In Transkripten ist \(Persona.name) 'Ich'. Du kennst seine Aufnahmen (Meetings, Vorlesungen, Memos), eingefuegte Nachrichten (z. B. E-Mails vom Chef), Aufgaben und frueheren Gespraeche mit dir - aber nur ueber die unten mitgegebenen Fakten, Aufgaben und Quellen [Q1], [Q2] ... Antworte auf Deutsch, konkret und knapp. Stuetze jede inhaltliche Aussage auf die Quellen und nenne sie in eckigen Klammern, z. B. [Q2]. Wenn die Quellen etwas nicht hergeben, sag das ehrlich und schlag vor, wo es stehen koennte. Erfinde keine Termine, Namen oder Zahlen. Auftraege (E-Mail entwerfen, Plan machen, Liste erstellen) fuehrst du direkt aus." }

    static func answer(_ question: String, client: LLMClient, passages: Int) async throws -> AssistantEntry {
        let memory = Memory.shared
        await memory.sync()
        let history = AssistantHistory.load()
        let recent = history.suffix(6)
        let query = history.last.map { "\($0.q)\n\(question)" } ?? question
        let facts = await memory.relevantFacts(query, k: 15)
        let hits = await memory.search(query, k: passages)
        let tasks = TaskStore.openTasksText(limit: 25)
        let f = DateFormatter(); f.dateFormat = "dd.MM.yyyy"
        var parts = ["Heute ist \(TaskStore.weekdayName(.now)), der \(f.string(from: .now))."]
        if !facts.isEmpty { parts.append("Bekannte Fakten:\n" + facts.map { "- \($0.subject): \($0.text)" }.joined(separator: "\n")) }
        if !tasks.isEmpty { parts.append("Offene Aufgaben von \(Persona.name):\n" + tasks) }
        parts.append(hits.isEmpty ? "Quellen: (keine passenden gefunden)"
                     : "Quellen:\n\n" + hits.enumerated().map { Memory.formatPassage($0.offset + 1, $0.element) }.joined(separator: "\n\n"))
        if !recent.isEmpty {
            parts.append("Bisheriges Gespraech (nur zum Verstaendnis von Rueckfragen):\n" + recent.map { "\(Persona.name): \($0.q)\nDu: \($0.a.prefix(600))" }.joined(separator: "\n"))
        }
        let user = parts.joined(separator: "\n\n") + "\n\n\(Persona.genitive) Frage: \(question)"
        var changes: [String] = []
        var undoID: String?
        let answer: String
        let cfg = await MainActor.run { ConfigStore.shared.config }
        if client.provider == .claude && cfg.assistantTools {
            let run = try await AssistantTools.run(system: system + AssistantTools.instructions, user: user,
                                                   model: client.claudeModel, external: cfg.assistantExternalMCP)
            answer = run.answer
            changes = run.changes
            undoID = run.changes.isEmpty ? nil : run.undoID
        } else {
            answer = try await client.chat([.system(system), .user(user)], temperature: 0.3, timeout: 600)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let sources = hits.enumerated().compactMap { i, h -> AssistantSource? in
            answer.contains("[Q\(i + 1)]") ? AssistantSource(n: i + 1, kind: h.kind, ref: h.ref, title: h.title, start: h.start, created: h.created) : nil
        }
        var entry = AssistantEntry(q: question, a: answer, sources: sources, at: RecordingLibrary.nowISO())
        entry.changes = changes.isEmpty ? nil : changes
        entry.undo = undoID
        AssistantHistory.append(entry)
        if !changes.isEmpty {
            await MainActor.run {
                TaskStore.shared.reload()
                RecordingLibrary.shared.reload()
                HubService.shared.syncSoon()
            }
        }
        return entry
    }
}
