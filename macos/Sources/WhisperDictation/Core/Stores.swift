import AppKit
import Observation

// MARK: - Log

struct LogLine: Identifiable, Hashable {
    enum Level: String { case info, warn, error }
    let id = UUID()
    let date: Date
    let level: Level
    let message: String
}

@Observable
final class LogStore {
    static let shared = LogStore()
    private(set) var lines: [LogLine] = []

    @ObservationIgnored private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    func info(_ message: String) { append(.info, message) }
    func warn(_ message: String) { append(.warn, message) }
    func error(_ message: String) { append(.error, message) }

    private func append(_ level: LogLine.Level, _ message: String) {
        let line = LogLine(date: .now, level: level, message: message)
        lines.append(line)
        if lines.count > 2000 { lines.removeFirst(lines.count - 2000) }
        let text = "\(formatter.string(from: line.date)) [\(level.rawValue)] \(message)\n"
        Task.detached(priority: .utility) { LogFileWriter.append(text) }
    }

    func clear() { lines.removeAll() }

    var plainText: String {
        lines.map { "\(formatter.string(from: $0.date)) [\($0.level.rawValue)] \($0.message)" }.joined(separator: "\n")
    }
}

nonisolated enum LogFileWriter {
    private static let lock = NSLock()
    static func append(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        let url = AppPaths.logFile
        guard let data = text.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

// MARK: - Dictation history (GNOME: history.jsonl, newest 500, text + raw)

nonisolated struct DictationEntry: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var date: Date
    var text: String
    var raw: String?
    var duration: Double = 0
    var appName: String?
    var mode: String?

    var wordCount: Int { text.split(whereSeparator: \.isWhitespace).count }
}

@Observable
final class HistoryStore {
    static let shared = HistoryStore()
    private(set) var entries: [DictationEntry] = []

    private init() {
        if let data = try? Data(contentsOf: AppPaths.history),
           let decoded = try? JSONDecoder.iso.decode([DictationEntry].self, from: data) {
            entries = decoded
        }
    }

    func add(_ entry: DictationEntry) {
        guard !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        entries.insert(entry, at: 0)
        if entries.count > 500 { entries.removeLast(entries.count - 500) }
        save()
    }

    func delete(_ ids: Set<UUID>) {
        entries.removeAll { ids.contains($0.id) }
        save()
    }

    func clear() {
        entries.removeAll()
        save()
    }

    var today: [DictationEntry] { entries.filter { Calendar.current.isDateInToday($0.date) } }

    private func save() {
        let snapshot = entries
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder.pretty.encode(snapshot) {
                try? data.write(to: AppPaths.history, options: .atomic)
            }
        }
    }
}
