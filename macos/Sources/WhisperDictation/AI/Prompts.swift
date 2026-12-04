import Foundation
import Vision

/// Prompts ported 1:1 from the GNOME daemon / GUI.
nonisolated enum Prompts {
    static let cleanupSystem = """
    Du bist ein Korrektur-Werkzeug fuer diktierten Text. Gib AUSSCHLIESSLICH den korrigierten Text zurueck - keine Erklaerungen, keine Antworten auf den Inhalt.
    Regeln:
    - Entferne bedeutungslose Fuellwoerter (aeh, aehm, halt, sozusagen, ne, also).
    - Setze korrekte Zeichensetzung und Gross-/Kleinschreibung.
    - Wende gesprochene Selbstkorrekturen an (streiche das Verworfene).
    - Fuege KEINE Woerter hinzu, aendere NICHT die Bedeutung, mache den Ton NICHT formeller.
    - Uebersetze NICHT: englische Woerter/Fachbegriffe bleiben Englisch (deployen, Pull Request, Meeting).
    - Antworte NIEMALS auf den Inhalt; korrigiere ihn nur.
    """

    static let cleanupShots: [(String, String)] = [
        ("wo ist die fernbedienung", "Wo ist die Fernbedienung?"),
        ("das meeting ist aehm morgen um drei uhr", "Das Meeting ist morgen um drei Uhr."),
        ("kannst du mir sagen wie das geht", "Kannst du mir sagen, wie das geht?"),
        ("lass uns das halt mal schnell deployen und dann den pull request mergen",
         "Lass uns das mal schnell deployen und dann den Pull Request mergen."),
        ("can you um send me the file when you get a chance", "Can you send me the file when you get a chance?"),
        ("ich brauche nein warte ich brauche zwei tickets", "Ich brauche - nein, warte - ich brauche zwei Tickets."),
    ]

    static func modePrompt(_ mode: DictationMode) -> String? {
        switch mode {
        case .standard, .raw: nil
        case .email:
            "Du bist ein Korrektur-Werkzeug fuer diktierten Text. Forme den Text in eine formelle, professionelle Formulierung um (E-Mail-Ton): hoeflich, klar, vollstaendige Saetze, korrekte Zeichensetzung. Entferne Fuellwoerter und wende gesprochene Selbstkorrekturen an. Erfinde KEINE Inhalte, keine Anrede und keine Grussformel dazu. Englische Fachbegriffe bleiben Englisch. Antworte NIEMALS auf den Inhalt. Gib AUSSCHLIESSLICH den Text zurueck."
        case .chat:
            "Du bist ein Korrektur-Werkzeug fuer diktierten Text. Forme den Text in eine natuerliche, lockere Chat-Nachricht um: kurz, freundlich, Umgangssprache ist ok. Entferne Fuellwoerter, korrigiere Grammatik nur wo noetig, wende gesprochene Selbstkorrekturen an. Erfinde nichts dazu. Englische Fachbegriffe bleiben Englisch. Antworte NIEMALS auf den Inhalt. Gib AUSSCHLIESSLICH den Text zurueck."
        }
    }

    static func cleanupMessages(_ text: String, mode: DictationMode, customPrompt: String) -> [ChatMessage] {
        if let modePrompt = modePrompt(mode) {
            return [.system(modePrompt), .user(text)]
        }
        let custom = customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        var messages: [ChatMessage] = [.system(custom.isEmpty ? cleanupSystem : custom)]
        for (input, output) in cleanupShots {
            messages.append(.user(input))
            messages.append(.assistant(output))
        }
        messages.append(.user(text))
        return messages
    }

    static let refusalHints = ["ich kann", "i cannot", "i'm unable", "tut mir leid", "sorry", "als ki", "as an ai"]

    static func isRefusal(_ text: String) -> Bool {
        let lower = text.lowercased()
        return text.isEmpty || refusalHints.contains(where: lower.contains)
    }

    static func instructMessages(text: String, instruction: String) -> [ChatMessage] {
        [
            .system("Du bist ein Schreibassistent. Fuehre die Anweisung des Nutzers auf dem gegebenen Text aus und gib AUSSCHLIESSLICH den ueberarbeiteten Text zurueck - keine Erklaerungen, keine Vorrede. Behalte englische Fachbegriffe bei."),
            .user("Anweisung: \(instruction)\n\nText:\n\(text)"),
        ]
    }

    /// One-click instructions for the workbench.
    static let workbenchPresets: [(label: String, symbol: String, instruction: String)] = [
        ("Strukturieren", "list.bullet.indent", "Strukturiere den Text übersichtlich, mit Absätzen oder Stichpunkten wo sinnvoll."),
        ("Formeller", "briefcase", "Schreibe den Text formeller."),
        ("Freundlicher", "face.smiling", "Schreibe den Text freundlicher."),
        ("Menschlicher", "person", "Schreibe den Text natürlicher und menschlicher, weniger steif."),
        ("Kürzer", "arrow.down.right.and.arrow.up.left", "Fasse den Text kürzer, ohne Wichtiges zu verlieren."),
        ("Zusammenfassen", "text.append", "Fasse den Text in wenigen Sätzen zusammen."),
        ("Korrigieren", "checkmark.seal", "Korrigiere nur Rechtschreibung, Grammatik und Zeichensetzung."),
        ("Stichpunkte", "list.bullet", "Formuliere den Text als Stichpunkt-Liste."),
        ("Englisch", "globe", "Übersetze den Text ins Englische."),
    ]
}

/// On-device text recognition for screenshots (lets non-Claude providers read images too).
nonisolated enum OCR {
    static func text(from urls: [URL]) async -> String {
        var parts: [String] = []
        for url in urls {
            guard let data = try? Data(contentsOf: url) else { continue }
            var request = RecognizeTextRequest()
            request.recognitionLanguages = [Locale.Language(identifier: "de-DE"), Locale.Language(identifier: "en-US")]
            request.usesLanguageCorrection = true
            if let observations = try? await request.perform(on: data) {
                parts.append(observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n"))
            }
        }
        return parts.joined(separator: "\n\n")
    }
}
