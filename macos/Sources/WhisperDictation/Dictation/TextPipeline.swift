import AppKit

/// Text post-processing ported from the GNOME daemon (common.py): dictionary prompt, replacements,
/// snippets with variables, voice commands, learning from corrections, per-app modes.
nonisolated enum TextPipeline {
    // MARK: Dictionary → initial prompt

    static func effectivePrompt(initialPrompt: String, dictionary: [String]) -> String {
        let terms = dictionary.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var prompt = initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !terms.isEmpty {
            prompt += (prompt.isEmpty ? "" : " ") + "Begriffe: " + terms.joined(separator: ", ") + "."
        }
        return prompt
    }

    // MARK: Replacements (case-insensitive, whole word; \b only where the term has word chars)

    static func applyReplacements(_ pairs: [Pair], to text: String) -> String {
        var out = text
        for pair in pairs {
            let wrong = pair.key.trimmingCharacters(in: .whitespaces)
            guard !wrong.isEmpty else { continue }
            let isWord: (Character?) -> Bool = { c in c.map { $0.isLetter || $0.isNumber || $0 == "_" } ?? false }
            let pattern = (isWord(wrong.first) ? "\\b" : "") + NSRegularExpression.escapedPattern(for: wrong)
                + (isWord(wrong.last) ? "\\b" : "")
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                                 withTemplate: NSRegularExpression.escapedTemplate(for: pair.value))
        }
        return out
    }

    // MARK: Snippets

    static func normalizeUtterance(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?;:\n\t")).lowercased()
    }

    static func matchSnippet(_ snippets: [Pair], text: String) -> String? {
        let spoken = normalizeUtterance(text)
        guard !spoken.isEmpty,
              let hit = snippets.first(where: { normalizeUtterance($0.key) == spoken }) else { return nil }
        return expandVariables(hit.value.replacingOccurrences(of: "\\n", with: "\n"))
    }

    @MainActor static func expandSnippet(_ text: String) -> String { expandVariables(text) }

    static func expandVariables(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "\\{\\{\\s*([A-Za-z]+)\\s*\\}\\}") else { return text }
        let ns = text as NSString
        var out = ""
        var last = 0
        let now = Date()
        let df = DateFormatter()
        df.locale = Locale(identifier: "de_DE")
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            let name = ns.substring(with: match.range(at: 1)).lowercased()
            switch name {
            case "date": df.dateFormat = "dd.MM.yyyy"; out += df.string(from: now)
            case "time": df.dateFormat = "HH:mm"; out += df.string(from: now)
            case "datetime": df.dateFormat = "dd.MM.yyyy HH:mm"; out += df.string(from: now)
            case "name": out += NSFullUserName()
            case "clipboard": out += NSPasteboard.general.string(forType: .string) ?? ""
            default: out += ns.substring(with: match.range)
            }
            last = match.range.location + match.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    // MARK: Voice commands (opt-in; "Punkt"/"Komma" deliberately excluded)

    static let voiceCommands: [(String, String)] = [
        ("neuer absatz", "\n\n"), ("neue zeile", "\n"), ("neuezeile", "\n"), ("doppelpunkt", ":"),
        ("bindestrich", "-"), ("fragezeichen", "?"), ("ausrufezeichen", "!"),
    ]

    static func applyVoiceCommands(_ text: String) -> String {
        var out = text
        for (phrase, replacement) in voiceCommands {
            out = out.replacingOccurrences(of: "\\b\(NSRegularExpression.escapedPattern(for: phrase))\\b",
                                           with: NSRegularExpression.escapedTemplate(for: replacement),
                                           options: [.regularExpression, .caseInsensitive])
        }
        out = out.replacingOccurrences(of: "[ \\t]+([:?!-])", with: "$1", options: .regularExpression)
        out = out.replacingOccurrences(of: "[ \\t]*\\n[ \\t]*", with: "\n", options: .regularExpression)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Learning from corrections (word-for-word swaps only)

    static func learnCorrections(original: String, edited: String, maxPairs: Int = 5) -> [Pair] {
        let a = original.split(whereSeparator: \.isWhitespace).map { String($0).trimmingCharacters(in: .punctuationCharacters) }
        let b = edited.split(whereSeparator: \.isWhitespace).map { String($0).trimmingCharacters(in: .punctuationCharacters) }
        guard !a.isEmpty, !b.isEmpty, a.count * b.count < 4_000_000 else { return [] }
        // LCS table → walk to find replace blocks of equal length.
        var dp = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                dp[i][j] = a[i].lowercased() == b[j].lowercased() ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var pairs: [Pair] = []
        var i = 0, j = 0
        var delA: [String] = [], insB: [String] = []
        func flush() {
            if !delA.isEmpty && delA.count == insB.count {
                for (w, r) in zip(delA, insB) where valid(w, r) && !pairs.contains(where: { $0.key == w }) {
                    pairs.append(Pair(key: w, value: r))
                }
            }
            delA.removeAll(); insB.removeAll()
        }
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, a[i].lowercased() == b[j].lowercased() {
                flush(); i += 1; j += 1
            } else if j < b.count && (i == a.count || dp[i][j + 1] >= dp[i + 1][j]) {
                insB.append(b[j]); j += 1
            } else {
                delA.append(a[i]); i += 1
            }
        }
        flush()
        return Array(pairs.prefix(maxPairs))
    }

    private static func valid(_ wrong: String, _ right: String) -> Bool {
        wrong.count >= 3 && right.count >= 3 && wrong.allSatisfy(\.isLetter) && right.allSatisfy(\.isLetter)
            && wrong.lowercased() != right.lowercased()
    }

    // MARK: Per-app modes (frontmost app name / bundle id, substring match in table order)

    static func perAppMode(_ rules: [Pair], app: NSRunningApplication?) -> DictationMode? {
        guard let app else { return nil }
        let haystack = ((app.localizedName ?? "") + " " + (app.bundleIdentifier ?? "")).lowercased()
        for rule in rules {
            let needle = rule.key.trimmingCharacters(in: .whitespaces).lowercased()
            if !needle.isEmpty, haystack.contains(needle), let mode = DictationMode(rawValue: rule.value) {
                return mode
            }
        }
        return nil
    }

    // MARK: "key = value" editors

    static func parsePairs(_ text: String) -> [Pair] {
        text.split(separator: "\n").compactMap { line in
            guard let eq = line.firstIndex(of: "=") else { return nil }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            return key.isEmpty ? nil : Pair(key: key, value: value)
        }
    }

    static func formatPairs(_ pairs: [Pair]) -> String {
        pairs.map { "\($0.key) = \($0.value)" }.joined(separator: "\n")
    }
}
