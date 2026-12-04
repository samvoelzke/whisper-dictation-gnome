import Foundation

/// Everything lives in Application Support and is excluded from iCloud backup:
/// recordings never leave the phone except to the home server.
nonisolated enum Paths {
    static var support: URL {
        let url = URL.applicationSupportDirectory.appending(path: "WhisperRekorder", directoryHint: .isDirectory)
        ensure(url)
        return url
    }

    /// Own recordings (before / after upload).
    static var recordings: URL { sub("Recordings") }
    /// Mirror of the hub's files (`<cache>/recordings/<base>.meta.json`, audio, …).
    static var cache: URL { sub("HubCache") }
    /// Multipart bodies for background uploads.
    static var uploads: URL { sub("Uploads") }
    /// DEBUG: audio files dropped here are imported on launch (simulator tests).
    static var importInbox: URL { sub("Import") }

    static var queueFile: URL { support.appending(path: "queue.json") }
    static var indexFile: URL { support.appending(path: "hub-index.json") }
    static var asksFile: URL { support.appending(path: "asks.json") }

    private static func sub(_ name: String) -> URL {
        let url = support.appending(path: name, directoryHint: .isDirectory)
        ensure(url)
        return url
    }

    private static func ensure(_ url: URL) {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
    }

    static func writeJSON<T: Encodable>(_ value: T, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]
        if let data = try? encoder.encode(value) { try? data.write(to: url, options: .atomic) }
    }

    static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
