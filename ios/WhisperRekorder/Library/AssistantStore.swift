import Foundation
import Observation

/// "Assistent": the thread from `assistant.json`, questions as `assistant` jobs, and the memory
/// (`memory/facts.json`, `forget_fact`, `memory_learn`).
@Observable
final class AssistantStore {
    static let shared = AssistantStore()

    private(set) var thread: [AssistantEntry] = []
    private(set) var facts: [MemoryFact] = []
    /// Entries added locally (pasted mails) that are not in assistant.json.
    private var localEntries: [AssistantEntry] = []
    private(set) var pending: String?
    private(set) var pendingStatus = "queued"
    private(set) var failed: String?
    private(set) var forgetting: Set<String> = []
    private(set) var learning = false
    private(set) var learnStatus = ""

    private struct PendingJob: Codable { var id: Int; var question: String }
    private let pendingKey = "assistantPendingJob"

    private init() {
        if let data = UserDefaults.standard.data(forKey: pendingKey),
           let job = try? JSONDecoder().decode(PendingJob.self, from: data) {
            pending = job.question
            Task { await self.wait(job) }
        }
    }

    func reload(from library: LibraryStore) {
        let stored = library.data(path: "assistant.json").flatMap { try? JSONDecoder().decode([AssistantEntry].self, from: $0) } ?? []
        var merged = Array(stored.filter { !$0.a.isEmpty }.suffix(60))
        for e in localEntries where !merged.contains(e) { merged.append(e) }
        merged.sort { $0.at < $1.at }
        if merged != thread { thread = merged }
        let f = MemoryFact.parse(library.data(path: "memory/facts.json")).filter { !forgetting.contains($0.id) }
        if f != facts { facts = f }
    }

    func ask(_ text: String) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, pending == nil else { return }
        pending = q
        pendingStatus = "queued"
        failed = nil
        Task {
            do {
                let id = try await HubConnection.shared.client().enqueue(kind: "assistant", base: "", params: ["question": q])
                let job = PendingJob(id: id, question: q)
                UserDefaults.standard.set(try? JSONEncoder().encode(job), forKey: pendingKey)
                await wait(job)
            } catch {
                failed = error.localizedDescription
                pending = nil
            }
        }
    }

    private func wait(_ job: PendingJob) async {
        do {
            let result = try await HubJobs.wait(job.id) { self.pendingStatus = $0 }
            if let entry = result["entry"], let data = try? JSONSerialization.data(withJSONObject: entry),
               let decoded = try? JSONDecoder().decode(AssistantEntry.self, from: data), !thread.contains(decoded) {
                thread.append(decoded)
            }
            await LibraryStore.shared.refreshNow()
        } catch is CancellationError {
            return
        } catch {
            failed = error.localizedDescription
        }
        UserDefaults.standard.removeObject(forKey: pendingKey)
        pending = nil
    }

    /// A pasted mail shows up in the thread like on the Mac.
    func addPasted(_ r: InboxResult) {
        var lines = [r.summary.isEmpty ? r.toastText : r.summary]
        for (n, e) in r.list.enumerated() {
            let due = InboxListEntry.dueLabel(e)
            lines.append("\(e.order.flatMap { $0 > 0 ? $0 : nil } ?? n + 1). \(e.task)\(due.isEmpty ? "" : " (\(due))") · \(e.status == "bekannt" ? "war schon da" : "neu")")
        }
        let entry = AssistantEntry(q: "✉ \(r.title)", a: lines.joined(separator: "\n"),
                                   sources: [AssistantSource(n: nil, kind: "inbox", ref: r.id, title: r.title)], at: Format.isoNow())
        localEntries.append(entry)
        thread.append(entry)
    }

    // MARK: Memory

    func forget(_ fact: MemoryFact) {
        forgetting.insert(fact.id)
        facts.removeAll { $0.id == fact.id }
        let raw: Any = fact.isNumeric ? (Int(fact.rawID) ?? 0) as Any : fact.rawID as Any
        nonisolated(unsafe) let params: [String: Any] = ["id": raw]
        Task {
            do { _ = try await HubJobs.run(kind: "forget_fact", params: params) }
            catch { learnStatus = "Vergessen fehlgeschlagen: \(error.localizedDescription)" }
            await LibraryStore.shared.refreshNow()
        }
    }

    func learn() {
        guard !learning else { return }
        learning = true
        learnStatus = "Wartet auf einen Rechner …"
        Task {
            do {
                _ = try await HubJobs.run(kind: "memory_learn", params: [:]) { status in
                    self.learnStatus = status == "claimed" ? "Die KI lernt aus deinen Aufnahmen und Nachrichten …" : HubJobs.statusText(status)
                }
                await LibraryStore.shared.refreshNow()
                learnStatus = "Gedächtnis aktualisiert: \(facts.count) Fakten ✓"
            } catch {
                learnStatus = "Das hat nicht geklappt: \(error.localizedDescription)"
            }
            learning = false
        }
    }
}

extension InboxListEntry {
    static func dueLabel(_ e: InboxListEntry) -> String {
        var t = TaskItem([:])
        t.dueDate = e.dueDate
        return TaskStore.dueInfo(t).0
    }
}

/// Paste a mail / to-do list (text or screenshot) → `inbox` job.
enum InboxService {
    static func add(text: String, imagePNG: Data?, onStatus: @escaping (String) -> Void) async throws -> InboxResult {
        var imagePath = ""
        if let imagePNG {
            imagePath = "inbox/uploads/\(UUID().uuidString.lowercased()).png"
            onStatus("upload")
            try await LibraryStore.shared.upload(imagePath, data: imagePNG)
        }
        let result = try await HubJobs.run(kind: "inbox", params: ["text": text, "image": imagePath], onStatus: onStatus)
        await LibraryStore.shared.refreshNow()
        return InboxResult(result)
    }
}
