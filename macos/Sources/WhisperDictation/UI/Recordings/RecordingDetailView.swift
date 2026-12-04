import SwiftUI
import UniformTypeIdentifiers

/// Everything loaded from disk for one recording; reloaded when the library changes.
struct RecordingContent: Equatable {
    var meta: RecordingMeta?
    var transcript = ""
    var notes: [RecordingNote] = []
    var chapters: [Chapter] = []
    var chat: [ChatEntry] = []

    static func load(_ base: String) -> RecordingContent {
        RecordingContent(meta: RecordingLibrary.readMeta(base), transcript: RecordingLibrary.transcript(base),
                         notes: RecordingLibrary.readNotes(base), chapters: RecordingLibrary.readChapters(base),
                         chat: RecordingLibrary.readChat(base))
    }

    var summaryIndex: Int? { notes.lastIndex { NotePresetDef.displayLabel($0) == "Zusammenfassung" } }
}

enum SpeakerPalette {
    static let colors: [Color] = [Color(nsColor: .systemGreen), Color(nsColor: .systemOrange), Color(nsColor: .systemPurple),
                                  Color(nsColor: .systemTeal), Color(nsColor: .systemPink)]

    static func colors(for names: [String]) -> [String: Color] {
        var map: [String: Color] = [:]
        var i = 0
        for name in names {
            if name == "Ich" { map[name] = Theme.accent; continue }
            map[name] = colors[i % colors.count]; i += 1
        }
        return map
    }

    static func initials(_ name: String) -> String {
        if name == "Ich" { return "Ich" }
        if name.hasPrefix("Sprecher "), let n = name.split(separator: " ").last { return String(n) }
        let words = name.split(separator: " ")
        if words.count == 1 { return String(words[0].prefix(1)).uppercased() }
        return (String(words.first!.prefix(1)) + String(words.last!.prefix(1))).uppercased()
    }
}

struct RecordingDetailView: View {
    let base: String
    @Environment(AppState.self) private var appState
    @Environment(RecorderController.self) private var recorder
    @State private var content = RecordingContent()
    @State private var page: Page = .overview
    @State private var openNote: Int?
    @State private var showTools = false
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var confirm: Confirm?
    @State private var aiFocus = 0
    @State private var askSpeakers = false
    @State private var speakerCount = 0
    private let player = AudioPlayer.shared

    enum Page: Hashable { case overview, transcript }
    enum Confirm: Identifiable { case retranscribe, removeAudio, delete; var id: Self { self } }

    private var recording: Recording? { recorder.library.recording(base) }
    private var job: RecordingJob? { recorder.jobs[base] }
    private var transcribed: Bool { recording?.transcribed ?? false }
    private var speakers: [String] { Transcript.speakers(content.transcript) }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    if recording?.hasAudio == true { playerBar }
                    if let job { progressBox(job) }
                    tabBar
                    switch page {
                    case .overview: overview
                    case .transcript:
                        TranscriptPane(base: base, text: content.transcript, transcribed: transcribed,
                                       colors: SpeakerPalette.colors(for: speakers), onSaved: reload)
                    }
                }
                .padding(.horizontal, 40).padding(.top, 24).padding(.bottom, 30)
                .frame(maxWidth: 1180)
                .frame(maxWidth: .infinity)
            }
            .scrollContentBackground(.hidden)
            RecordingAIBar(base: base, chat: $content.chat, transcribed: !content.transcript.isEmpty,
                           focusRequest: aiFocus, openTools: { showTools = true })
        }
        .background(Theme.canvas)
        .navigationTitle(recording?.displayTitle ?? "Aufnahme")
        .onAppear {
            reload()
            if recording?.hasAudio == true { player.prepare(base) }
            consumeSeek()
        }
        .onChange(of: recorder.library.revision) { reload() }
        .onChange(of: appState.pendingSeek) { consumeSeek() }
        .onKeyPress(.space) { guard canUseKeys else { return .ignored }; player.toggle(base); return .handled }
        .onKeyPress(.leftArrow) { guard canUseKeys, player.position > 0 else { return .ignored }; player.skip(-10); return .handled }
        .onKeyPress(.rightArrow) { guard canUseKeys, player.position > 0 else { return .ignored }; player.skip(10); return .handled }
        .sheet(item: Binding(get: { openNote.map { NoteRef(index: $0) } }, set: { openNote = $0?.index })) { ref in
            NoteSheet(base: base, index: ref.index, onChange: reload)
        }
        .sheet(isPresented: $showTools) {
            AIToolsSheet(base: base, askFocus: { aiFocus += 1 })
        }
        .sheet(isPresented: $askSpeakers) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Sprecher neu erkennen").font(.system(size: 18, weight: .bold))
                Text("Wie viele Personen sprechen in der Aufnahme? Bei 0 wird die Anzahl automatisch bestimmt.").foregroundStyle(.secondary)
                Stepper(value: $speakerCount, in: 0...12) { Text(speakerCount == 0 ? "Automatisch" : "\(speakerCount) Personen") }
                HStack {
                    Spacer()
                    Button("Abbrechen") { askSpeakers = false }.buttonStyle(.soft).keyboardShortcut(.cancelAction)
                    Button("Erkennen") { askSpeakers = false; recorder.rediarize(base, speakers: speakerCount) }.buttonStyle(.pill).keyboardShortcut(.defaultAction)
                }
            }
            .padding(22).frame(width: 400)
        }
        .alert("Umbenennen", isPresented: $renaming) {
            TextField("Titel", text: $newTitle)
            Button("Abbrechen", role: .cancel) {}
            Button("Speichern") {
                recorder.library.rename(base, title: newTitle)
                recorder.say("Umbenannt ✓")
            }
        } message: { Text("Neuer Titel der Aufnahme:") }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { c in
            switch c {
            case .retranscribe: Button("Neu transkribieren", role: .destructive) { recorder.transcribe(base, restart: true) }
            case .removeAudio:
                Button("Audio entfernen", role: .destructive) {
                    player.stop()
                    recorder.library.removeAudio(base)
                    recorder.say("Audio entfernt — Transkript bleibt")
                }
            case .delete:
                Button("Löschen", role: .destructive) {
                    player.stop()
                    recorder.library.delete(base)
                    appState.recordingPath = []
                    recorder.say("Gelöscht")
                }
            }
        } message: { c in
            switch c {
            case .retranscribe: Text("Das aktuelle Transkript wird verworfen und neu erstellt.")
            case .removeAudio: Text("Die Audiodatei wird gelöscht, Transkript und Notizen bleiben erhalten. Spart Speicherplatz — Anhören ist danach nicht mehr möglich.")
            case .delete: Text("Audio, Transkript und Notizen werden entfernt.")
            }
        }
    }

    private struct NoteRef: Identifiable { let index: Int; var id: Int { index } }

    private var confirmTitle: String {
        switch confirm {
        case .retranscribe: "Erneut transkribieren?"
        case .removeAudio: "Audio entfernen?"
        case .delete: "Aufnahme löschen?"
        case nil: ""
        }
    }

    private var canUseKeys: Bool {
        recording?.hasAudio == true && !(NSApp.keyWindow?.firstResponder is NSText)
    }

    private func reload() {
        content = RecordingContent.load(base)
    }

    private func consumeSeek() {
        guard let seconds = appState.pendingSeek else { return }
        appState.pendingSeek = nil
        page = .transcript
        player.play(base, from: seconds)
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            if let recording {
                let (symbol, color) = RecordingRow.style(recording, live: false)
                IconTile(symbol: symbol, tint: color, size: 46)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(recording?.displayTitle ?? "Aufnahme").font(.system(size: 26, weight: .bold)).tracking(-0.5).lineLimit(2)
                Text(metaLine).font(.system(size: 13)).foregroundStyle(.secondary)
                if !speakers.isEmpty { SpeakerButton(base: base, transcript: content.transcript, onChange: reload).padding(.top, 2) }
            }
            Spacer(minLength: 12)
            actionsMenu
        }
    }

    private var metaLine: String {
        var parts: [String] = []
        if let kind = content.meta?.kind { parts.append(kind.title) }
        parts.append(DateBuckets.long(recording?.createdDate))
        if let d = content.meta?.durationSeconds, d > 0 { parts.append(formatDuration(d)) }
        if let f = content.meta?.folder { parts.append(f.replacingOccurrences(of: "/", with: " › ")) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Player bar: play, ±10 s, scrubber with chapter ticks, time.
    private var playerBar: some View {
        let current = player.isCurrent(base)
        let duration = current && player.duration > 0 ? player.duration : (content.meta?.durationSeconds ?? 0)
        let position = current ? player.position : 0
        return HStack(spacing: 14) {
            Button { player.toggle(base) } label: {
                Image(systemName: current && player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Theme.accent, in: .circle)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .help(current && player.isPlaying ? "Pause (Leertaste)" : "Abspielen (Leertaste)")
            IconButton(symbol: "gobackward.10", help: "10 Sekunden zurück (←)") { if !current { player.prepare(base) }; player.skip(-10) }
                .disabled(!current)
            IconButton(symbol: "goforward.10", help: "10 Sekunden vor (→)") { if !current { player.prepare(base) }; player.skip(10) }
                .disabled(!current)
            Text(formatClock(position)).font(.system(size: 12, weight: .medium).monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)
            ZStack(alignment: .leading) {
                GeometryReader { geo in
                    ForEach(content.chapters, id: \.self) { ch in
                        if let s = Transcript.seconds(ch.time), duration > 0 {
                            Capsule().fill(Color.primary.opacity(0.25)).frame(width: 2, height: 10)
                                .position(x: geo.size.width * s / duration, y: geo.size.height / 2)
                                .help(ch.title)
                        }
                    }
                }
                Slider(value: Binding(get: { position }, set: { v in
                    if !current { player.prepare(base) }
                    player.seek(v)
                }), in: 0...max(1, duration))
                .controlSize(.small)
            }
            .frame(height: 20)
            Text(formatClock(duration)).font(.system(size: 12, weight: .medium).monospacedDigit()).foregroundStyle(.tertiary)
        }
        .padding(.leading, 10).padding(.trailing, 18).padding(.vertical, 9)
        .cardStyle(cornerRadius: 30)
    }

    private var tabBar: some View {
        HStack(spacing: 22) {
            ForEach([(Page.overview, "Überblick"), (Page.transcript, "Transkript")], id: \.1) { tab, title in
                Button { withAnimation(.snappy) { page = tab } } label: {
                    VStack(spacing: 7) {
                        Text(title).font(.system(size: 14, weight: page == tab ? .semibold : .medium))
                            .foregroundStyle(page == tab ? .primary : .secondary)
                        Capsule().fill(page == tab ? Theme.accent : .clear).frame(height: 2.5)
                    }
                    .fixedSize()
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 0.5).offset(y: 0.5) }
    }

    private var actionsMenu: some View {
        Menu {
            Button("Titel ändern …") { newTitle = recording?.displayTitle ?? ""; renaming = true }
            Section("Neu analysieren") {
                Button("Kapitel neu erkennen") { recorder.detectChapters(base) }
                Button("Sprecher neu erkennen …") { speakerCount = 0; askSpeakers = true }
                    .disabled(!recorder.config.speakerEnabled || recording?.hasAudio != true)
                Button("Einordnen (Art, Titel, Ordner)") {
                    Task {
                        let r = try? await RecorderAI.organize(base, client: LLMClient.current, folders: recorder.library.folders,
                                                               autoFolder: recorder.config.recorderAutoFolder, force: true)
                        recorder.library.reload()
                        recorder.say(r?.changes.isEmpty == false ? "Eingeordnet ✓" : "Nichts geändert")
                    }
                }
                Button("Aufgaben neu erkennen") { recorder.findTasks(base) }
            }
            Section("Export") {
                Button("Nach Obsidian exportieren") {
                    do { let url = try Exporter.obsidian(base); recorder.say("Exportiert: \(url.lastPathComponent)") }
                    catch { if (error as? CocoaError)?.code != .userCancelled { recorder.say("Export fehlgeschlagen: \(error.localizedDescription)") } }
                }
                Button("Untertitel (.srt)") { exportSubtitles(vtt: false) }
                Button("Untertitel (.vtt)") { exportSubtitles(vtt: true) }
                Button("Transkript als Text …") {
                    _ = Exporter.save(content.transcript, suggestedName: "\(base).txt", type: .plainText)
                }
            }
            Divider()
            Button("Erneut transkribieren …") { confirm = .retranscribe }.disabled(recording?.hasAudio != true)
            Button("Im Finder zeigen") {
                let target = RecordingLibrary.audioURL(base) ?? RecordingLibrary.url(base, "meta.json")
                NSWorkspace.shared.activateFileViewerSelecting([target])
            }
            Divider()
            Button("Audio entfernen (Transkript bleibt) …") { confirm = .removeAudio }.disabled(recording?.hasAudio != true)
            Button("Aufnahme löschen …", role: .destructive) { confirm = .delete }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 14, weight: .semibold))
                .frame(width: 34, height: 34)
                .background(Theme.surface, in: .circle)
                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.5))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("Aktionen")
    }

    private func exportSubtitles(vtt: Bool) {
        guard let text = Transcript.subtitles(content.transcript, duration: content.meta?.durationSeconds, vtt: vtt) else {
            recorder.say("Keine Zeitmarken im Transkript — bitte neu transkribieren.")
            return
        }
        if let url = Exporter.save(text, suggestedName: "\(base).\(vtt ? "vtt" : "srt")", type: UTType(filenameExtension: vtt ? "vtt" : "srt") ?? .plainText) {
            recorder.say("Gespeichert: \(url.lastPathComponent)")
        }
    }

    private func progressBox(_ job: RecordingJob) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            HStack(spacing: 14) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 7) {
                    Text(job.label).font(.system(size: 13, weight: .medium))
                    if job.kind == .transcribe && job.phase == "running", let pct = job.percent() {
                        ProgressView(value: Double(pct), total: 100).tint(Theme.accent)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardStyle()
        }
    }

    // MARK: Overview

    private var overview: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 20) {
                VStack(spacing: 20) { summaryCard; RecordingTasksCard(base: base) }.frame(minWidth: 520)
                VStack(spacing: 20) { documentsCard; chaptersCard }.frame(width: 360)
            }
            VStack(spacing: 20) { summaryCard; RecordingTasksCard(base: base); documentsCard; chaptersCard }
        }
    }

    private var summaryCard: some View {
        Card(padding: 22) {
            Eyebrow(text: "Kurz gesagt", ai: true)
            if content.transcript.isEmpty {
                if job?.kind == .transcribe {
                    Text("Wird gerade transkribiert – danach fasst die KI hier das Wichtigste zusammen.").foregroundStyle(.secondary)
                } else {
                    Text("Noch nicht transkribiert.").font(.system(size: 15)).foregroundStyle(.secondary)
                    if recording?.hasAudio == true {
                        Button { recorder.transcribe(base) } label: { Label("Jetzt transkribieren", systemImage: "waveform") }.buttonStyle(.pill)
                    }
                }
            } else if job?.kind == .summarize || job?.phase == "note" {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Die KI liest das Transkript …").foregroundStyle(.secondary) }
            } else if let index = content.summaryIndex {
                let lines = Transcript.plainLines(content.notes[index].text)
                let (shown, truncated) = Self.accumulate(lines, limit: 420)
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            if shown.count > 1 { Circle().fill(Theme.accent.opacity(0.6)).frame(width: 5, height: 5).offset(y: -2) }
                            Text(line).font(.system(size: 15)).lineSpacing(3).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if truncated {
                    Button { openNote = index } label: { Label("Ganze Zusammenfassung", systemImage: "arrow.up.right") }
                        .buttonStyle(PillButtonStyle(kind: .soft, size: .small))
                }
            } else {
                Text("Lass dir in wenigen Sätzen sagen, worum es ging und was dabei herauskam.").foregroundStyle(.secondary)
                Button {
                    let p = NotePresetDef.named("Zusammenfassung")!
                    recorder.summarize(base, focus: p.focus, label: p.label)
                } label: { Label("Zusammenfassen", systemImage: "sparkles") }
                .buttonStyle(.pill)
            }
        }
    }

    static func accumulate(_ lines: [String], limit: Int) -> ([String], Bool) {
        var out: [String] = []
        var total = 0
        for line in lines {
            if total > limit { return (out, true) }
            out.append(line); total += line.count
        }
        return (out, false)
    }

    private var documentsCard: some View {
        Card(padding: 18) {
            HStack {
                SectionLabel(text: "Dokumente")
                Spacer()
                IconButton(symbol: "plus", help: "Neues Dokument") { showTools = true }
                    .disabled(content.transcript.isEmpty)
            }
            let docs = content.notes.enumerated().filter { $0.offset != content.summaryIndex }
            if docs.isEmpty {
                Text("Lass dir ein Protokoll oder Lernnotizen schreiben – oder speichere eine Antwort der KI als Dokument.")
                    .font(.system(size: 12.5)).foregroundStyle(.secondary)
            }
            VStack(spacing: 2) {
                ForEach(docs, id: \.offset) { index, note in
                    let label = NotePresetDef.displayLabel(note)
                    Button { openNote = index } label: {
                        HStack(spacing: 11) {
                            IconTile(symbol: NotePresetDef.symbol(for: label), size: 30)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(label).font(.system(size: 13, weight: .semibold))
                                Text(String((Transcript.plainLines(note.text).first ?? "").prefix(140)))
                                    .font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 6).padding(.horizontal, 6)
                        .contentShape(.rect)
                        .rowHover()
                        .clipShape(.rect(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, -6)
        }
    }

    @ViewBuilder private var chaptersCard: some View {
        if !content.chapters.isEmpty {
            Card(padding: 18) {
                SectionLabel(text: "Kapitel", count: content.chapters.count)
                VStack(spacing: 2) {
                    ForEach(content.chapters, id: \.self) { chapter in
                        Button {
                            if let s = Transcript.seconds(chapter.time) { player.play(base, from: s) }
                        } label: {
                            HStack(spacing: 10) {
                                Text(chapter.time).font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(Theme.accent)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Theme.accent.opacity(0.1), in: .capsule)
                                Text(chapter.title).font(.system(size: 13)).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 5).padding(.horizontal, 6)
                            .contentShape(.rect)
                            .rowHover()
                            .clipShape(.rect(cornerRadius: 9))
                        }
                        .buttonStyle(.plain)
                        .help("Ab hier abspielen")
                        .disabled(recording?.hasAudio != true)
                    }
                }
                .padding(.horizontal, -6)
            }
        }
    }
}

// MARK: - Note sheet

struct NoteSheet: View {
    let base: String
    let index: Int
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var note: RecordingNote?
    @State private var text = ""
    @State private var confirmDelete = false
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let note {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(NotePresetDef.displayLabel(note)).font(.system(size: 24, weight: .bold)).tracking(-0.4)
                        Text([note.focus, String(note.created.prefix(16)).replacingOccurrences(of: "T", with: " ")]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    IconButton(symbol: editing ? "eye" : "pencil", help: editing ? "Vorschau" : "Bearbeiten") { editing.toggle() }
                    IconButton(symbol: "doc.on.doc", help: "Diese Notiz kopieren (Markdown)") {
                        Exporter.copy(text); RecorderController.shared.say("In Zwischenablage kopiert ✓")
                    }
                    IconButton(symbol: "trash", help: "Diese Notiz löschen") { confirmDelete = true }
                    Button("Fertig") { save(); dismiss() }.buttonStyle(.pill).keyboardShortcut(.defaultAction)
                }
                if editing {
                    TextEditor(text: $text).font(.system(size: 14, design: .monospaced)).lineSpacing(3).scrollContentBackground(.hidden)
                        .padding(12).wellStyle(cornerRadius: 12)
                } else {
                    ScrollView {
                        MarkdownText(text: text).frame(maxWidth: .infinity, alignment: .leading).padding(4)
                    }
                }
            }
        }
        .padding(26)
        .frame(width: 700, height: 740)
        .background(Theme.surface)
        .onAppear {
            let notes = RecordingLibrary.readNotes(base)
            if notes.indices.contains(index) { note = notes[index]; text = notes[index].text }
        }
        .onDisappear(perform: save)
        .confirmationDialog("Notiz löschen?", isPresented: $confirmDelete) {
            Button("Löschen", role: .destructive) {
                var notes = Self.storedNotes(base)
                let offset = Self.legacyOffset(base)
                if index < offset {
                    try? FileManager.default.removeItem(at: RecordingLibrary.url(base, "summary.md"))
                } else if notes.indices.contains(index - offset) {
                    notes.remove(at: index - offset)
                    RecordingLibrary.writeNotes(base, notes)
                }
                note = nil
                onChange()
                RecordingLibrary.shared.reload()
                dismiss()
            }
        } message: { Text("Nur dieses Dokument wird entfernt.") }
    }

    static func storedNotes(_ base: String) -> [RecordingNote] {
        guard let data = try? Data(contentsOf: RecordingLibrary.url(base, "notes.json")) else { return [] }
        return (try? JSONDecoder().decode([RecordingNote].self, from: data)) ?? []
    }

    static func legacyOffset(_ base: String) -> Int {
        FileManager.default.fileExists(atPath: RecordingLibrary.url(base, "summary.md").path) ? 1 : 0
    }

    private func save() {
        guard let note, text != note.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let offset = Self.legacyOffset(base)
        if index < offset {
            try? Data(text.utf8).write(to: RecordingLibrary.url(base, "summary.md"), options: .atomic)
        } else {
            var notes = Self.storedNotes(base)
            guard notes.indices.contains(index - offset) else { return }
            notes[index - offset].text = text
            RecordingLibrary.writeNotes(base, notes)
        }
        self.note?.text = text
        onChange()
        RecorderController.shared.say("Notiz gespeichert ✓")
    }
}

/// Renders Markdown block by block (headings, bullets, paragraphs) with inline styling.
struct MarkdownText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let s):
                    inline(s).font(.system(size: level == 1 ? 20 : level == 2 ? 17 : 15, weight: .bold)).padding(.top, 6)
                case .bullet(let indent, let s):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").foregroundStyle(.secondary)
                        inline(s).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(indent) * 14)
                case .numbered(let n, let s):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(n).").foregroundStyle(.secondary).monospacedDigit()
                        inline(s).fixedSize(horizontal: false, vertical: true)
                    }
                case .paragraph(let s): inline(s).fixedSize(horizontal: false, vertical: true)
                case .rule: Divider()
                }
            }
        }
        .font(.system(size: 14))
        .textSelection(.enabled)
    }

    private func inline(_ s: String) -> Text {
        if let a = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) { return Text(a) }
        return Text(s)
    }

    enum Block { case heading(Int, String), bullet(Int, String), numbered(String, String), paragraph(String), rule }

    private var blocks: [Block] {
        text.components(separatedBy: .newlines).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { return nil }
            if line.allSatisfy({ "-*_".contains($0) }) && line.count >= 3 { return .rule }
            if line.hasPrefix("#") {
                let level = line.prefix { $0 == "#" }.count
                return .heading(level, line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces))
            }
            let indent = (raw.prefix { $0 == " " }.count) / 2
            for marker in ["- ", "* ", "+ ", "• "] where line.hasPrefix(marker) {
                return .bullet(indent, String(line.dropFirst(2)).replacingOccurrences(of: "[ ] ", with: "☐ ").replacingOccurrences(of: "[x] ", with: "☑ "))
            }
            if let m = line.range(of: #"^\d+[.)]\s+"#, options: .regularExpression) {
                return .numbered(String(line[m].filter(\.isNumber)), String(line[m.upperBound...]))
            }
            return .paragraph(line)
        }
    }
}
