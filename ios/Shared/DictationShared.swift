import Foundation

// Contract between the app (dictation session + WhisperKit) and the keyboard extension
// "Whisper Tastatur". Both share the App Group `group.io.whisperdictation.recorder`.
//
// Flow:
//  1. Keyboard (Full Access) reads `dictation-state.json`. If no live session (`isLive` false),
//     it opens `whisperrekorder://dictate`; the app starts a session (audio session active,
//     microphone engine running in the background) and asks the user to swipe back.
//  2. Mic key: keyboard posts Darwin notification `start`; the app records (16 kHz mono) and
//     rewrites the state file ~10×/s with `phase = "recording"` and `level`.
//  3. Mic key again: keyboard posts `stop`; app sets `phase = "transcribing"`, runs WhisperKit,
//     writes `dictation-result.json` and posts `result`. The keyboard inserts `text` once per `id`.
//  4. `cancel` discards a running recording. The session ends after ~5 min without use.

nonisolated enum DictationShared {
    static let appGroup = "group.io.whisperdictation.recorder"
    static let dictateURL = URL(string: "whisperrekorder://dictate")!

    enum Note {
        static let start = "io.whisperdictation.recorder.dictation.start"
        static let stop = "io.whisperdictation.recorder.dictation.stop"
        static let cancel = "io.whisperdictation.recorder.dictation.cancel"
        static let state = "io.whisperdictation.recorder.dictation.state"
        static let result = "io.whisperdictation.recorder.dictation.result"
    }

    static var container: URL? { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) }
    static var stateURL: URL? { container?.appending(path: "dictation-state.json") }
    static var resultURL: URL? { container?.appending(path: "dictation-result.json") }

    static func readState() -> DictationState? {
        guard let url = stateURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DictationState.self, from: data)
    }

    static func writeState(_ state: DictationState) {
        guard let url = stateURL, let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func readResult() -> DictationResult? {
        guard let url = resultURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DictationResult.self, from: data)
    }

    static func writeResult(_ result: DictationResult) {
        guard let url = resultURL, let data = try? JSONEncoder().encode(result) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func post(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(name as CFString), nil, nil, true)
    }
}

nonisolated struct DictationState: Codable, Sendable, Equatable {
    /// "idle" (session ready), "recording", "transcribing", "loading" (model loads), "error", "off"
    var phase: String
    /// Session running in the app (microphone engine active).
    var sessionActive: Bool
    /// Heartbeat – the app rewrites the file at least every 2 s while the session runs.
    var updated: Date
    /// 0…1 while recording
    var level: Double
    var elapsed: Double
    /// Error or hint for the keyboard ("Modell wird geladen …").
    var message: String?

    /// A session the keyboard can use right now.
    var isLive: Bool { sessionActive && updated.timeIntervalSinceNow > -6 }
}

nonisolated struct DictationResult: Codable, Sendable, Equatable {
    var id: UUID
    var text: String
    var at: Date
}
