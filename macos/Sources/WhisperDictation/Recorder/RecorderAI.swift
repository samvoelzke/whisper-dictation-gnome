import Foundation

// AI steps for recordings – prompts verbatim from the GNOME recorder.py.

nonisolated struct NotePresetDef: Hashable, Sendable {
    let label: String
    let subtitle: String
    let focus: String
    let symbol: String

    static let builtIn: [NotePresetDef] = [
        .init(label: "Zusammenfassung", subtitle: "Kurz und knapp: die wichtigsten Inhalte",
              focus: "die wichtigsten Inhalte und Kernaussagen — als kompakte Zusammenfassung", symbol: "text.alignleft"),
        .init(label: "Protokoll", subtitle: "Themen, Entscheidungen und nächste Schritte",
              focus: "besprochene Themen und getroffene Entscheidungen — als Protokoll, mit einem Abschnitt 'Nächste Schritte' für die daraus resultierenden Aufgaben",
              symbol: "list.bullet.clipboard"),
        .init(label: "Vorlesungsnotizen", subtitle: "Lernstoff, Definitionen, Beispiele",
              focus: "prüfungsrelevante Inhalte, Definitionen und Beispiele — als strukturierte Lernnotizen", symbol: "book"),
        .init(label: "Aufgaben", subtitle: "To-do-Liste mit Verantwortlichen und Fristen",
              focus: "Aufgaben, Verantwortliche und Fristen — als kompakte Aufgabenliste", symbol: "checklist"),
    ]

    static func named(_ label: String) -> NotePresetDef? { builtIn.first { $0.label == label } }

    /// Display label of a stored note (GNOME `_note_label`).
    static func displayLabel(_ note: RecordingNote) -> String {
        if note.label == "Action-Items" { return "Aufgaben" }
        if !note.label.isEmpty && note.label != "Notiz" { return note.label }
        if let preset = builtIn.first(where: { $0.focus == note.focus }) { return preset.label }
        let t = note.text.lowercased()
        if t.contains("protokoll") { return "Protokoll" }
        if t.contains("action-item") || t.contains("aufgaben") { return "Aufgaben" }
        if t.contains("lernnotizen") || t.contains("prüfungsrelevant") { return "Vorlesungsnotizen" }
        return "Zusammenfassung"
    }

    static func symbol(for label: String) -> String { named(label)?.symbol ?? "sparkles" }
}

nonisolated enum RecorderAI {
    static let defaultFocus = "die wichtigsten Inhalte, Kernaussagen und Action-Items"

    static let style = "Beginne DIREKT mit dem Inhalt — keine Hauptueberschrift, kein Titel, keine Vorrede. Passe den Umfang der Laenge an: kurze Aufnahme = wenige praegnante Stichpunkte ohne Gliederungs-Geruest; nur bei langen Aufnahmen ##-Abschnitte. Keine leeren oder inhaltslosen Abschnitte."

    // MARK: Organize (kind + title + folder in one call)

    struct OrganizeResult: Sendable { var changes: [String: String] = [:]; var skipped: String? }

    static func excerpt(_ transcript: String) -> String {
        var paras = Transcript.rawParagraphs(transcript)
        let n = paras.count
        if n > 60 {
            paras = Array(paras[0..<30]) + ["[…]"] + Array(paras[(n / 2)..<min(n, n / 2 + 15)]) + ["[…]"] + Array(paras[(n - 15)...])
        }
        return String(paras.map { String($0.prefix(300)) }.joined(separator: "\n").prefix(9000))
    }

    static func organize(_ base: String, client: LLMClient, folders: [String], autoFolder: Bool, force: Bool = false) async throws -> OrganizeResult {
        guard var meta = RecordingLibrary.readMeta(base) else { return OrganizeResult(skipped: "no_transcript") }
        let transcript = RecordingLibrary.transcript(base)
        guard !transcript.isEmpty else { return OrganizeResult(skipped: "no_transcript") }
        guard Transcript.wordCount(Transcript.stripMarkers(transcript)) >= 15 else { return OrganizeResult(skipped: "too_short") }

        let hint = folders.isEmpty ? "Es gibt noch keine Ordner." : "Vorhandene Ordner (Unterordner mit /): " + folders.joined(separator: "; ")
        let system = """
        Du ordnest Audio-Aufnahmen ein. Antworte nur mit JSON: {"kind": "meeting|vorlesung|memo", "title": "...", "folder": "..."}.
        kind: meeting = Gespräch, Call oder Besprechung mit mehreren Personen; vorlesung = Vortrag, Vorlesung, Lehrvideo, Tutorial (einer erklärt Stoff); memo = kurze Sprachnotiz an sich selbst.
        title: 3 bis 7 Wörter, konkret und sachlich, worum es geht (Thema, Kunde, Fach), in der Sprache des Transkripts, ohne Datum, ohne Anführungszeichen. Erfinde keine Namen.
        folder: Nimm einen vorhandenen Ordner, wenn er klar passt (auch einen Unterordner). Sonst schlage einen kurzen neuen Ordner vor, aber nur für ein klar wiederkehrendes Thema wie eine Firma, einen Kunden oder ein Studienfach. Im Zweifel leerer String.
        \(hint)
        """
        let speakers = Transcript.speakers(transcript)
        let user = "Dauer: \(Int(meta.durationSeconds / 60)) Minuten. Sprecher: \(speakers.isEmpty ? "unbekannt" : speakers.joined(separator: ", ")).\n\nTranskript (Auszug):\n\(excerpt(transcript))"
        let schema = #"{"type":"object","properties":{"kind":{"type":"string","enum":["meeting","vorlesung","memo"]},"title":{"type":"string"},"folder":{"type":"string"}},"required":["kind","title","folder"],"additionalProperties":false}"#
        let json = try await client.chat([.system(system), .user(user)], temperature: 0.2, timeout: 180, jsonSchema: schema)
        guard let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw LLMError.claudeFailed("unerwartete KI-Antwort")
        }
        var result = OrganizeResult()
        if let k = (obj["kind"] as? String)?.lowercased(), let kind = RecordingKind(rawValue: k), kind != meta.kind {
            meta.kind = kind; result.changes["kind"] = k
        }
        let title = cleanTitle(obj["title"] as? String ?? "")
        if !title.isEmpty, meta.titleSource != "user", title != meta.title {
            meta.title = title; meta.titleSource = "auto"; result.changes["title"] = title
        }
        let folder = RecordingLibrary.normalizeFolder(obj["folder"] as? String ?? "")
        if !folder.isEmpty, autoFolder, force || (meta.folder ?? "").isEmpty, meta.folderSource != "user", folder != meta.folder {
            meta.folder = folder; meta.folderSource = "auto"; result.changes["folder"] = folder
        }
        if !result.changes.isEmpty { RecordingLibrary.writeMeta(base, meta) }
        return result
    }

    static func cleanTitle(_ raw: String) -> String {
        let first = raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"„“"))
            .components(separatedBy: .newlines).first ?? ""
        return String(first.trimmingCharacters(in: .whitespaces).prefix(80))
    }

    /// Legacy fallback when organize throws.
    static func autoTitle(_ base: String, client: LLMClient) async {
        guard var meta = RecordingLibrary.readMeta(base), meta.title.isEmpty || meta.title == "Aufnahme" else { return }
        let excerpt = String(Transcript.stripMarkers(RecordingLibrary.transcript(base)).prefix(2500))
        guard Transcript.wordCount(excerpt) >= 20 else { return }
        let system = "Du benennst Audio-Aufnahmen. Antworte NUR mit einem kurzen, praegnanten Titel (3-6 Woerter, keine Anfuehrungszeichen). WICHTIG: Der Titel muss in DERSELBEN Sprache sein wie das Transkript — englisches Transkript = englischer Titel. Erfinde keine Woerter."
        guard let answer = try? await client.chat([.system(system), .user("Transkript-Anfang:\n\(excerpt)")], temperature: 0.3, timeout: 60) else { return }
        let title = cleanTitle(answer)
        guard !title.isEmpty else { return }
        meta.title = title
        RecordingLibrary.writeMeta(base, meta)
    }

    // MARK: Kind

    static func classifyKind(_ base: String, client: LLMClient) async -> RecordingKind {
        let meta = RecordingLibrary.readMeta(base)
        let duration = meta?.durationSeconds ?? 0
        let transcript = RecordingLibrary.transcript(base)
        let speakers = Transcript.speakers(transcript)
        if duration < 180 && speakers.count <= 1 { return .memo }
        let condensed = Transcript.rawParagraphs(transcript).prefix(80).map { String($0.prefix(120)) }.joined(separator: "\n")
        let system = "Du klassifizierst Audio-Aufnahmen anhand des Transkripts. Antworte mit GENAU EINEM Wort: 'meeting' (Gespraech/Call mit mehreren Personen), 'vorlesung' (Vortrag/Vorlesung/Lehrvideo — einer erklaert Stoff) oder 'memo' (kurze Sprachnotiz an sich selbst)."
        if let answer = try? await client.chat([.system(system), .user(condensed)], temperature: 0.3, timeout: 90) {
            let a = answer.lowercased()
            for kind in [RecordingKind.meeting, .vorlesung, .memo] where a.contains(kind.rawValue) { return kind }
        }
        if speakers.count >= 2 { return .meeting }
        return duration >= 900 ? .vorlesung : .memo
    }

    /// Kind → first AI document (Protokoll / Lernnotizen / Zusammenfassung).
    static func autoNote(_ base: String, client: LLMClient) async throws {
        guard RecordingLibrary.readNotes(base).isEmpty else { return }
        let transcript = RecordingLibrary.transcript(base)
        guard Transcript.wordCount(Transcript.stripMarkers(transcript)) >= 40, var meta = RecordingLibrary.readMeta(base) else { return }
        let kind: RecordingKind
        if let k = meta.kind { kind = k } else {
            kind = await classifyKind(base, client: client)
            meta.kind = kind
            RecordingLibrary.writeMeta(base, meta)
        }
        let preset: NotePresetDef
        switch kind {
        case .meeting: preset = NotePresetDef.named("Protokoll")!
        case .vorlesung: preset = NotePresetDef.named("Vorlesungsnotizen")!
        case .memo: preset = NotePresetDef.named("Zusammenfassung")!
        }
        try await summarize(base, focus: preset.focus, label: preset.label, client: client)
    }

    // MARK: Summarize (map-reduce over 3000-word blocks)

    @discardableResult
    static func summarize(_ base: String, focus: String?, label: String?, client: LLMClient) async throws -> String {
        let raw = RecordingLibrary.transcript(base)
        let transcript = Transcript.stripMarkers(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else { throw LLMError.claudeFailed("Leeres Transkript") }
        let focus = (focus?.isEmpty == false) ? focus! : defaultFocus
        let hint = Transcript.speakerHint(raw)
        let blocks = Transcript.splitWords(transcript)
        var summary: String
        if blocks.count == 1 {
            let system = "Du bist ein praeziser Notiz-Assistent. Antworte auf Deutsch, behalte englische Fachbegriffe bei und erfinde nichts. " + style + hint
            let user = "Erstelle aus dieser Transkription kompakte Markdown-Notizen (Stichpunkte, ggf. ##-Abschnitte). Fokus: \(focus).\n\n\(transcript)"
            summary = try await client.chat([.system(system), .user(user)], temperature: 0.3, timeout: 300)
        } else {
            var partials: [String] = []
            for (i, block) in blocks.enumerated() {
                let system = "Du bist ein praeziser Notiz-Assistent. Behalte englische Fachbegriffe bei, erfinde nichts." + hint
                let user = "Fasse diesen Abschnitt einer laengeren Aufnahme stichpunktartig zusammen. Fokus: \(focus).\n\nAbschnitt \(i + 1)/\(blocks.count):\n\(block)"
                partials.append(try await client.chat([.system(system), .user(user)], temperature: 0.3, timeout: 300))
            }
            let system = "Du bist ein praeziser Notiz-Assistent. Antworte auf Deutsch, behalte englische Fachbegriffe bei, erfinde nichts. " + style + hint
            let user = "Hier sind Teil-Zusammenfassungen einer langen Aufnahme (in Reihenfolge). Fuege sie zu EINER zusammenhaengenden, gut strukturierten Zusammenfassung mit ##-Abschnitten und Stichpunkten zusammen. Fokus: \(focus).\n\n" + partials.joined(separator: "\n\n")
            summary = try await client.chat([.system(system), .user(user)], temperature: 0.3, timeout: 420)
        }
        summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { throw LLMError.claudeFailed("leere Antwort der KI") }
        RecordingLibrary.appendNote(base, RecordingNote(label: String((label?.isEmpty == false ? label! : "Zusammenfassung").prefix(30)),
                                                        focus: focus, created: RecordingLibrary.nowISO(), text: summary))
        return summary
    }

    // MARK: Chapters

    static func chapters(_ base: String, client: LLMClient) async throws -> [Chapter] {
        let transcript = RecordingLibrary.transcript(base)
        // Long recordings: evenly sample paragraphs so the prompt stays ~14k characters.
        var paras = Transcript.rawParagraphs(transcript).map { String($0.prefix(160)) }
        let budget = 14_000
        let total = paras.reduce(0) { $0 + $1.count + 1 }
        if total > budget {
            let step = Double(total) / Double(budget)
            paras = stride(from: 0.0, to: Double(paras.count), by: step).map { paras[Int($0)] }
        }
        let condensed = paras.joined(separator: "\n")
        let system = #"Du erstellst Kapitelmarken fuer eine Audio-Aufnahme, wie YouTube-Kapitel. Antworte AUSSCHLIESSLICH mit einer JSON-Liste: [{"time": "mm:ss", "title": "..."}]. Verwende NUR Zeitmarken, die im Text vorkommen. 3 bis 8 Kapitel, Titel maximal 5 Woerter, in der Sprache des Inhalts. Das erste Kapitel beginnt bei der ersten Zeitmarke."#
        let answer = try await client.chat([.system(system), .user(condensed)], temperature: 0.3, timeout: 240)
        guard let start = answer.firstIndex(of: "["), let end = answer.lastIndex(of: "]"), start < end,
              let list = try? JSONSerialization.jsonObject(with: Data(answer[start...end].utf8)) as? [[String: Any]] else {
            throw LLMError.noJSON
        }
        let valid = Set(Transcript.stamps(transcript))
        let chapters: [Chapter] = list.compactMap { item in
            guard let time = (item["time"] as? String)?.trimmingCharacters(in: .whitespaces), valid.contains(time),
                  let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespaces), !title.isEmpty else { return nil }
            return Chapter(time: time, title: String(title.prefix(60)))
        }
        guard !chapters.isEmpty else { throw LLMError.claudeFailed("Keine gültigen Kapitel erkannt") }
        RecordingLibrary.writeJSON(chapters, to: RecordingLibrary.url(base, "chapters.json"))
        return chapters
    }

    // MARK: Ask

    static func ask(_ base: String, question: String, client: LLMClient, memoryContext: String) async throws -> String {
        let transcript = RecordingLibrary.transcript(base).trimmingCharacters(in: .whitespacesAndNewlines)
        let system = "Du beantwortest Fragen zu einer Audio-Transkription oder erledigst Auftraege dazu (z. B. eine E-Mail entwerfen, eine Liste erstellen), praezise und NUR anhand des gegebenen Texts. Erfinde nichts dazu; steht etwas nicht im Text, sage das ehrlich. Antworte in der Sprache der Frage, kompakt und konkret. Nenne, wo passend, die [mm:ss]-Zeitmarke(n) aus dem Transkript, an denen die Stelle vorkommt."
            + Transcript.speakerHint(transcript) + memoryContext
        let blocks = Transcript.splitWords(transcript)
        if blocks.count == 1 {
            return try await client.chat([.system(system), .user("Transkript:\n\(transcript)\n\nFrage: \(question)")], temperature: 0.3, timeout: 300)
        }
        let mapSystem = "Du extrahierst aus einem Transkript-Abschnitt alles, was zur Beantwortung einer Frage beitraegt. Gib nur Relevantes wieder; enthaelt der Abschnitt nichts Relevantes, antworte exakt: NICHTS."
        var relevant: [String] = []
        for (i, block) in blocks.enumerated() {
            let a = try await client.chat([.system(mapSystem), .user("Frage: \(question)\n\nAbschnitt \(i + 1)/\(blocks.count):\n\(block)")], temperature: 0.3, timeout: 300)
            if a.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() != "NICHTS" { relevant.append(a) }
        }
        guard !relevant.isEmpty else { return "Dazu findet sich nichts im Transkript." }
        return try await client.chat([.system(system), .user("Relevante Auszuege aus dem Transkript:\n\n" + relevant.joined(separator: "\n\n") + "\n\nFrage: \(question)")],
                                     temperature: 0.3, timeout: 420)
    }
}
