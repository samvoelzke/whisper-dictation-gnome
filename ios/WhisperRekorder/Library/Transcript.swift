import Foundation

// Transcript text format shared with the Mac / GNOME apps:
//   [MM:SS] text…   /   [MM:SS] Name: text…   /   [H:MM:SS] Name: text…
// Paragraphs are separated by a blank line. Regexes are the Mac app's (Recorder/Transcript.swift).

nonisolated struct TranscriptParagraph: Hashable, Sendable, Identifiable {
    var index: Int
    var stamp: String?
    var seconds: Double?
    var speaker: String?
    var body: String
    var id: Int { index }
}

nonisolated enum Transcript {
    static func seconds(_ stamp: String) -> Double? {
        let parts = stamp.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).split(separator: ":").compactMap { Int($0) }
        switch parts.count {
        case 2: return Double(parts[0] * 60 + parts[1])
        case 3: return Double(parts[0] * 3600 + parts[1] * 60 + parts[2])
        default: return nil
        }
    }

    private static let paragraphRegex = try! NSRegularExpression(
        pattern: #"^\[(\d+:\d{2}(?::\d{2})?)\]\s*(?:([^:\n\[\]]{1,24}):\s+)?(.*)$"#, options: [.dotMatchesLineSeparators])
    private static let markerRegex = try! NSRegularExpression(pattern: #"\[\d+:\d{2}(?::\d{2})?\] ?"#)
    private static let labelRegex = try! NSRegularExpression(
        pattern: #"^\[\d+:\d{2}(?::\d{2})?\]\s+([^:\n]{1,20}):\s"#, options: [.anchorsMatchLines])

    static func rawParagraphs(_ text: String) -> [String] {
        text.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    static func parse(_ text: String) -> [TranscriptParagraph] {
        rawParagraphs(text).enumerated().map { index, para in
            let ns = para as NSString
            guard let m = paragraphRegex.firstMatch(in: para, range: NSRange(location: 0, length: ns.length)) else {
                return TranscriptParagraph(index: index, stamp: nil, seconds: nil, speaker: nil, body: para)
            }
            let stamp = ns.substring(with: m.range(at: 1))
            var name: String? = m.range(at: 2).location != NSNotFound
                ? ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces) : nil
            var body = ns.substring(with: m.range(at: 3))
            if let n = name, n.split(separator: " ").count > 3 {
                body = "\(n): \(body)"
                name = nil
            }
            return TranscriptParagraph(index: index, stamp: stamp, seconds: seconds(stamp), speaker: name, body: body)
        }
    }

    static func stripMarkers(_ text: String) -> String {
        markerRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
    }

    /// Distinct speaker labels in order of first appearance.
    static func speakers(_ text: String) -> [String] {
        var seen: [String] = []
        let ns = text as NSString
        for m in labelRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
            if !seen.contains(name) { seen.append(name) }
        }
        return seen
    }

    /// Plain lines for the "Kurz gesagt" card (Mac `plainLines`).
    static func plainLines(_ markdown: String) -> [String] {
        markdown.components(separatedBy: .newlines).compactMap { raw in
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.allSatisfy({ "-*_=".contains($0) }) { return nil }
            line = line.replacingOccurrences(of: #"^>\s*"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"^([-*+•]|\d+[.)])\s+"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"[*_`]"#, with: "", options: .regularExpression)
            return line.isEmpty ? nil : line
        }
    }

    /// Light cleanup used for AI answers.
    static func lightMarkdown(_ text: String) -> String {
        var t = text.replacingOccurrences(of: #"(?m)^#{1,6}\s*"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?m)^(\s*)[-*+]\s+"#, with: "$1• ", options: .regularExpression)
        t = t.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "").replacingOccurrences(of: "`", with: "")
        return t.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
