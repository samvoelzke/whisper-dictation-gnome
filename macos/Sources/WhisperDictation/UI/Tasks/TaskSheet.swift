import SwiftUI

/// Task details: source, moment player, fields – and AI help on the right.
struct TaskSheet: View {
    let initial: TaskRef
    var insideRecording = false
    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var appState
    @State private var ref: TaskRef?
    @State private var text = ""
    @State private var priority = "mittel"
    @State private var due = ""
    @State private var initialDue = ""
    @State private var note = ""
    @State private var question = ""
    @State private var pending: (q: String, label: String)?
    @State private var failed: String?
    @State private var voice = VoiceInput()
    @State private var toast: Toast?
    @State private var inbox: String?
    private let player = AudioPlayer.shared

    static let chips: [(String, String)] = [
        ("Wie gehe ich das an?", "Wie gehe ich diese Aufgabe konkret an? Gib mir die Schritte."),
        ("Was wurde dazu gesagt?", "Was wurde genau zu dieser Aufgabe gesagt oder geschrieben? Mit Zeitmarken."),
        ("Antwort entwerfen", "Entwirf eine kurze Rückmeldung an den Auftraggeber zu dieser Aufgabe."),
    ]

    var body: some View {
        HStack(spacing: 0) {
            left.frame(minWidth: 480, maxWidth: .infinity)
            right.frame(width: 440)
        }
        .frame(width: 1040, height: 760)
        .background(Theme.surface)
        .overlay(alignment: .topTrailing) {
            Button("Fertig") { apply(); dismiss() }.buttonStyle(.pill).keyboardShortcut(.defaultAction).padding(16)
        }
        .toast($toast)
        .onAppear(perform: load)
        .onDisappear { apply(); voice.cancel(); if player.isPlaying { player.pause() } }
        .sheet(item: Binding(get: { inbox.map { InboxRef(id: $0) } }, set: { inbox = $0?.id })) { InboxItemSheet(id: $0.id) }
    }

    private var task: TaskItem { ref?.task ?? initial.task }

    private func load() {
        ref = initial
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
    }

    private func apply() {
        guard var r = ref else { return }
        var changed = false
        let newText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !newText.isEmpty && newText != r.task.task { r.task.task = newText; changed = true }
        if priority != r.task.prio { r.task.priority = priority; r.task.edited = true; changed = true }
        if due != initialDue {
            r.task.due = due; r.task.dueDate = TaskStore.parseDue(due); r.task.edited = true; changed = true
            initialDue = due
        }
        if note != (r.task.note ?? "") { r.task.note = note; changed = true }
        if changed { TaskStore.shared.save(r); ref = r }
    }

    // MARK: Left pane

    private var left: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack(alignment: .top, spacing: 14) {
                    CheckCircle(done: task.isDone) {
                        guard let r = ref else { return }
                        let done = !task.isDone
                        toast = TaskStore.shared.setDone(r, done)
                        ref?.task.done = done
                    }
                    .scaleEffect(1.25)
                    .padding(.top, 7)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(task.task).font(.system(size: 24, weight: .bold)).tracking(-0.4).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            HStack(spacing: 5) {
                                Circle().fill(Priority.color(priority)).frame(width: 7, height: 7)
                                Text(Priority.label(priority))
                            }
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 9).padding(.vertical, 3)
                            .background(Theme.subtle, in: .capsule)
                            let (d, style) = TaskStore.dueInfo(task)
                            if !d.isEmpty {
                                Label(d, systemImage: "calendar").font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(style.color ?? .secondary)
                                    .padding(.horizontal, 9).padding(.vertical, 3)
                                    .background((style.color ?? .secondary).opacity(0.1), in: .capsule)
                            }
                        }
                    }
                    .padding(.trailing, 70)
                }
                sourceCard
                VStack(alignment: .leading, spacing: 8) {
                    SectionLabel(text: "Details")
                    VStack(spacing: 0) {
                        field("Aufgabe") { TextField("", text: $text).textFieldStyle(.plain).onSubmit(apply) }
                        Divider().opacity(0.6)
                        field("Wichtigkeit") {
                            Picker("", selection: $priority) {
                                ForEach(Priority.all, id: \.0) { Text($0.1).tag($0.0) }
                            }
                            .pickerStyle(.segmented).labelsHidden().fixedSize()
                            .onChange(of: priority) { apply() }
                        }
                        Divider().opacity(0.6)
                        field("Frist") { TextField("z. B. 05.12.2026 oder „bis Freitag“", text: $due).textFieldStyle(.plain).onSubmit(apply) }
                        Divider().opacity(0.6)
                        field("Notiz") { TextField("Eigene Notiz …", text: $note, axis: .vertical).textFieldStyle(.plain).lineLimit(1...5).onSubmit(apply) }
                    }
                    .cardStyle()
                }
            }
            .padding(.leading, 32).padding(.trailing, 28).padding(.top, 28).padding(.bottom, 28)
        }
    }

    private func field<C: View>(_ label: String, @ViewBuilder content: () -> C) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(label).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary).frame(width: 86, alignment: .leading)
            content().font(.system(size: 13.5)).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }

    private var sourceLine: String {
        var bits: [String] = []
        switch initial.source {
        case .recording: bits.append("Aus der Aufnahme „\(initial.title)“")
        case .inbox: bits.append("Aus der Nachricht „\(initial.title)“")
        case .manual: bits.append("Eigene Aufgabe")
        }
        if let f = task.from, !f.isEmpty { bits.append("von \(f)") }
        if !task.isMine, let o = task.owner, !o.isEmpty { bits.append("macht \(o)") }
        let d = TaskStore.dueInfo(task).0
        if !d.isEmpty { bits.append(d) }
        if let o = task.order, o > 0 { bits.append("Reihenfolge #\(o)") }
        return bits.joined(separator: " · ")
    }

    private var sourceCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: initial.source == .recording ? "waveform" : initial.source == .inbox ? "envelope" : "person")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.accent)
                Text(sourceLine).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary)
            }
            if initial.source == .recording {
                if let stamp = task.time, let secs = Transcript.seconds(stamp), RecordingLibrary.audioURL(initial.ref) != nil {
                    momentPlayer(secs: secs, stamp: stamp.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
                }
                let excerpt = TaskStore.transcriptExcerpt(initial.ref, seconds: task.time.flatMap(Transcript.seconds))
                if !excerpt.isEmpty {
                    Text(excerpt).font(.system(size: 13)).lineSpacing(3).textSelection(.enabled)
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.surface, in: .rect(cornerRadius: 10, style: .continuous))
                        .overlay(alignment: .leading) { Capsule().fill(Theme.accent.opacity(0.5)).frame(width: 3).padding(.vertical, 10) }
                }
                Button {
                    apply()
                    dismiss()
                    if !insideRecording { appState.openRecording(initial.ref) }
                } label: { Label("In der Aufnahme öffnen", systemImage: "arrow.up.right") }
                .buttonStyle(PillButtonStyle(kind: .soft, size: .small))
            } else if initial.source == .inbox {
                Button { inbox = initial.ref } label: { Label("Nachricht ansehen", systemImage: "envelope") }
                    .buttonStyle(PillButtonStyle(kind: .soft, size: .small))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .wellStyle(cornerRadius: 14)
    }

    private func momentPlayer(secs: Double, stamp: String) -> some View {
        let current = player.isCurrent(initial.ref) && player.hasStarted
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    if current { player.toggle(initial.ref) } else { player.play(initial.ref, from: max(0, secs - 3)) }
                } label: {
                    Label(current ? (player.isPlaying ? "Pause" : "Weiter") : "Stelle anhören · \(stamp)",
                          systemImage: current && player.isPlaying ? "pause.fill" : "play.fill")
                }
                .buttonStyle(PillButtonStyle(kind: .pill, size: .small))
                if current {
                    IconButton(symbol: "gobackward.10", help: "10 Sekunden zurück") { player.skip(-10) }
                    IconButton(symbol: "goforward.10", help: "10 Sekunden vor") { player.skip(10) }
                    Text("\(formatClock(player.position)) / \(formatClock(player.duration))").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if current {
                Slider(value: Binding(get: { player.position }, set: { player.seek($0) }), in: 0...max(1, player.duration)).controlSize(.small)
            }
        }
    }

    // MARK: Right pane – AI

    private var right: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                AIAvatar(size: 24)
                Text("Mit der KI erledigen").font(.system(size: 14, weight: .semibold))
            }
            .padding(.top, 60)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if (task.chat ?? []).isEmpty && pending == nil {
                            Text("Die KI kennt die Stelle, an der die Aufgabe entstanden ist, und alles, was sie sich über deine Arbeit gemerkt hat.")
                                .foregroundStyle(.secondary).font(.system(size: 13)).lineSpacing(2)
                        }
                        ForEach(Array((task.chat ?? []).enumerated()), id: \.offset) { i, c in
                            exchange(c.title.isEmpty ? c.q : c.title, help: c.q, answer: c.a).id(i)
                        }
                        if let pending { exchange(pending.label.isEmpty ? pending.q : pending.label, help: pending.q, answer: nil).id(-1) }
                        if let failed { Text("Das hat nicht geklappt: \(failed)").foregroundStyle(Theme.recordRed).font(.callout).id(-2) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: task.chat?.count) { withAnimation { proxy.scrollTo((task.chat?.count ?? 1) - 1, anchor: .bottom) } }
            }
            FlowLayout(spacing: 6) {
                ForEach(Self.chips, id: \.0) { chip in Chip(title: chip.0) { ask(chip.1, label: chip.0) }.help(chip.1) }
            }
            HStack(spacing: 6) {
                TextField(voice.state == .listening ? "Hört zu … (nochmal tippen zum Senden)" : "Frag die KI zu dieser Aufgabe …", text: $question)
                    .textFieldStyle(.plain).font(.system(size: 13.5)).onSubmit { ask(question, label: "") }
                IconButton(symbol: voice.state == .listening ? "stop.fill" : "mic",
                           help: voice.state == .listening ? "Fertig gesprochen" : "Einsprechen",
                           tint: voice.state == .listening ? Theme.recordRed : nil) {
                    voice.toggle(onText: { ask($0, label: "") }, onError: { toast = Toast(text: "Nicht verstanden: \($0)") })
                }
                SendButton(enabled: pending == nil && !question.trimmingCharacters(in: .whitespaces).isEmpty) { ask(question, label: "") }
            }
            .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 6)
            .floatingStyle(cornerRadius: 20)
        }
        .padding(.horizontal, 24).padding(.bottom, 22)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(
            Color(nsColor: .windowBackgroundColor)
        )
        .overlay(alignment: .leading) { Rectangle().fill(Theme.hairline).frame(width: 0.5) }
    }

    private func exchange(_ q: String, help: String, answer: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            QuestionBubble(text: q, help: help)
            HStack(alignment: .top, spacing: 9) {
                AIAvatar(size: 22)
                if let answer {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(Transcript.lightMarkdown(answer.replacingOccurrences(of: #"\[Q(\d+)\]"#, with: "[$1]", options: .regularExpression)))
                            .font(.system(size: 13.5)).lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        IconButton(symbol: "doc.on.doc", help: "Antwort kopieren", size: 24) {
                            Exporter.copy(answer); toast = Toast(text: "In Zwischenablage kopiert ✓")
                        }
                        .padding(.leading, -5)
                    }
                } else {
                    HStack(spacing: 7) { ProgressView().controlSize(.small); Text("Liest Quelle und Gedächtnis …").foregroundStyle(.secondary) }
                        .padding(.top, 2)
                }
            }
        }
    }

    private func ask(_ q: String, label: String) {
        let q = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, pending == nil, let r = ref else { return }
        apply()
        if label.isEmpty { question = "" }
        pending = (q, label)
        failed = nil
        Task {
            do {
                let a = try await TaskStore.shared.answer(ref ?? r, question: q)
                var updated = ref ?? r
                updated.task.chat = (updated.task.chat ?? []) + [TaskChat(q: q, title: label, a: a, at: RecordingLibrary.nowISO())]
                TaskStore.shared.save(updated)
                ref = updated
            } catch {
                failed = error.localizedDescription
            }
            pending = nil
        }
    }
}

/// "Deine Aufgaben" inside a recording.
struct RecordingTasksCard: View {
    let base: String
    @Environment(RecorderController.self) private var recorder
    @State private var store = TaskStore.shared
    @State private var expanded = false
    @State private var openTask: TaskRef?

    var body: some View {
        let hasTranscript = FileManager.default.fileExists(atPath: RecordingLibrary.url(base, "txt").path)
        let hasFile = FileManager.default.fileExists(atPath: RecordingLibrary.url(base, "tasks.json").path)
        let all = store.tasks(forRecording: base)
        let mine = all.filter(\.task.isMine).sorted { ($0.task.isDone ? 1 : 0, $0.task.prioRank) < ($1.task.isDone ? 1 : 0, $1.task.prioRank) }
        let others = all.filter { !$0.task.isMine }
        let open = mine.filter { !$0.task.isDone }.count
        let busy = recorder.jobs[base]?.kind == .tasks || recorder.jobs[base]?.phase == "tasks"
        if hasTranscript {
            Card {
                HStack {
                    SectionLabel(text: "Deine Aufgaben", count: open > 0 ? open : nil)
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    else if hasFile {
                        IconButton(symbol: "arrow.clockwise", help: "Aufgaben neu erkennen") { recorder.findTasks(base) }
                    }
                }
                if !hasFile {
                    Text("Die KI sucht heraus, was du erledigen sollst, sortiert nach Wichtigkeit.").font(.system(size: 13)).foregroundStyle(.secondary)
                    Button { recorder.findTasks(base) } label: { Label("Aufgaben finden", systemImage: "sparkles") }
                        .buttonStyle(.pill).disabled(busy)
                } else if mine.isEmpty {
                    Text("Nichts für dich zu tun. 🎉").foregroundStyle(.secondary)
                }
                ForEach(expanded ? mine : Array(mine.prefix(5))) { ref in row(ref, mine: true) }
                if expanded && !others.isEmpty {
                    Text("Das machen andere").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 4)
                    ForEach(others) { ref in row(ref, mine: false) }
                }
                let hidden = max(0, mine.count - 5) + others.count
                if hidden > 0 || expanded {
                    Button(expanded ? "Weniger anzeigen" : "Alle anzeigen (\(hidden) mehr)") { withAnimation(.snappy) { expanded.toggle() } }
                        .buttonStyle(PillButtonStyle(kind: .soft, size: .small))
                }
            }
            .sheet(item: $openTask) { TaskSheet(initial: $0, insideRecording: true) }
        }
    }

    private func row(_ ref: TaskRef, mine: Bool) -> some View {
        let t = ref.task
        let sub = [t.from.flatMap { $0.isEmpty ? nil : "von \($0)" }, mine ? nil : t.owner.flatMap { $0.isEmpty ? nil : "macht \($0)" },
                   { let d = TaskStore.dueInfo(t).0; return d.isEmpty ? nil : d }(),
                   t.time.flatMap { $0.isEmpty ? nil : $0.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) }].compactMap { $0 }
        return HStack(alignment: .top, spacing: 10) {
            CheckCircle(done: t.isDone) { recorder.notice = store.setDone(ref, !t.isDone) }
            Button { openTask = ref } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(t.task).font(.system(size: 13.5)).foregroundStyle(mine ? .primary : .secondary).strikethrough(t.isDone)
                    if !sub.isEmpty { Text(sub.joined(separator: " · ")).font(.system(size: 11.5)).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if mine { Circle().fill(Priority.color(t.prio)).frame(width: 7, height: 7).padding(.top, 6).help(Priority.label(t.prio)) }
        }
        .opacity(t.isDone ? 0.55 : 1)
    }
}
