import UIKit

/// Vorschläge für die Leiste über den Tasten: UITextChecker (Deutsch) + Textersetzungen aus UILexicon.
final class Suggester {
    private let checker = UITextChecker()
    /// userInput → documentText (Textersetzungen, Kontakte …)
    private var lexicon: [String: String] = [:]
    private var lexiconLower: [String: String] = [:]

    let language: String = {
        let available = UITextChecker.availableLanguages
        if available.contains("de_DE") { return "de_DE" }
        if let de = available.first(where: { $0.hasPrefix("de") }) { return de }
        return "de_DE"
    }()

    func setLexicon(_ entries: [(String, String)]) {
        var map: [String: String] = [:]
        var lower: [String: String] = [:]
        for (input, text) in entries where !input.isEmpty && !text.isEmpty {
            map[input] = text
            lower[input.lowercased()] = text
        }
        lexicon = map
        lexiconLower = lower
    }

    /// Textersetzung für ein fertig getipptes Wort (genau wie eingegeben).
    func replacement(for word: String) -> String? {
        guard let text = lexicon[word], text != word else { return nil }
        return text
    }

    /// Bis zu zwei Vorschläge für das angefangene Wort.
    func suggestions(for word: String) -> [String] {
        guard !word.isEmpty else { return [] }
        var out: [String] = []
        if let text = lexiconLower[word.lowercased()], text != word { out.append(text) }

        let ns = word as NSString
        let range = NSRange(location: 0, length: ns.length)
        let misspelled = checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: language)
        if misspelled.location != NSNotFound {
            out += checker.guesses(forWordRange: misspelled, in: word, language: language) ?? []
        }
        out += checker.completions(forPartialWordRange: range, in: word, language: language) ?? []

        // Großschreibung des Wortanfangs übernehmen (z. B. am Satzanfang).
        let capitalized = word.first.map { $0.isUppercase } ?? false
        var seen = Set<String>([word.lowercased()])
        var result: [String] = []
        for candidate in out {
            var c = candidate
            if capitalized, let first = c.first, first.isLowercase { c = first.uppercased() + c.dropFirst() }
            let key = c.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            result.append(c)
            if result.count == 2 { break }
        }
        return result
    }
}

enum TextContext {
    /// Zeichen, die zu einem Wort gehören.
    static func isWordChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "'" || c == "’" || c == "-"
    }

    /// Das gerade getippte (unvollständige) Wort direkt vor dem Cursor.
    static func currentWord(before: String?) -> String {
        guard let before, let last = before.last, isWordChar(last) else { return "" }
        return String(before.reversed().prefix { isWordChar($0) }.reversed())
    }

    /// Zeichenzahl, die „Wort löschen“ entfernt (Leerraum + Wort davor).
    static func wordDeletionCount(before: String?) -> Int {
        guard let before, !before.isEmpty else { return 1 }
        var count = 0
        var chars = Array(before)
        while let last = chars.last, last.isWhitespace { count += 1; chars.removeLast() }
        if let last = chars.last, isWordChar(last) {
            while let l = chars.last, isWordChar(l) { count += 1; chars.removeLast() }
        } else if !chars.isEmpty {
            count += 1
        }
        return max(1, count)
    }

    /// Satzanfang: leer oder nach „. “, „! “, „? “ bzw. Zeilenumbruch.
    static func atSentenceStart(before: String?) -> Bool {
        guard let before else { return true }
        let trimmed = before.replacingOccurrences(of: #"[ \t]+$"#, with: "", options: .regularExpression)
        if trimmed.isEmpty { return true }
        if before.last == "\n" { return true }
        guard before.last?.isWhitespace == true, let last = trimmed.last else { return false }
        return ".!?…".contains(last)
    }

    /// Wortanfang (für Autocapitalization „Wörter“).
    static func atWordStart(before: String?) -> Bool {
        guard let last = before?.last else { return true }
        return last.isWhitespace
    }
}
