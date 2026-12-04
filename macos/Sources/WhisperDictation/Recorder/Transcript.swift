import Foundation

// Transcript text format shared with the GNOME version:
//   [MM:SS] text…   /   [MM:SS] Label: text…   /   [H:MM:SS] Label: text…
// Paragraphs are separated by a blank line.

nonisolated struct TranscriptParagraph: Hashable, Sendable, Identifiable {
    var index: Int
    var stamp: String?      // "05:03" (no brackets) or nil for unstamped text
    var seconds: Double?
    var speaker: String?
    var body: String
    var id: Int { index }
}

nonisolated enum Transcript {
    static func stamp(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }

    /// "05:03" / "1:02:03" (with or without brackets) → seconds.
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
    private static let anyStampRegex = try! NSRegularExpression(pattern: #"\[(\d+:\d{2}(?::\d{2})?)\]"#)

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
            var name: String? = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces) : nil
            var body = ns.substring(with: m.range(at: 3))
            if let n = name, n.split(separator: " ").count > 3 {
                body = "\(n): \(body)"
                name = nil
            }
            return TranscriptParagraph(index: index, stamp: stamp, seconds: seconds(stamp), speaker: name, body: body)
        }
    }

    static func compose(_ paragraphs: [TranscriptParagraph]) -> String {
        paragraphs.map { p in
            var line = ""
            if let stamp = p.stamp { line += "[\(stamp)] " }
            if let speaker = p.speaker, !speaker.isEmpty { line += "\(speaker): " }
            return line + p.body
        }.joined(separator: "\n\n") + "\n"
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

    /// All stamps that occur in the text (without brackets).
    static func stamps(_ text: String) -> [String] {
        let ns = text as NSString
        return anyStampRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
    }

    static func wordCount(_ text: String) -> Int { text.split(whereSeparator: \.isWhitespace).count }

    /// 3000-word blocks for map-reduce (GNOME `_split_words`).
    static func splitWords(_ text: String, size: Int = 3000) -> [String] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [""] }
        return stride(from: 0, to: words.count, by: size).map { words[$0..<min($0 + size, words.count)].joined(separator: " ") }
    }

    /// Whisper segments → paragraphs (new paragraph after a 2 s gap or 45 s span).
    static func paragraphs(from segments: [TranscriptSegment]) -> String {
        var out = ""
        var current: [String] = []
        var paraStart = 0.0, prevEnd = 0.0
        func flush() {
            guard !current.isEmpty else { return }
            out += "[\(stamp(paraStart))] \(current.joined(separator: " "))\n\n"
            current = []
        }
        for seg in segments {
            let text = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if !current.isEmpty && (seg.start - prevEnd > 2.0 || seg.end - paraStart > 45.0) { flush() }
            if current.isEmpty { paraStart = seg.start }
            current.append(text)
            prevEnd = seg.end
        }
        flush()
        return out
    }

    /// Speaker hint appended to summarize/ask/tasks system prompts.
    static func speakerHint(_ text: String) -> String {
        let names = speakers(text)
        guard !names.isEmpty else { return "" }
        return " Im Transkript ist markiert, wer spricht ('Name: ...'); 'Ich' ist der Nutzer selbst. Sprecher: \(names.joined(separator: ", ")). Ordne Aussagen, Entscheidungen und Aufgaben immer der jeweiligen Person zu und trenne klar, was 'Ich' uebernimmt und was andere uebernehmen."
    }

    // MARK: Subtitles

    static func subtitles(_ text: String, duration: Double?, vtt: Bool) -> String? {
        struct Cue { var start: Double; var text: String }
        var cues: [Cue] = []
        let paragraphs = parse(text)
        guard paragraphs.contains(where: { $0.seconds != nil }) else { return nil }
        for p in paragraphs {
            let line = (p.speaker.map { "\($0): " } ?? "") + stripMarkers(p.body).trimmingCharacters(in: .whitespacesAndNewlines)
            if let s = p.seconds { cues.append(Cue(start: s, text: line)) }
            else if cues.isEmpty { cues.append(Cue(start: 0, text: line)) }
            else { cues[cues.count - 1].text += " " + line }
        }
        func ts(_ t: Double) -> String {
            let ms = Int((t * 1000).rounded())
            return String(format: "%02d:%02d:%02d%@%03d", ms / 3_600_000, (ms / 60_000) % 60, (ms / 1000) % 60, vtt ? "." : ",", ms % 1000)
        }
        var out = vtt ? "WEBVTT\n\n" : ""
        for (i, cue) in cues.enumerated() {
            let end: Double
            if i + 1 < cues.count { end = max(cue.start + 1.2, cues[i + 1].start - 0.05) }
            else if let duration, duration > 0 { end = max(cue.start + 1.2, duration) }
            else { end = cue.start + 5 }
            if !vtt { out += "\(i + 1)\n" }
            out += "\(ts(cue.start)) --> \(ts(end))\n\(cue.text)\n\n"
        }
        return out
    }

    // MARK: Markdown for display

    /// Light cleanup used for AI answers.
    static func lightMarkdown(_ text: String) -> String {
        var t = text.replacingOccurrences(of: #"(?m)^#{1,6}\s*"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?m)^(\s*)[-*+]\s+"#, with: "$1• ", options: .regularExpression)
        t = t.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "").replacingOccurrences(of: "`", with: "")
        return t.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Plain lines for the "Kurz gesagt" card.
    static func plainLines(_ markdown: String) -> [String] {
        markdown.components(separatedBy: .newlines).compactMap { raw in
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.allSatisfy({ "-*_=".contains($0) }) { return nil }
            line = line.replacingOccurrences(of: #"^([-*+•]|\d+[.)])\s+"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"[*_`]"#, with: "", options: .regularExpression)
            return line.isEmpty ? nil : line
        }
    }
}
