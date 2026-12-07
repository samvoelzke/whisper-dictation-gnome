import Foundation

// MCP server (stdio, JSON-RPC 2.0) over the app's own data, started by the Claude CLI as
// `WhisperDictation --mcp`. Gives the assistant tools for tasks, recordings, notes, folders and
// memory. No shell, no free file access. Every change is logged and backed up in the undo folder
// passed via WD_UNDO_DIR, so the app can show it and undo it.

enum AppMCPServer {
    nonisolated static let undoDir: URL? = ProcessInfo.processInfo.environment["WD_UNDO_DIR"].map { URL(filePath: $0) }

    // MARK: Undo log

    /// Copy a file into the undo folder once, before its first change in this run.
    nonisolated static func backup(_ url: URL) {
        guard let undoDir else { return }
        let rel = url.path.replacingOccurrences(of: AppPaths.support.path + "/", with: "")
        let target = undoDir.appending(path: "files").appending(path: rel)
        let marker = undoDir.appending(path: "files").appending(path: rel + ".absent")
        guard !FileManager.default.fileExists(atPath: target.path), !FileManager.default.fileExists(atPath: marker.path) else { return }
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.copyItem(at: url, to: target) }
        else { FileManager.default.createFile(atPath: marker.path, contents: nil) }
    }

    nonisolated static func log(_ line: String) {
        guard let undoDir else { return }
        try? FileManager.default.createDirectory(at: undoDir, withIntermediateDirectories: true)
        RecordingLibrary.appendText(line + "\n", to: undoDir.appending(path: "changes.log"))
    }

    // MARK: Tools

    static func obj(_ props: [String: [String: Any]], required: [String] = []) -> [String: Any] {
        ["type": "object", "properties": props, "required": required]
    }
    static let str: [String: Any] = ["type": "string"]
    static func str(_ d: String) -> [String: Any] { ["type": "string", "description": d] }

    static let tools: [(String, String, [String: Any])] = [
        ("tasks_list", "Listet Aufgaben aus allen Quellen (Aufnahmen, eingefügte Nachrichten, eigene). status: open|done|all (Standard open), mine_only (Standard true).",
         obj(["status": str("open|done|all"), "mine_only": ["type": "boolean"]])),
        ("task_create", "Legt eine eigene Aufgabe an. priority: hoch|mittel|niedrig. due: Frist als Text, z. B. 05.12.2026 oder 'bis Freitag'.",
         obj(["task": str, "priority": str("hoch|mittel|niedrig"), "due": str, "note": str], required: ["task"])),
        ("task_update", "Ändert eine Aufgabe über ihre id (aus tasks_list): Text, Wichtigkeit, Frist, Notiz, erledigt.",
         obj(["id": str, "task": str, "priority": str, "due": str, "note": str, "done": ["type": "boolean"]], required: ["id"])),
        ("task_delete", "Löscht eine Aufgabe über ihre id.", obj(["id": str], required: ["id"])),
        ("recordings_list", "Listet Aufnahmen (neueste zuerst) mit Titel, Datum, Art, Ordner, Dauer und Kurzfassung. Optional query (Titel/Inhalt), folder, kind (meeting|vorlesung|memo), limit.",
         obj(["query": str, "folder": str, "kind": str, "limit": ["type": "integer"]])),
        ("recording_get", "Details einer Aufnahme: Metadaten, Notizen/Zusammenfassung, Kapitel, Aufgaben.", obj(["base": str], required: ["base"])),
        ("transcript_get", "Transkript einer Aufnahme, optional ab/bis Sekunde, max_chars (Standard 20000).",
         obj(["base": str, "start_seconds": ["type": "number"], "end_seconds": ["type": "number"], "max_chars": ["type": "integer"]], required: ["base"])),
        ("recording_update", "Ändert Titel, Ordner (mit / verschachtelt, leer = kein Ordner) oder Art (meeting|vorlesung|memo) einer Aufnahme.",
         obj(["base": str, "title": str, "folder": str, "kind": str], required: ["base"])),
        ("note_add", "Speichert ein Dokument (Markdown) zu einer Aufnahme, z. B. ein Protokoll oder eine E-Mail-Vorlage.",
         obj(["base": str, "label": str, "text": str], required: ["base", "label", "text"])),
        ("recording_delete", "Löscht eine Aufnahme (wandert in den Papierkorb der App, rückgängig machbar).", obj(["base": str], required: ["base"])),
        ("folders_list", "Listet alle Ordner der Aufnahmen.", obj([:])),
        ("inbox_list", "Listet eingefügte Nachrichten (Mails, To-do-Listen).", obj([:])),
        ("inbox_get", "Eine eingefügte Nachricht mit Text, Zusammenfassung und Aufgaben.", obj(["id": str], required: ["id"])),
        ("memory_search", "Durchsucht das Gedächtnis (alle Aufnahmen, Nachrichten, Aufgaben, frühere Gespräche).",
         obj(["query": str, "k": ["type": "integer"]], required: ["query"])),
        ("facts_list", "Listet alle gemerkten Fakten.", obj([:])),
        ("fact_add", "Merkt sich einen dauerhaften Fakt.", obj(["subject": str, "text": str], required: ["subject", "text"])),
        ("fact_delete", "Vergisst einen Fakt über seine id.", obj(["id": str], required: ["id"])),
    ]

    // MARK: Loop

    static func run() async {
        let out = FileHandle.standardOutput
        func send(_ object: [String: Any]) {
            guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
            data.append(0x0A)
            out.write(data)
        }
        do {
            for try await line in FileHandle.standardInput.bytes.lines {
                guard let msg = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let method = msg["method"] as? String else { continue }
                let id = msg["id"]
                let params = msg["params"] as? [String: Any] ?? [:]
                switch method {
                case "initialize":
                    send(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": [
                        "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                        "capabilities": ["tools": [:]],
                        "serverInfo": ["name": "whisper-dictation", "version": "1.0"],
                    ]])
                case "tools/list":
                    send(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": [
                        "tools": tools.map { ["name": $0.0, "description": $0.1, "inputSchema": $0.2] },
                    ]])
                case "tools/call":
                    let name = params["name"] as? String ?? ""
                    let args = params["arguments"] as? [String: Any] ?? [:]
                    let text: String
                    var isError = false
                    do { text = try await call(name, args) } catch {
                        text = "Fehler: \(error.localizedDescription)"; isError = true
                    }
                    send(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": [
                        "content": [["type": "text", "text": text]], "isError": isError,
                    ]])
                case "ping":
                    send(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": [:]])
                default:
                    if id != nil { send(["jsonrpc": "2.0", "id": id!, "error": ["code": -32601, "message": "unknown method"]]) }
                }
            }
        } catch {}
    }

    // MARK: Implementations

    struct ToolError: LocalizedError { let errorDescription: String? }

    static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    static func s(_ args: [String: Any], _ key: String) -> String? {
        (args[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func taskDict(_ r: TaskRef) -> [String: Any] {
        ["id": r.id, "task": r.task.task, "priority": r.task.prio, "done": r.task.isDone, "mine": r.task.isMine,
         "due": r.task.due ?? "", "due_date": r.task.dueDate ?? "", "from": r.task.from ?? "", "owner": r.task.owner ?? "",
         "note": r.task.note ?? "", "source": r.sourceLabel]
    }

    /// Write a changed task back to its file (with backup).
    static func store(_ ref: TaskRef, delete: Bool = false) throws {
        backup(ref.fileURL)
        switch ref.source {
        case .inbox:
            guard var item = TaskStore.readInbox(ref.ref), item.tasks.indices.contains(ref.index) else { throw ToolError(errorDescription: "Aufgabe nicht gefunden") }
            if delete { item.tasks.remove(at: ref.index) } else { item.tasks[ref.index] = ref.task }
            RecordingLibrary.writeJSON(item, to: ref.fileURL)
        default:
            guard var f = TaskStore.readTaskFile(ref.fileURL), f.tasks.indices.contains(ref.index) else { throw ToolError(errorDescription: "Aufgabe nicht gefunden") }
            if delete { f.tasks.remove(at: ref.index) } else { f.tasks[ref.index] = ref.task }
            TaskStore.writeTaskFile(f, to: ref.fileURL)
        }
    }

    static func findTask(_ id: String) throws -> TaskRef {
        guard let r = TaskStore.collect().first(where: { $0.id == id }) else {
            throw ToolError(errorDescription: "Keine Aufgabe mit id \(id) – erst tasks_list aufrufen.")
        }
        return r
    }

    static func requireRecording(_ base: String?) throws -> (String, RecordingMeta) {
        guard let base, !base.isEmpty, !base.contains("/"), let meta = RecordingLibrary.readMeta(base) else {
            throw ToolError(errorDescription: "Aufnahme nicht gefunden – erst recordings_list aufrufen.")
        }
        return (base, meta)
    }

    static func call(_ name: String, _ args: [String: Any]) async throws -> String {
        switch name {
        case "tasks_list":
            let status = s(args, "status") ?? "open"
            let mineOnly = args["mine_only"] as? Bool ?? true
            let list = TaskStore.collect().filter { r in
                (!mineOnly || r.task.isMine) && (status == "all" || (status == "done") == r.task.isDone)
            }
            return json(list.map(taskDict))

        case "task_create":
            guard let text = s(args, "task"), !text.isEmpty else { throw ToolError(errorDescription: "task fehlt") }
            backup(AppPaths.tasksFile)
            var f = TaskStore.readTaskFile(AppPaths.tasksFile) ?? TaskFile()
            var t = TaskItem(task: text)
            let p = s(args, "priority") ?? "mittel"
            t.priority = ["hoch", "mittel", "niedrig"].contains(p) ? p : "mittel"
            t.mine = true; t.owner = "Ich"; t.from = ""; t.time = ""; t.done = false
            t.due = s(args, "due") ?? ""
            t.dueDate = TaskStore.parseDue(t.due ?? "")
            if let n = s(args, "note"), !n.isEmpty { t.note = n }
            t.created = RecordingLibrary.nowISO()
            f.tasks.append(t)
            TaskStore.writeTaskFile(f, to: AppPaths.tasksFile)
            log("Aufgabe angelegt: \(text)")
            return "Angelegt: manual#\(f.tasks.count - 1)"

        case "task_update":
            var r = try findTask(s(args, "id") ?? "")
            var changes: [String] = []
            if let v = s(args, "task"), !v.isEmpty { r.task.task = v; changes.append("Text") }
            if let v = s(args, "priority"), ["hoch", "mittel", "niedrig"].contains(v) { r.task.priority = v; r.task.edited = true; changes.append("Wichtigkeit \(v)") }
            if let v = s(args, "due") { r.task.due = v; r.task.dueDate = TaskStore.parseDue(v); r.task.edited = true; changes.append("Frist \(v.isEmpty ? "entfernt" : v)") }
            if let v = s(args, "note") { r.task.note = v; changes.append("Notiz") }
            if let v = args["done"] as? Bool { r.task.done = v; changes.append(v ? "erledigt" : "wieder offen") }
            guard !changes.isEmpty else { return "Nichts zu ändern." }
            try store(r)
            log("Aufgabe „\(r.task.task)“: \(changes.joined(separator: ", "))")
            return "Geändert: \(changes.joined(separator: ", "))"

        case "task_delete":
            let r = try findTask(s(args, "id") ?? "")
            try store(r, delete: true)
            log("Aufgabe gelöscht: \(r.task.task)")
            return "Gelöscht. Achtung: die ids der folgenden Aufgaben derselben Quelle verschieben sich – vor weiteren Änderungen tasks_list neu aufrufen."

        case "recordings_list":
            let q = (s(args, "query") ?? "").lowercased()
            let folder = s(args, "folder")
            let kind = s(args, "kind")
            let limit = min(100, max(1, args["limit"] as? Int ?? 30))
            var out: [[String: Any]] = []
            for rec in RecordingLibrary.shared_recordingsSnapshot().reversed() {
                guard let meta = RecordingLibrary.readMeta(rec.base) else { continue }
                if let folder, !folder.isEmpty, !(meta.folder == folder || (meta.folder ?? "").hasPrefix(folder + "/")) { continue }
                if let kind, !kind.isEmpty, meta.kind?.rawValue != kind { continue }
                let notes = RecordingLibrary.readNotes(rec.base)
                let summary = notes.last { NotePresetDef.displayLabel($0) == "Zusammenfassung" }?.text ?? notes.first?.text ?? ""
                if !q.isEmpty, !meta.title.lowercased().contains(q), !summary.lowercased().contains(q),
                   !RecordingLibrary.transcript(rec.base).lowercased().contains(q) { continue }
                out.append(["base": rec.base, "title": meta.title, "created": meta.created, "kind": meta.kind?.rawValue ?? "",
                            "folder": meta.folder ?? "", "duration_min": Int(meta.durationSeconds / 60),
                            "summary": String(Transcript.plainLines(summary).joined(separator: " ").prefix(300))])
                if out.count >= limit { break }
            }
            return json(out)

        case "recording_get":
            let (base, meta) = try requireRecording(s(args, "base"))
            let notes = RecordingLibrary.readNotes(base).map { ["label": NotePresetDef.displayLabel($0), "text": String($0.text.prefix(3000))] }
            let tasks = TaskStore.collect().filter { $0.source == .recording && $0.ref == base }.map(taskDict)
            return json(["base": base, "title": meta.title, "created": meta.created, "kind": meta.kind?.rawValue ?? "",
                         "folder": meta.folder ?? "", "duration_min": Int(meta.durationSeconds / 60),
                         "speakers": Transcript.speakers(RecordingLibrary.transcript(base)),
                         "notes": notes, "chapters": RecordingLibrary.readChapters(base).map { ["time": $0.time, "title": $0.title] },
                         "tasks": tasks])

        case "transcript_get":
            let (base, _) = try requireRecording(s(args, "base"))
            let from = args["start_seconds"] as? Double ?? 0
            let to = args["end_seconds"] as? Double ?? .infinity
            let maxChars = args["max_chars"] as? Int ?? 20_000
            let paras = Transcript.parse(RecordingLibrary.transcript(base)).filter { p in
                guard let t = p.seconds else { return true }
                return t >= from && t <= to
            }
            let text = paras.map { "[\($0.stamp ?? "")] " + ($0.speaker.map { "\($0): " } ?? "") + $0.body }.joined(separator: "\n\n")
            return text.isEmpty ? "(kein Transkript)" : String(text.prefix(maxChars))

        case "recording_update":
            let (base, original) = try requireRecording(s(args, "base"))
            var meta = original
            backup(RecordingLibrary.url(base, "meta.json"))
            var changes: [String] = []
            if let t = s(args, "title"), !t.isEmpty { meta.title = String(t.prefix(120)); meta.titleSource = "user"; changes.append("Titel „\(t)“") }
            if let f = args["folder"] as? String {
                let n = RecordingLibrary.normalizeFolder(f)
                meta.folder = n.isEmpty ? nil : n; meta.folderSource = "user"
                changes.append(n.isEmpty ? "aus dem Ordner genommen" : "Ordner „\(n.replacingOccurrences(of: "/", with: " › "))“")
            }
            if let k = s(args, "kind"), let kind = RecordingKind(rawValue: k) { meta.kind = kind; changes.append("Art \(kind.title)") }
            guard !changes.isEmpty else { return "Nichts zu ändern." }
            RecordingLibrary.writeMeta(base, meta)
            log("Aufnahme „\(meta.title)“: \(changes.joined(separator: ", "))")
            return "Geändert: \(changes.joined(separator: ", "))"

        case "note_add":
            let (base, meta) = try requireRecording(s(args, "base"))
            guard let text = s(args, "text"), !text.isEmpty else { throw ToolError(errorDescription: "text fehlt") }
            backup(RecordingLibrary.url(base, "notes.json"))
            let label = String((s(args, "label") ?? "Notiz").prefix(30))
            RecordingLibrary.appendNote(base, RecordingNote(label: label, focus: "Vom Assistenten", created: RecordingLibrary.nowISO(), text: text))
            log("Dokument „\(label)“ zu „\(meta.title)“ gespeichert")
            return "Gespeichert."

        case "recording_delete":
            let (base, meta) = try requireRecording(s(args, "base"))
            guard let undoDir else { throw ToolError(errorDescription: "Löschen ist hier nicht möglich") }
            let trash = undoDir.appending(path: "trash")
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: RecordingLibrary.dir.path)) ?? []).filter { $0.hasPrefix(base + ".") }
            for f in files {
                try? FileManager.default.moveItem(at: RecordingLibrary.dir.appending(path: f), to: trash.appending(path: f))
            }
            log("Aufnahme gelöscht: \(meta.title)")
            return "Gelöscht (\(files.count) Dateien im Papierkorb)."

        case "folders_list":
            var set = Set<String>()
            for rec in RecordingLibrary.shared_recordingsSnapshot() {
                if let f = RecordingLibrary.readMeta(rec.base)?.folder, !f.isEmpty { set.insert(f) }
            }
            return json(set.sorted())

        case "inbox_list":
            return json(TaskStore.inboxIDs().compactMap { id in
                TaskStore.readInbox(id).map { ["id": id, "title": $0.title, "created": $0.created, "summary": $0.summary] }
            })

        case "inbox_get":
            guard let id = s(args, "id"), let item = TaskStore.readInbox(id) else { throw ToolError(errorDescription: "Nachricht nicht gefunden") }
            return json(["id": id, "title": item.title, "created": item.created, "text": item.text, "image_text": item.imageText,
                         "summary": item.summary, "tasks": item.tasks.map { $0.task }])

        case "memory_search":
            let hits = await Memory.shared.search(s(args, "query") ?? "", k: min(20, args["k"] as? Int ?? 8))
            return hits.enumerated().map { Memory.formatPassage($0.offset + 1, $0.element) }.joined(separator: "\n\n")

        case "facts_list":
            return json(await Memory.shared.allFacts().map { ["id": String($0.id), "subject": $0.subject, "text": $0.text] })

        case "fact_add":
            guard let subject = s(args, "subject"), let text = s(args, "text"), !text.isEmpty else { throw ToolError(errorDescription: "subject/text fehlt") }
            let id = await Memory.shared.addFact(subject: subject, text: text)
            log("Gemerkt: \(subject): \(text)")
            return "Gemerkt (id \(id))."

        case "fact_delete":
            guard let id = Int64(s(args, "id") ?? "") else { throw ToolError(errorDescription: "id fehlt") }
            let fact = await Memory.shared.allFacts().first { $0.id == id }
            await Memory.shared.deleteFact(id)
            log("Vergessen: \(fact?.text ?? "Fakt \(id)")")
            return "Vergessen."

        default:
            throw ToolError(errorDescription: "Unbekanntes Werkzeug \(name)")
        }
    }
}
