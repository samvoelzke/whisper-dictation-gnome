import SwiftUI

/// Reading view of one recording – calm like Notes: title, one meta line, Überblick / Transkript,
/// a slim player docked at the bottom. Questions to the recording open in a sheet.
struct RecordingDetailView: View {
    let base: String

    enum Page: String, CaseIterable, Identifiable {
        case overview = "Überblick", transcript = "Transkript"
        var id: String { rawValue }
    }

    @State private var library = LibraryStore.shared
    @State private var tasks = TaskStore.shared
    @State private var asks = AskStore.shared
    @State private var app = AppModel.shared
    @State private var player = PlayerModel()
    @State private var page: Page = .overview
    @State private var paragraphs: [TranscriptParagraph] = []
    @State private var speakers: [String] = []
    @State private var notes: [RecordingNote] = []
    @State private var chapters: [Chapter] = []
    @State private var chat: [ChatEntry] = []
    @State private var openNote: RecordingNote?
    @State private var openTask: TaskRef?
    @State private var showChat = false
    @State private var expandedTasks = false
    @State private var query = ""
    @State private var searching = false
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var moving = false
    @State private var confirm: Confirm?
    @Environment(\.dismiss) private var dismiss

    enum Confirm: Identifiable { case retranscribe, delete; var id: Self { self } }

    private var rec: HubRecording? { library.recording(base) }

    var body: some View {
        Group {
            if let rec { content(rec) }
            else {
                ContentUnavailableView("Aufnahme nicht gefunden", systemImage: "waveform",
                                       description: Text("Sie wurde vielleicht auf einem anderen Gerät gelöscht."))
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .onAppear { reload(); consumeSeek() }
        .onChange(of: library.revision) { reload() }
        .onDisappear { player.stop() }
        .sheet(item: $openNote) { note in NoteSheet(note: note, title: rec?.title ?? "") }
        .sheet(item: $openTask) { TaskSheet(initial: $0, insideRecording: true) }
        .sheet(isPresented: $showChat) { RecordingChatSheet(base: base, transcribed: rec?.hasTranscript == true) }
        .sheet(isPresented: $moving) { FolderPicker(base: base, current: rec?.meta.folder) }
    }

    private func content(_ rec: HubRecording) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(rec.title).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4).padding(.bottom, 4)
                    .accessibilityAddTraits(.isHeader)
                Text(metaLine(rec)).font(.subheadline).foregroundStyle(.secondary)
                    .padding(.bottom, 16)
                if rec.stage != .done { progressNote(rec).padding(.bottom, 16) }
                Picker("Ansicht", selection: $page.animation(.snappy)) {
                    ForEach(Page.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.bottom, 24)
                switch page {
                case .overview: overview(rec)
                case .transcript: transcript(rec)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .background(Color(.systemBackground))
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PlayerBar(player: player, fallbackDuration: rec.meta.durationSeconds, chapters: chapters)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showChat = true } label: { Image(systemName: "sparkles") }
                    .accessibilityLabel("Frag die Aufnahme")
                    .disabled(!rec.hasTranscript)
            }
            ToolbarItem(placement: .topBarTrailing) { actionsMenu(rec) }
        }
        .alert("Titel ändern", isPresented: $renaming) {
            TextField("Titel", text: $newTitle)
            Button("Abbrechen", role: .cancel) {}
            Button("Speichern") { RecordingActions.rename(base, to: newTitle) }
        } message: { Text("Neuer Titel der Aufnahme:") }
        .confirmationDialog(confirm == .delete ? "Aufnahme löschen?" : "Erneut transkribieren?",
                            isPresented: .init(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible, presenting: confirm) { c in
            switch c {
            case .retranscribe:
                Button("Neu transkribieren", role: .destructive) {
                    RecordingActions.enqueue("transcribe", base, done: "Transkription angestoßen – ein Rechner übernimmt")
                }
            case .delete:
                Button("Löschen", role: .destructive) { RecordingActions.delete(base); dismiss() }
            }
        } message: { c in
            switch c {
            case .retranscribe: Text("Das aktuelle Transkript wird neu erstellt.")
            case .delete: Text("Audio, Transkript, Notizen und Aufgaben werden auf dem Heimserver entfernt – für alle Geräte.")
            }
        }
        .onAppear {
            let local = UploadQueue.shared.item(base: base)
            player.prepare(autoload: local.map { !$0.audioDeleted } ?? (library.cachedAudio(rec.meta) != nil)) { [base, meta = rec.meta] in
                if let local = UploadQueue.shared.item(base: base), !local.audioDeleted,
                   FileManager.default.fileExists(atPath: local.fileURL.path) { return local.fileURL }
                return try await LibraryStore.shared.audio(for: meta)
            }
        }
    }

    private func actionsMenu(_ rec: HubRecording) -> some View {
        Menu {
            if page == .transcript && !paragraphs.isEmpty {
                Button("Im Transkript suchen", systemImage: "magnifyingglass") { withAnimation { searching = true } }
            }
            Button("Titel ändern …", systemImage: "pencil") { newTitle = rec.title; renaming = true }
            Button("In Ordner verschieben …", systemImage: "folder") { moving = true }
            if !talkShare.isEmpty {
                Section("Sprecher") {
                    ForEach(talkShare, id: \.0) { name, share in Text("\(name) · \(share) %") }
                }
            }
            Section("Neu analysieren") {
                Button("KI-Schritte neu", systemImage: "sparkles") {
                    RecordingActions.enqueue("post", base, done: "KI-Schritte angestoßen – ein Rechner übernimmt")
                }
                Button("Erneut transkribieren …", systemImage: "waveform") { confirm = .retranscribe }
            }
            if !paragraphs.isEmpty {
                ShareLink(item: shareText(rec)) { Label("Transkript teilen", systemImage: "square.and.arrow.up") }
            }
            Button("Aufnahme löschen …", systemImage: "trash", role: .destructive) { confirm = .delete }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("Aktionen")
    }

    private func metaLine(_ rec: HubRecording) -> String {
        var parts: [String] = []
        parts.append(rec.created.formatted(.dateTime.locale(Locale(identifier: "de_DE")).day().month(.abbreviated).year().hour().minute()))
        if rec.meta.durationSeconds > 0 { parts.append(Format.duration(rec.meta.durationSeconds)) }
        if let kind = rec.meta.kind { parts.append(kind.title) }
        if let f = rec.meta.folder, !f.isEmpty { parts.append(f.replacingOccurrences(of: "/", with: " › ")) }
        return parts.joined(separator: " · ")
    }

    /// Talk share per speaker (words), largest first.
    private var talkShare: [(String, Int)] {
        var words: [String: Int] = [:]
        for p in paragraphs { if let s = p.speaker { words[s, default: 0] += p.body.split(separator: " ").count } }
        let total = max(1, words.values.reduce(0, +))
        return speakers.map { ($0, Int((Double(words[$0] ?? 0) / Double(total) * 100).rounded())) }.sorted { $0.1 > $1.1 }
    }

    private func progressNote(_ rec: HubRecording) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            switch rec.stage {
            case .transcribing(let f):
                Text("Wird transkribiert …").font(.subheadline)
                if let f { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
            case .failed:
                Text("Die Transkription ist fehlgeschlagen. Der Server versucht es erneut.").font(.subheadline).foregroundStyle(.red)
            default:
                Text("Wartet auf die Transkription").font(.subheadline)
                Text(HubConnection.shared.health?.laptopOnline == true
                     ? "Ein Rechner ist online und übernimmt gleich."
                     : "Sobald dein Mac läuft, übernimmt er – sonst der Heimserver nach ca. 15 Minuten.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Überblick

    private func heading(_ text: String) -> some View {
        Text(text).font(.title3.weight(.semibold)).padding(.top, 8).padding(.bottom, 10)
    }

    @ViewBuilder private func overview(_ rec: HubRecording) -> some View {
        let summaryIndex = notes.lastIndex { $0.displayLabel == "Zusammenfassung" }
        heading("Kurz gesagt")
        if let i = summaryIndex {
            let lines = Transcript.plainLines(notes[i].text)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(lines.prefix(6).enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("•").foregroundStyle(.secondary)
                        Text(line).lineSpacing(3)
                    }
                }
            }
            if lines.count > 6 || notes[i].text.count > 600 {
                Button("Ganze Zusammenfassung") { openNote = notes[i] }.padding(.top, 10)
            }
        } else {
            Text(rec.hasTranscript ? "Die Zusammenfassung erscheint, sobald ein Rechner mit KI die Aufnahme verarbeitet hat."
                 : rec.stage == .failed ? "Noch nicht transkribiert."
                 : "Wird gerade transkribiert – danach fasst die KI hier das Wichtigste zusammen.")
                .foregroundStyle(.secondary)
        }

        let all = tasks.tasks(forRecording: base)
        if !all.isEmpty {
            let mine = all.filter(\.task.isMine).sorted { ($0.task.isDone ? 1 : 0, $0.task.prioRank) < ($1.task.isDone ? 1 : 0, $1.task.prioRank) }
            let others = all.filter { !$0.task.isMine }
            heading("Deine Aufgaben").padding(.top, 20)
            if mine.isEmpty { Text("Nichts für dich zu tun.").foregroundStyle(.secondary) }
            ForEach(expandedTasks ? mine : Array(mine.prefix(5))) { ref in
                TaskRow(ref: ref, compact: true) { openTask = ref }
                Divider().padding(.leading, 38)
            }
            if expandedTasks && !others.isEmpty {
                Text("Das machen andere").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 14).padding(.bottom, 4)
                ForEach(others) { ref in
                    TaskRow(ref: ref, compact: true, others: true) { openTask = ref }
                    Divider().padding(.leading, 38)
                }
            }
            let hidden = max(0, mine.count - 5) + others.count
            if hidden > 0 || expandedTasks {
                Button(expandedTasks ? "Weniger anzeigen" : "\(hidden) weitere anzeigen") { withAnimation(.snappy) { expandedTasks.toggle() } }
                    .padding(.top, 10)
            }
        }

        if !notes.isEmpty {
            heading("Dokumente").padding(.top, 20)
            ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                Button { openNote = note } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(note.displayLabel)
                            Text(Transcript.plainLines(note.text).first ?? "").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 10)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                Divider()
            }
        }

        if !chapters.isEmpty {
            heading("Kapitel").padding(.top, 20)
            ForEach(Array(chapters.enumerated()), id: \.offset) { _, ch in
                Button {
                    if let s = Transcript.seconds(ch.time) { player.play(from: s) }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 14) {
                        Text(ch.time).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                        Text(ch.title).multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 10)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Ab hier abspielen")
                Divider()
            }
        }

        if rec.hasTranscript {
            Button { showChat = true } label: {
                Label(chat.isEmpty ? "Frag die Aufnahme …" : "Fragen zur Aufnahme (\(chat.count + asks.pending(for: base).count))", systemImage: "sparkles")
            }
            .padding(.top, 28)
        }
    }

    // MARK: Transkript

    @ViewBuilder private func transcript(_ rec: HubRecording) -> some View {
        if searching {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Im Transkript suchen", text: $query).autocorrectionDisabled()
                if !query.isEmpty { Text("\(visibleParagraphs.count) Treffer").font(.footnote).foregroundStyle(.secondary) }
                Button("Fertig") { withAnimation { searching = false; query = "" } }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 10, style: .continuous))
            .padding(.bottom, 20)
        }
        if paragraphs.isEmpty {
            Text(rec.stage == .done ? "Kein Text erkannt." : "Das Transkript erscheint hier, sobald ein Rechner die Aufnahme transkribiert hat.")
                .foregroundStyle(.secondary)
        } else {
            LazyVStack(alignment: .leading, spacing: 22) {
                ForEach(visibleParagraphs) { p in
                    paragraph(p)
                        .contentShape(.rect)
                        .onTapGesture { if let s = p.seconds { player.play(from: s) } }
                        .contextMenu {
                            Button("Kopieren", systemImage: "doc.on.doc") { UIPasteboard.general.string = p.body }
                            if let s = p.seconds { Button("Ab hier abspielen", systemImage: "play") { player.play(from: s) } }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(p.seconds != nil ? .isButton : [])
                        .accessibilityHint(p.seconds != nil ? "Ab hier abspielen" : "")
                }
            }
        }
    }

    private var visibleParagraphs: [TranscriptParagraph] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return paragraphs }
        return paragraphs.filter { $0.body.localizedCaseInsensitiveContains(q) || ($0.speaker ?? "").localizedCaseInsensitiveContains(q) }
    }

    private func paragraph(_ p: TranscriptParagraph) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if p.speaker != nil || p.stamp != nil {
                HStack(spacing: 6) {
                    if let speaker = p.speaker {
                        Text(speaker).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    if let stamp = p.stamp {
                        Text(stamp).font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                    }
                }
            }
            Text(highlighted(p.body))
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func highlighted(_ text: String) -> AttributedString {
        var s = AttributedString(text)
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return s }
        var start = s.startIndex
        while let r = s[start...].range(of: q, options: .caseInsensitive) {
            s[r].backgroundColor = .yellow.opacity(0.35)
            start = r.upperBound
        }
        return s
    }

    // MARK: Data

    private func reload() {
        guard library.recording(base) != nil else { return }
        let text = library.text(base, "txt") ?? ""
        paragraphs = Transcript.parse(text)
        speakers = Transcript.speakers(text)
        notes = library.notes(base)
        chapters = library.decode([Chapter].self, base, "chapters.json") ?? []
        chat = library.decode([ChatEntry].self, base, "chat.json") ?? []
    }

    private func consumeSeek() {
        guard let seek = app.pendingSeek, seek.base == base else { return }
        app.pendingSeek = nil
        page = .transcript
        player.play(from: seek.seconds)
    }

    private func shareText(_ rec: HubRecording) -> String {
        "\(rec.title)\n\(Format.dayAndTime(rec.created))\n\n" + paragraphs.map { p in
            [p.stamp.map { "[\($0)]" }, p.speaker.map { "\($0):" }, p.body].compactMap { $0 }.joined(separator: " ")
        }.joined(separator: "\n\n")
    }
}

/// Quick questions about a recording.
enum AskChips {
    static let all: [(label: String, symbol: String, prompt: String)] = [
        ("Was muss ich tun?", "checklist",
         "Was muss ich nach diesem Gespräch konkret tun? Nenne die Punkte kurz, jeweils mit Frist und von wem, falls genannt."),
        ("E-Mail mit Ergebnissen", "envelope",
         "Entwirf eine kurze, freundliche E-Mail an die Beteiligten mit den Ergebnissen und den nächsten Schritten."),
        ("Offene Fragen", "questionmark.bubble", "Welche Fragen sind offen geblieben oder müssen noch geklärt werden?"),
    ]
}

struct RecordingChatSheet: View {
    let base: String
    let transcribed: Bool
    @State private var library = LibraryStore.shared
    @State private var asks = AskStore.shared
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let chat = library.decode([ChatEntry].self, base, "chat.json") ?? []
        let pending = asks.pending(for: base)
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        if chat.isEmpty && pending.isEmpty {
                            Text(transcribed ? "Ein Rechner mit KI beantwortet deine Frage – die Antwort erscheint hier." : "Fragen gehen, sobald die Aufnahme transkribiert ist.")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(AskChips.all, id: \.label) { chip in
                                    Button { send(chip.prompt, chip.label) } label: {
                                        Text(chip.label).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12).contentShape(.rect)
                                    }
                                    Divider()
                                }
                            }
                            .disabled(!transcribed)
                        }
                        ForEach(Array(chat.enumerated()), id: \.offset) { _, entry in
                            VStack(alignment: .leading, spacing: 10) {
                                QuestionBubble(text: entry.title.isEmpty ? entry.q : entry.title)
                                AnswerView(text: entry.a)
                            }
                        }
                        ForEach(pending) { ask in
                            VStack(alignment: .leading, spacing: 10) {
                                QuestionBubble(text: ask.title.isEmpty ? ask.question : ask.title)
                                if let error = ask.error {
                                    HStack {
                                        Text(error).foregroundStyle(.red)
                                        Button("Ausblenden") { asks.dismiss(ask) }
                                    }
                                    .font(.callout)
                                } else {
                                    WorkerHint(status: ask.status)
                                }
                            }
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(20)
                }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: chat.count + pending.count) { withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
            }
            .safeAreaInset(edge: .bottom) { composer.padding(.horizontal, 12).padding(.bottom, 6) }
            .navigationTitle("Fragen zur Aufnahme")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private var composer: some View {
        HStack(spacing: 8) {
            TextField("Frag die Aufnahme …", text: $text, axis: .vertical).lineLimit(1...4).onSubmit { send(text, "") }
            Button { send(text, "") } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                .buttonStyle(.borderless)
                .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                .accessibilityLabel("Senden")
        }
        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
        .glassEffect(.regular.interactive(), in: .capsule)
        .disabled(!transcribed)
    }

    private func send(_ question: String, _ title: String) {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        text = ""
        Task {
            do { try await AskStore.shared.ask(base: base, question: q, title: title) }
            catch { AppModel.shared.show(error.localizedDescription) }
        }
    }
}
