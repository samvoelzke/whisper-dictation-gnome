import Foundation

// Contract between the app and the ReplayKit broadcast upload extension ("Systemton").
// Both live in the App Group `group.io.whisperdictation.recorder`:
//   Broadcasts/<uuid>.m4a.part   while recording (extension writes)
//   Broadcasts/<uuid>.m4a + <uuid>.json (BroadcastSidecar) when finished → the app imports and queues it
//   broadcast-state.json         live state (BroadcastState), rewritten ~2× per second by the extension
// The app sets the mode/title in the shared UserDefaults before the user starts the broadcast.

nonisolated enum BroadcastShared {
    static let appGroup = "group.io.whisperdictation.recorder"
    static let extensionBundleID = "io.whisperdictation.recorder.broadcast"
    /// Darwin notification posted by the extension when a recording file is complete.
    static let finishedNotification = "io.whisperdictation.recorder.broadcast.finished"

    static let modeKey = "broadcastMode"      // "system" | "both"
    static let titleKey = "broadcastTitle"

    static var container: URL? { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) }

    static var outbox: URL? {
        guard let c = container else { return nil }
        let url = c.appending(path: "Broadcasts", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var stateURL: URL? { container?.appending(path: "broadcast-state.json") }
    static var defaults: UserDefaults? { UserDefaults(suiteName: appGroup) }

    static func readState() -> BroadcastState? {
        guard let url = stateURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(BroadcastState.self, from: data)
    }

    static func writeState(_ state: BroadcastState) {
        guard let url = stateURL, let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

nonisolated struct BroadcastState: Codable, Sendable, Equatable {
    var active: Bool
    var started: Date
    var elapsed: Double
    /// 0…1, recent loudness of the mixed signal
    var level: Double
    /// "system" | "both"
    var mode: String
    /// true once microphone buffers arrived (user switched the mic on in the picker)
    var micActive: Bool
    var updated: Date
    var error: String?
}

nonisolated struct BroadcastSidecar: Codable, Sendable {
    var title: String
    var created: String      // yyyy-MM-dd'T'HH:mm:ss local
    var duration: Double
    var source: String       // "system" | "both"
    var file: String         // "<uuid>.m4a"
}
