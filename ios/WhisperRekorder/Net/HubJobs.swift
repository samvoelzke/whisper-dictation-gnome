import Foundation

/// Runs one hub job and waits for its result. Status updates ("queued" → "Wartet auf einen Rechner …",
/// "claimed" → "Wird bearbeitet …") are reported while polling.
enum HubJobs {
    static func statusText(_ status: String) -> String {
        switch status {
        case "claimed": "Ein Rechner arbeitet daran …"
        case "queued", "": "Wartet auf einen Rechner …"
        default: "Wird bearbeitet …"
        }
    }

    nonisolated struct Failure: LocalizedError { let message: String; var errorDescription: String? { message } }

    /// Enqueues and polls until done. Returns `result` (or an empty object).
    static func run(kind: String, base: String = "", params: [String: Any],
                    onStatus: @escaping (String) -> Void = { _ in }) async throws -> [String: Any] {
        let connection = HubConnection.shared
        let id = try await connection.client().enqueue(kind: kind, base: base, params: params)
        onStatus("queued")
        return try await wait(id, onStatus: onStatus)
    }

    static func wait(_ id: Int, onStatus: @escaping (String) -> Void = { _ in }) async throws -> [String: Any] {
        let connection = HubConnection.shared
        var delay = 1.5
        while true {
            try await Task.sleep(for: .seconds(delay))
            delay = min(4, delay + 0.5)
            do {
                guard let job = try await connection.client().jobRaw(id) else { throw Failure(message: "Auftrag nicht mehr vorhanden.") }
                let status = job["status"] as? String ?? ""
                onStatus(status)
                switch status {
                case "done": return job["result"] as? [String: Any] ?? [:]
                case "failed", "cancelled":
                    let err = (job["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    throw Failure(message: err ?? (status == "cancelled" ? "Abgebrochen." : "Das hat nicht geklappt."))
                default: continue
                }
            } catch let e as HubError where e.isConnectivity {
                connection.reportFailure(e)
                try await Task.sleep(for: .seconds(5))
            }
        }
    }
}
