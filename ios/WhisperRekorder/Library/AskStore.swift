import Foundation
import Observation

/// Questions sent to the hub as `ask` jobs. The answer arrives in `<base>.chat.json`; until then the
/// job is polled so the UI can say "Wartet auf einen Rechner …".
@Observable
final class AskStore {
    static let shared = AskStore()

    nonisolated struct PendingAsk: Codable, Identifiable, Hashable, Sendable {
        var jobId: Int
        var base: String
        var question: String
        var title: String
        var at: Date
        var status: String = "queued"
        var error: String?
        var id: Int { jobId }
    }

    private(set) var pending: [PendingAsk] = []
    private var poller: Task<Void, Never>?

    private init() {
        pending = Paths.readJSON([PendingAsk].self, from: Paths.asksFile) ?? []
    }

    private func save() { Paths.writeJSON(pending, to: Paths.asksFile) }

    func pending(for base: String) -> [PendingAsk] { pending.filter { $0.base == base } }

    func ask(base: String, question: String, title: String) async throws {
        let client = try await HubConnection.shared.client()
        let id = try await client.enqueue(kind: "ask", base: base, params: ["question": question, "title": title])
        pending.append(PendingAsk(jobId: id, base: base, question: question, title: title, at: .now))
        save()
        startPolling()
    }

    func dismiss(_ ask: PendingAsk) {
        pending.removeAll { $0.jobId == ask.jobId }
        save()
    }

    func startPolling() {
        guard poller == nil, !pending.isEmpty else { return }
        poller = Task { [weak self] in
            while !Task.isCancelled, let self, !self.pending.isEmpty {
                await self.pollOnce()
                try? await Task.sleep(for: .seconds(5))
            }
            self?.poller = nil
        }
    }

    func stopPolling() {
        poller?.cancel()
        poller = nil
    }

    private func pollOnce() async {
        guard let client = try? await HubConnection.shared.client() else { return }
        var changed = false
        for ask in pending where ask.error == nil {
            guard let job = try? await client.job(ask.jobId) else { continue }
            guard let i = pending.firstIndex(where: { $0.jobId == ask.jobId }) else { continue }
            switch job.status {
            case "done":
                // The answer is in chat.json – pull it, then drop the placeholder.
                await LibraryStore.shared.refreshNow()
                pending.remove(at: i)
                changed = true
            case "failed", "cancelled":
                pending[i].status = job.status
                pending[i].error = job.error?.isEmpty == false ? job.error : "Die Frage konnte nicht beantwortet werden."
                changed = true
            default:
                if pending[i].status != job.status { pending[i].status = job.status; changed = true }
            }
        }
        if changed { save() }
    }
}
