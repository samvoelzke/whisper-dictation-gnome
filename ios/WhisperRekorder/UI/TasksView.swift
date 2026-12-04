import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// "Aufgaben" – like Reminders: sections, round check circles, quick add at the bottom.
struct TasksView: View {
    @State private var store = TaskStore.shared
    @State private var app = AppModel.shared
    @State private var connection = HubConnection.shared
    @AppStorage("showDoneTasks") private var showDone = false
    @State private var newText = ""
    @State private var newPriority = "mittel"
    @State private var openTask: TaskRef?
    @State private var paste = false
    @State private var inbox: String?
    @FocusState private var adding: Bool

    private var mine: [TaskRef] { store.items.filter(\.task.isMine).sorted { $0.created > $1.created } }

    private var subtitle: String {
        let open = mine.filter { !$0.task.isDone }
        if !open.isEmpty {
            let k = Set(open.map { "\($0.source.rawValue):\($0.ref)" }).count
            return "\(open.count) offen · aus \(k) Quelle\(k == 1 ? "" : "n")"
        }
        return mine.isEmpty ? "Eigene Aufgaben eintippen oder eine Mail einfügen" : "Alles erledigt"
    }

    private struct Group: Identifiable { let title: String; let symbol: String; let color: Color; let items: [TaskRef]; var id: String { title } }

    private var groups: [Group] {
        let open = mine.filter { !$0.task.isDone }
        let iso = DateFormatter(); iso.dateFormat = "yyyy-MM-dd"; iso.locale = Locale(identifier: "en_US_POSIX")
        let soonLimit = iso.string(from: Calendar.current.date(byAdding: .day, value: 7, to: .now)!)
        let soon = open.filter { !($0.task.dueDate ?? "").isEmpty && $0.task.dueDate! <= soonLimit }
            .sorted { (($0.task.dueDate ?? ""), $0.task.order ?? 999) < (($1.task.dueDate ?? ""), $1.task.order ?? 999) }
        let soonIDs = Set(soon.map(\.id))
        var out: [Group] = []
        if !soon.isEmpty { out.append(Group(title: "Bald fällig", symbol: "alarm.fill", color: .orange, items: soon)) }
        for (p, label) in Priority.all {
            let items = open.filter { !soonIDs.contains($0.id) && $0.task.prio == p }.sorted {
                let a = ($0.task.order.flatMap { $0 > 0 ? $0 : nil } ?? 999, ($0.task.dueDate ?? "").isEmpty ? "9999" : $0.task.dueDate!)
                let b = ($1.task.order.flatMap { $0 > 0 ? $0 : nil } ?? 999, ($1.task.dueDate ?? "").isEmpty ? "9999" : $1.task.dueDate!)
                return a != b ? a < b : $0.created > $1.created
            }
            if !items.isEmpty {
                out.append(Group(title: label, symbol: Priority.symbol(p), color: p == "hoch" ? .red : p == "mittel" ? .orange : .secondary, items: items))
            }
        }
        let done = mine.filter(\.task.isDone)
        if showDone && !done.isEmpty { out.append(Group(title: "Erledigt", symbol: "checkmark.circle", color: .secondary, items: done)) }
        return out
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 4, trailing: 20))
                    quickAdd
                }
                if mine.isEmpty {
                    ContentUnavailableView {
                        Label("Noch keine Aufgaben", systemImage: "checklist")
                    } description: {
                        Text("Aufgaben entstehen automatisch aus Meetings – oder du tippst sie oben ein oder fügst eine Mail ein.")
                    }
                    .listRowSeparator(.hidden)
                }
                ForEach(groups) { group in
                    Section {
                        ForEach(group.items) { ref in
                            TaskRow(ref: ref) { openTask = ref }
                                .swipeActions(edge: .leading) {
                                    Button(ref.task.isDone ? "Wieder offen" : "Erledigt", systemImage: ref.task.isDone ? "arrow.uturn.backward" : "checkmark") {
                                        TaskActions.toggle(ref)
                                    }
                                    .tint(.green)
                                }
                                .swipeActions(edge: .trailing) { trailingActions(ref) }
                                .contextMenu { contextActions(ref) }
                        }
                    } header: {
                        Text(group.title)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(group.title == "Bald fällig" ? Color.orange : Color.primary)
                            .textCase(nil)
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Aufgaben")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Toggle(isOn: $showDone.animation()) { Label("Erledigte zeigen", systemImage: "checkmark.circle") }
                        Button("Mail einfügen …", systemImage: "envelope") { paste = true }
                    } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel("Mehr")
                }
            }
            .refreshable { await LibraryStore.shared.refreshNow() }
            .sheet(isPresented: $paste) { PasteSheet() }
            .sheet(item: $openTask) { TaskSheet(initial: $0) }
            .sheet(item: Binding(get: { inbox.map { InboxRef(id: $0) } }, set: { inbox = $0?.id })) { InboxItemSheet(id: $0.id) }
        }
    }

    @ViewBuilder private func trailingActions(_ ref: TaskRef) -> some View {
        switch ref.source {
        case .manual:
            Button("Löschen", systemImage: "trash", role: .destructive) { TaskActions.delete(ref) }.tint(.red)
        case .recording:
            Button("Aufnahme", systemImage: "waveform") { app.openRecording(ref.ref) }.tint(.accentColor)
        case .inbox:
            Button("Nachricht", systemImage: "envelope") { inbox = ref.ref }.tint(.accentColor)
        }
    }

    @ViewBuilder private func contextActions(_ ref: TaskRef) -> some View {
        Button(ref.task.isDone ? "Wieder offen" : "Erledigt", systemImage: "checkmark.circle") { TaskActions.toggle(ref) }
        Button("Details …", systemImage: "info.circle") { openTask = ref }
        switch ref.source {
        case .recording: Button("Aufnahme öffnen", systemImage: "waveform") { app.openRecording(ref.ref) }
        case .inbox: Button("Nachricht ansehen", systemImage: "envelope") { inbox = ref.ref }
        case .manual: Button("Löschen", systemImage: "trash", role: .destructive) { TaskActions.delete(ref) }.tint(.red)
        }
    }

    private var quickAdd: some View {
        HStack(spacing: 10) {
            Image(systemName: "plus.circle.fill").font(.title2).foregroundStyle(.tint).accessibilityHidden(true)
            TextField("Neue Aufgabe", text: $newText)
                .focused($adding)
                .submitLabel(.done)
                .onSubmit(add)
            if adding || !newText.isEmpty {
                Menu {
                    Picker("Wichtigkeit", selection: $newPriority) {
                        ForEach(Priority.all, id: \.0) { Text($0.1).tag($0.0) }
                    }
                } label: {
                    Text(Priority.label(newPriority)).font(.subheadline)
                }
                .accessibilityLabel("Wichtigkeit: \(Priority.label(newPriority))")
            }
        }
        .disabled(!connection.isPaired)
    }

    private func add() {
        let text = newText
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        newText = ""
        Task {
            do { try await TaskStore.shared.addManual(text, priority: newPriority) }
            catch { newText = text; AppModel.shared.show("Nicht gespeichert: \(error.localizedDescription)") }
        }
    }
}

struct InboxRef: Identifiable { let id: String }

/// Tick / delete with undo.
enum TaskActions {
    static func toggle(_ ref: TaskRef) {
        let target = !ref.task.isDone
        Task {
            do {
                try await TaskStore.shared.setDone(ref, target)
                AppModel.shared.show(target ? "Erledigt ✓" : "Wieder offen") {
                    var back = ref
                    back.task.done = target
                    Task { try? await TaskStore.shared.setDone(back, !target) }
                }
            } catch {
                AppModel.shared.show("Nicht gespeichert: \(error.localizedDescription)")
            }
        }
    }

    static func delete(_ ref: TaskRef) {
        Task {
            do {
                if let removed = try await TaskStore.shared.deleteManual(ref) {
                    nonisolated(unsafe) let entry = removed
                    AppModel.shared.show("Aufgabe gelöscht") {
                        Task { try? await TaskStore.shared.restoreManual(entry, at: ref.index) }
                    }
                }
            } catch {
                AppModel.shared.show("Löschen fehlgeschlagen: \(error.localizedDescription)")
            }
        }
    }
}

/// One task row (Reminders style).
struct TaskRow: View {
    let ref: TaskRef
    var compact = false
    var others = false
    let open: () -> Void
    @State private var justDone = false

    var body: some View {
        let (dueText, dueStyle) = TaskStore.dueInfo(ref.task)
        let done = ref.task.isDone || justDone
        HStack(alignment: .top, spacing: 6) {
            CheckCircle(done: done, tint: .accentColor) {
                let target = !ref.task.isDone
                withAnimation(.snappy) { justDone = target }
                Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    TaskActions.toggle(ref)
                    try? await Task.sleep(for: .milliseconds(600))
                    justDone = false
                }
            }
            .padding(.leading, -6)
            Button(action: open) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if !compact && ref.task.prio == "hoch" && !done {
                            Text("!!").font(.body.weight(.bold)).foregroundStyle(.red).accessibilityLabel("Sehr wichtig")
                        }
                        Text(ref.task.task)
                            .strikethrough(done, color: .secondary)
                            .foregroundStyle(done || others ? .secondary : .primary)
                            .multilineTextAlignment(.leading)
                    }
                    let sub = subline(dueText: dueText)
                    if !sub.isEmpty || !dueText.isEmpty {
                        HStack(spacing: 0) {
                            Text(sub).foregroundStyle(.secondary)
                            if !dueText.isEmpty {
                                if !sub.isEmpty { Text(" · ").foregroundStyle(.secondary) }
                                Text(dueText).foregroundStyle(dueStyle == .over ? .red : dueStyle == .today ? .orange : .secondary)
                                    .fontWeight(dueStyle == .over || dueStyle == .today ? .semibold : .regular)
                            }
                        }
                        .font(.footnote).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if let order = ref.task.order, order > 0, !ref.task.isDone {
                Text("#\(order)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    .padding(.top, 7)
                    .accessibilityLabel("Reihenfolge \(order)")
            }
        }
        .padding(.vertical, compact ? 6 : 0)
        .opacity(done && compact ? 0.6 : 1)
    }

    private func subline(dueText: String) -> String {
        var bits: [String] = []
        if !compact { bits.append(ref.sourceLabel) }
        if let f = ref.task.from, !f.isEmpty { bits.append("von \(f)") }
        if others, let o = ref.task.owner, !o.isEmpty { bits.append("macht \(o)") }
        if compact, let t = ref.task.time, !t.isEmpty { bits.append(t.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) }
        return bits.joined(separator: " · ")
    }
}

// MARK: - Task detail

/// Task details: source, moment player, fields – and AI help (Mac `TaskSheet`).
struct TaskSheet: View {
    let initial: TaskRef
    var insideRecording = false
    @Environment(\.dismiss) private var dismiss
    @State private var store = TaskStore.shared
    @State private var app = AppModel.shared
    @State private var text = ""
    @State private var priority = "mittel"
    @State private var due = ""
    @State private var initialDue = ""
    @State private var note = ""
    @State private var question = ""
    @State private var inbox: String?
    @State private var player = PlayerModel()
    @State private var voice = VoiceInput()

    static let chips: [(String, String)] = [
        ("Wie gehe ich das an?", "Wie gehe ich diese Aufgabe konkret an? Gib mir die Schritte."),
        ("Was wurde dazu gesagt?", "Was wurde genau zu dieser Aufgabe gesagt oder geschrieben? Mit Zeitmarken."),
        ("Antwort entwerfen", "Entwirf eine kurze Rückmeldung an den Auftraggeber zu dieser Aufgabe."),
    ]

    private var ref: TaskRef { store.current(initial.id) ?? initial }
    private var task: TaskItem { ref.task }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        CheckCircle(done: task.isDone, size: 26) { TaskActions.toggle(ref) }
                            .padding(.leading, -8)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(task.task).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 8) {
                                StatusPill(text: Priority.label(priority), symbol: Priority.symbol(priority),
                                           tint: priority == "hoch" ? .red : priority == "mittel" ? .orange : .secondary)
                                let (d, style) = TaskStore.dueInfo(task)
                                if !d.isEmpty {
                                    StatusPill(text: d, symbol: "calendar", tint: style == .over ? .red : style == .today ? .orange : .secondary)
                                }
                            }
                        }
                        .padding(.top, 4)
                    }
                }

                sourceSection

                Section("Details") {
                    TextField("Aufgabe", text: $text, axis: .vertical).onSubmit(apply)
                    Picker("Wichtigkeit", selection: $priority) {
                        ForEach(Priority.all, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: priority) { apply() }
                    LabeledContent("Frist") {
                        TextField("z. B. 05.12.2026 oder „bis Freitag“", text: $due).multilineTextAlignment(.trailing).onSubmit(apply)
                    }
                    TextField("Eigene Notiz …", text: $note, axis: .vertical).lineLimit(1...6).onSubmit(apply)
                }

                aiSection
            }
            .navigationTitle("Aufgabe")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fertig") { apply(); dismiss() } } }
            .onAppear(perform: load)
            .onDisappear { apply(); player.stop(); voice.cancel() }
            .sheet(item: Binding(get: { inbox.map { InboxRef(id: $0) } }, set: { inbox = $0?.id })) { InboxItemSheet(id: $0.id) }
        }
        .presentationDetents([.large])
    }

    private func load() {
        let t = initial.task
        text = t.task
        priority = t.prio
        note = t.note ?? ""
        if let iso = t.dueDate, !iso.isEmpty, let date = TaskStore.dateFromISO(iso) {
            let f = DateFormatter(); f.dateFormat = "dd.MM.yyyy"
            let nice = f.string(from: date)
            let d = t.due ?? ""
            due = d.isEmpty ? nice : d.contains(nice) ? d : "\(d) (\(nice))"
        } else {
            due = t.due ?? ""
        }
        initialDue = due
        if initial.source == .recording, let secs = task.time.flatMap(Transcript.seconds),
           let meta = LibraryStore.shared.recording(initial.ref)?.meta {
            let base = initial.ref
            player.prepare(autoload: false) {
                if let local = UploadQueue.shared.item(base: base), !local.audioDeleted,
                   FileManager.default.fileExists(atPath: local.fileURL.path) { return local.fileURL }
                return try await LibraryStore.shared.audio(for: meta)
            }
            _ = secs
        }
    }

    /// Same rules as the Mac: priority / due changes set `edited`, due also sets `due_date`.
    private func apply() {
        let r = ref
        var changes: [String: Any] = [:]
        let newText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !newText.isEmpty && newText != r.task.task { changes["task"] = newText }
        if priority != r.task.prio { changes["priority"] = priority; changes["edited"] = true }
        if due != initialDue {
            changes["due"] = due; changes["due_date"] = TaskStore.parseDue(due); changes["edited"] = true
            initialDue = due
        }
        if note != (r.task.note ?? "") { changes["note"] = note }
        guard !changes.isEmpty else { return }
        nonisolated(unsafe) let c = changes
        Task {
            do { try await store.mutate(r) { t in for (k, v) in c { t[k] = v } } }
            catch { AppModel.shared.show("Nicht gespeichert: \(error.localizedDescription)") }
        }
    }

    // MARK: Source

    private var sourceLine: String {
        var bits: [String] = []
        switch initial.source {
        case .recording: bits.append("Aus der Aufnahme „\(initial.title)“")
        case .inbox: bits.append("Aus der Nachricht „\(initial.title)“")
        case .manual: bits.append("Eigene Aufgabe")
        }
        if let f = task.from, !f.isEmpty { bits.append("von \(f)") }
        if !task.isMine, let o = task.owner, !o.isEmpty { bits.append("macht \(o)") }
        if let o = task.order, o > 0 { bits.append("Reihenfolge #\(o)") }
        return bits.joined(separator: " · ")
    }

    @ViewBuilder private var sourceSection: some View {
        Section {
            Label(sourceLine, systemImage: initial.symbol).font(.subheadline).foregroundStyle(.secondary)
            if initial.source == .recording {
                if let stamp = task.time, let secs = Transcript.seconds(stamp) {
                    momentPlayer(secs: secs, stamp: stamp.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
                }
                let excerpt = TaskStore.transcriptExcerpt(initial.ref, seconds: task.time.flatMap(Transcript.seconds))
                if !excerpt.isEmpty {
                    Text(excerpt).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if !insideRecording {
                    Button { apply(); dismiss(); app.openRecording(initial.ref, at: task.time.flatMap(Transcript.seconds)) } label: {
                        Label("In der Aufnahme öffnen", systemImage: "arrow.up.right")
                    }
                }
            } else if initial.source == .inbox {
                Button { inbox = initial.ref } label: { Label("Nachricht ansehen", systemImage: "envelope") }
            }
        } header: { Text("Quelle") }
    }

    private func momentPlayer(secs: Double, stamp: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Button {
                    if player.ready { player.toggle() } else { player.play(from: max(0, secs - 3)) }
                } label: {
                    Label(player.ready ? (player.isPlaying ? "Pause" : "Weiter") : "Stelle anhören · \(stamp)",
                          systemImage: player.isPlaying ? "pause.fill" : "play.fill")
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.borderless)
                if player.loading { ProgressView() }
                if player.ready {
                    Spacer()
                    Button { player.skip(-10) } label: { Image(systemName: "gobackward.10") }.buttonStyle(.borderless)
                        .accessibilityLabel("10 Sekunden zurück")
                    Button { player.skip(10) } label: { Image(systemName: "goforward.10") }.buttonStyle(.borderless)
                        .accessibilityLabel("10 Sekunden vor")
                }
            }
            if player.ready {
                HStack {
                    Slider(value: Binding(get: { player.current }, set: { player.seek($0) }), in: 0...max(1, player.duration))
                    Text("\(Format.clock(player.current)) / \(Format.clock(player.duration))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if let error = player.error { Text(error).font(.caption).foregroundStyle(.red) }
        }
    }

    // MARK: AI

    @ViewBuilder private var aiSection: some View {
        Section {
            if task.chat.isEmpty && store.pendingAsk[ref.id] == nil {
                Text("Die KI kennt die Stelle, an der die Aufgabe entstanden ist, und alles, was sie sich über deine Arbeit gemerkt hat.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(Array(task.chat.enumerated()), id: \.offset) { _, c in
                VStack(alignment: .leading, spacing: 10) {
                    QuestionBubble(text: c.title.isEmpty ? c.q : c.title)
                    AnswerView(text: c.a)
                }
                .padding(.vertical, 4)
            }
            if let p = store.pendingAsk[ref.id] {
                VStack(alignment: .leading, spacing: 10) {
                    QuestionBubble(text: p.label.isEmpty ? p.q : p.label)
                    WorkerHint(status: p.status)
                }
                .padding(.vertical, 4)
            }
            if let error = store.askError[ref.id] {
                Text("Das hat nicht geklappt: \(error)").foregroundStyle(.red).font(.callout)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Self.chips, id: \.0) { chip in
                        Button(chip.0) { ask(chip.1, label: chip.0) }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                    }
                }
            }
            HStack(spacing: 8) {
                TextField(voice.state == .listening ? "Hört zu … (nochmal tippen zum Senden)" : "Frag die KI zu dieser Aufgabe …",
                          text: $question, axis: .vertical)
                    .lineLimit(1...4)
                    .onSubmit { ask(question, label: "") }
                Button {
                    voice.toggle(onText: { ask($0, label: "") }, onError: { AppModel.shared.show("Nicht verstanden: \($0)") })
                } label: {
                    Image(systemName: voice.state == .listening ? "stop.circle.fill" : "mic")
                        .foregroundStyle(voice.state == .listening ? .red : .accentColor)
                        .symbolEffect(.pulse, isActive: voice.state == .listening)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(voice.state == .listening ? "Fertig gesprochen" : "Einsprechen")
                Button { ask(question, label: "") } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .buttonStyle(.borderless)
                    .disabled(question.trimmingCharacters(in: .whitespaces).isEmpty || store.pendingAsk[ref.id] != nil)
                    .accessibilityLabel("Senden")
            }
        } header: {
            Label("Mit der KI erledigen", systemImage: "sparkles")
        }
    }

    private func ask(_ q: String, label: String) {
        let q = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, store.pendingAsk[ref.id] == nil else { return }
        apply()
        if label.isEmpty { question = "" }
        store.ask(ref, question: q, label: label)
    }
}

// MARK: - Paste a mail

/// "Mail oder To-do-Liste einfügen" → `inbox` job.
struct PasteSheet: View {
    var onDone: ((InboxResult) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var image: UIImage?
    @State private var photo: PhotosPickerItem?
    @State private var running = false
    @State private var status = ""
    @State private var error: String?
    @State private var result: InboxResult?

    var body: some View {
        NavigationStack {
            Form {
                if let result {
                    Section {
                        Label(result.toastText, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        if !result.summary.isEmpty { Text(result.summary) }
                    }
                    if !result.list.isEmpty {
                        Section("Reihenfolge") {
                            ForEach(Array(result.list.enumerated()), id: \.offset) { n, e in
                                InboxListRow(n: n, entry: e)
                            }
                        }
                    }
                } else {
                    Section {
                        Text("Füge eine E-Mail oder Nachricht ein: Text oder Screenshot. Die KI gleicht sie mit deinen Aufgaben ab: Neues kommt dazu, Bekanntes bekommt Frist und Reihenfolge.")
                            .font(.callout).foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            PasteButton(supportedContentTypes: [.image, .plainText]) { providers in pasted(providers) }
                                .buttonBorderShape(.capsule)
                                .labelStyle(.titleAndIcon)
                            PhotosPicker(selection: $photo, matching: .screenshots) {
                                Label("Screenshot", systemImage: "photo")
                            }
                            .buttonStyle(.bordered).buttonBorderShape(.capsule)
                        }
                    }
                    if let image {
                        Section {
                            Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 240).frame(maxWidth: .infinity)
                            Button("Bild entfernen", systemImage: "xmark.circle", role: .destructive) { self.image = nil; photo = nil }
                        }
                    }
                    Section("Text") {
                        TextEditor(text: $text).frame(minHeight: 160)
                    }
                    if running {
                        Section { WorkerHint(status: status) }
                    }
                    if let error {
                        Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                    }
                }
            }
            .navigationTitle("Mail einfügen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if result != nil {
                    ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
                } else {
                    ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        if running { ProgressView() } else {
                            Button("Auswerten") { run() }
                                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && image == nil)
                        }
                    }
                }
            }
            .onChange(of: photo) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: data) { image = img }
                }
            }
        }
    }

    private func pasted(_ providers: [NSItemProvider]) {
        for p in providers {
            if p.canLoadObject(ofClass: UIImage.self) {
                _ = p.loadObject(ofClass: UIImage.self) { obj, _ in
                    let img = obj as? UIImage
                    Task { @MainActor in if let img { self.image = img } }
                }
            } else if p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                _ = p.loadObject(ofClass: NSString.self) { obj, _ in
                    let s = (obj as? NSString).map(String.init) ?? ""
                    Task { @MainActor in self.text += s }
                }
            }
        }
    }

    private func run() {
        running = true
        error = nil
        status = "queued"
        let png = image?.pngData()
        let text = self.text
        Task {
            do {
                let r = try await InboxService.add(text: text, imagePNG: png) { status = $0 }
                result = r
                onDone?(r)
                AppModel.shared.show(r.toastText)
            } catch {
                self.error = "Fehler: \(error.localizedDescription)"
            }
            running = false
        }
    }
}

struct InboxListRow: View {
    let n: Int
    let entry: InboxListEntry

    var body: some View {
        let due = InboxListEntry.dueLabel(entry)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(entry.order.flatMap { $0 > 0 ? $0 : nil } ?? n + 1).").monospacedDigit().foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.task)
                Text([due.isEmpty ? nil : due, entry.status == "bekannt" ? "war schon bekannt" : "neu"].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// A pasted mail / to-do list (`inbox/<id>.json`).
struct InboxItemSheet: View {
    let id: String
    @Environment(\.dismiss) private var dismiss
    @State private var library = LibraryStore.shared
    @State private var image: UIImage?

    var body: some View {
        let item = InboxItem(library.data(path: "inbox/\(id).json"))
        NavigationStack {
            List {
                if let item {
                    Section {
                        Text(Format.parseCreated(item.created).map(Format.dayAndTime) ?? "").font(.footnote).foregroundStyle(.secondary)
                        if let image {
                            Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 320).frame(maxWidth: .infinity)
                        }
                        let body = item.text.isEmpty ? item.imageText : item.text
                        if !body.isEmpty { Text(body).textSelection(.enabled) }
                    }
                    if !item.summary.isEmpty {
                        Section { Text(item.summary) } header: { Label("Kurz gesagt", systemImage: "sparkles") }
                    }
                    if !item.list.isEmpty {
                        Section("Reihenfolge") {
                            ForEach(Array(item.list.enumerated()), id: \.offset) { n, e in InboxListRow(n: n, entry: e) }
                        }
                    } else if !item.tasks.isEmpty {
                        Section("Erkannte Aufgaben") {
                            ForEach(Array(item.tasks.enumerated()), id: \.offset) { _, t in
                                Label(t.task, systemImage: t.isDone ? "checkmark.circle.fill" : "circle")
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("Nachricht nicht gefunden", systemImage: "envelope")
                }
            }
            .navigationTitle(item?.title.isEmpty == false ? item!.title : "Nachricht")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } } }
            .task {
                guard let item, !item.image.isEmpty else { return }
                let path = item.image.hasPrefix("inbox/") ? item.image : "inbox/" + item.image
                if let url = try? await library.file(path), let img = UIImage(contentsOfFile: url.path) { image = img }
            }
        }
    }
}
