import AppKit

nonisolated enum AppPaths {
    private static func dir(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// ~/Library/Application Support/Whisper Dictation
    static var support: URL { dir(URL.applicationSupportDirectory.appending(path: "Whisper Dictation", directoryHint: .isDirectory)) }
    static var configFile: URL { support.appending(path: "config.json") }
    static var models: URL { dir(support.appending(path: "Models", directoryHint: .isDirectory)) }
    static var history: URL { support.appending(path: "history.json") }
    static var recordings: URL { dir(support.appending(path: "Recordings", directoryHint: .isDirectory)) }
    static var inbox: URL { dir(support.appending(path: "Inbox", directoryHint: .isDirectory)) }
    static var voices: URL { dir(support.appending(path: "Voices", directoryHint: .isDirectory)) }
    static var tasksFile: URL { support.appending(path: "tasks.json") }
    static var assistantFile: URL { support.appending(path: "assistant.json") }
    static var memoryDB: URL { support.appending(path: "memory.db") }
    /// Learned memory facts as JSON, published to the home server for the iPhone.
    static var memoryFactsExport: URL { support.appending(path: "memory-facts.json") }
    /// The most recent dictation audio (16 kHz mono), overwritten on every dictation.
    static var lastDictation: URL { support.appending(path: "letztes-diktat.caf") }

    static var logs: URL { dir(URL.libraryDirectory.appending(path: "Logs/Whisper Dictation", directoryHint: .isDirectory)) }
    static var logFile: URL { logs.appending(path: "dictation.log") }

    static func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey], options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return total
    }

    static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

nonisolated extension JSONEncoder {
    static var pretty: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }
}

nonisolated extension JSONDecoder {
    static var iso: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

nonisolated func formatClock(_ seconds: Double) -> String {
    let s = max(0, Int(seconds.rounded(.down)))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}

nonisolated func formatDuration(_ seconds: Double) -> String {
    let m = Int(seconds / 60)
    if m >= 60 { return "\(m / 60) Std. \(m % 60) Min." }
    if m >= 1 { return "\(m) Min." }
    return "\(Int(seconds)) s"
}
