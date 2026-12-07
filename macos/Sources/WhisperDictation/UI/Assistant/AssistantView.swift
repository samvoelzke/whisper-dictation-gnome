import SwiftUI

/// "Assistent" – questions across all recordings, mails and tasks, with sources.
struct AssistantView: View {
    @Environment(AppState.self) private var appState
    @State private var thread: [AssistantEntry] = []
    @State private var pending: String?
    @State private var failed: String?
    @State private var question = ""
    @State private var voice = VoiceInput()
    @State private var toast: Toast?
    @State private var showMemory = false
    @State private var paste = false
    @State private var inbox: String?
    @State private var loaded = false
    @FocusState private var focused: Bool

    static let suggestions = ["Was steht diese Woche an?", "Was wollte Björn zuletzt von mir?",
                              "Welche Fristen laufen bald ab?", "Fasse die letzten Meetings zusammen"]

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 26) {
                        PageHeader(title: "Assistent", subtitle: "Kennt deine Aufnahmen, Nachrichten und Aufgaben") {
                            Button { showMemory = true } label: { Label("Gedächtnis", systemImage: "brain.head.profile") }
                                .buttonStyle(PillButtonStyle(kind: .soft, size: .small))
                                .help("Was die KI sich gemerkt hat")
                        }
                        if thread.isEmpty && pending == nil { emptyState }
                        ForEach(Array(thread.enumerated()), id: \.offset) { i, entry in item(entry).id(i) }
                        if let pending { pendingItem(pending).id(-1) }
                        if let failed { Text("Das hat nicht geklappt: \(failed)").foregroundStyle(Theme.recordRed).id(-2) }
                    }
                    .padding(.horizontal, 40).padding(.top, 30).padding(.bottom, 20)
                    .frame(maxWidth: 860)
                    .frame(maxWidth: .infinity)
                }
                .scrollContentBackground(.hidden)
                .onChange(of: thread.count) { withAnimation { proxy.scrollTo(thread.count - 1, anchor: .bottom) } }
                .onChange(of: pending) { if pending != nil { withAnimation { proxy.scrollTo(-1, anchor: .bottom) } } }
                .onAppear {
                    if !loaded {
                        loaded = true
                        thread = Array(AssistantHistory.load().filter { !$0.a.isEmpty }.suffix(30))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { proxy.scrollTo(thread.count - 1, anchor: .bottom) }
                    }
                    focused = true
                }
            }
            composer
        }
        .background(Theme.canvas)
        .toast($toast)
        .sheet(isPresented: $showMemory) { MemorySheet() }
        .sheet(isPresented: $paste) { PasteSheet(pasteNow: true, onDone: pasted) }
        .sheet(item: Binding(get: { inbox.map { InboxRef(id: $0) } }, set: { inbox = $0?.id })) { InboxItemSheet(id: $0.id) }
    }

    private var emptyState: some View {
        VStack(spacing: 22) {
            AIAvatar(size: 56)
                .shadow(color: Theme.accent.opacity(0.35), radius: 16, y: 6)
            VStack(spacing: 6) {
                Text("Frag mich alles über deine Arbeit").font(.system(size: 22, weight: .bold)).tracking(-0.4)
                Text("Ich durchsuche deine Aufnahmen, Mails und Aufgaben und nenne dir die Quellen.")
                    .font(.system(size: 13.5)).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(Array(Self.suggestions.enumerated()), id: \.offset) { i, s in
                    Button { ask(s) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: ["calendar", "person.crop.circle", "clock.badge.exclamationmark", "text.badge.star"][i % 4])
                                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent).frame(width: 18)
                            Text(s).font(.system(size: 13, weight: .medium)).multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                        .contentShape(.rect)
                        .rowHover()
                        .cardStyle(cornerRadius: 12)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: 560)
        }
        .frame(maxWidth: .infinity).padding(.top, 50)
    }

    private func pendingItem(_ q: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            QuestionBubble(text: q)
            HStack(spacing: 10) {
                AIAvatar()
                ProgressView().controlSize(.small)
                Text("Durchsucht dein Gedächtnis …").foregroundStyle(.secondary)
            }
        }
    }

    private func item(_ entry: AssistantEntry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            QuestionBubble(text: entry.q)
            HStack(alignment: .top, spacing: 12) {
                AIAvatar()
                VStack(alignment: .leading, spacing: 12) {
                    Text(Transcript.lightMarkdown(entry.a.replacingOccurrences(of: #"\[Q(\d+)\]"#, with: "[$1]", options: .regularExpression)))
                        .font(.system(size: 14.5)).lineSpacing(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if !entry.sources.isEmpty {
                        FlowLayout(spacing: 6) {
                            ForEach(Array(entry.sources.prefix(8).enumerated()), id: \.offset) { _, s in
                                Chip(title: sourceLabel(s), symbol: s.kind == "inbox" ? "envelope" : s.kind == "recording" ? "waveform" : "doc") { openSource(s) }
                                    .help("Quelle öffnen")
                            }
                        }
                    }
                    if let changes = entry.changes, !changes.isEmpty { changesBox(entry, changes) }
                    IconButton(symbol: "doc.on.doc", help: "Antwort kopieren", size: 26) {
                        Exporter.copy(entry.a); toast = Toast(text: "In Zwischenablage kopiert ✓")
                    }
                    .padding(.leading, -5)
                }
            }
        }
    }

    /// What the assistant changed with its tools, with undo.
    private func changesBox(_ entry: AssistantEntry, _ changes: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(entry.undone == true ? "Rückgängig gemacht" : "Geändert", systemImage: entry.undone == true ? "arrow.uturn.backward" : "checkmark.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(entry.undone == true ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color(nsColor: .systemGreen)))
                Spacer()
                if let id = entry.undo, entry.undone != true {
                    Button("Rückgängig") { undo(id) }
                        .buttonStyle(PillButtonStyle(kind: .soft, size: .small))
                }
            }
            ForEach(Array(changes.enumerated()), id: \.offset) { _, line in
                Text("• " + line).font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .strikethrough(entry.undone == true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle(cornerRadius: 12)
    }

    private func undo(_ id: String) {
        do {
            try AssistantTools.undo(id)
            TaskStore.shared.reload()
            RecordingLibrary.shared.reload()
            HubService.shared.syncSoon()
            for i in thread.indices where thread[i].undo == id { thread[i].undone = true }
            toast = Toast(text: "Änderungen rückgängig gemacht")
        } catch {
            toast = Toast(text: "Rückgängig fehlgeschlagen: \(error.localizedDescription)")
        }
    }

    private func sourceLabel(_ s: AssistantSource) -> String {
        let n = s.n.map { "\($0)  " } ?? ""
        if s.kind == "recording", let start = s.start {
            return (n + String(format: "%02d:%02d · ", Int(start) / 60, Int(start) % 60) + s.title).trimmingCharacters(in: .whitespaces)
        }
        return (n + s.title).trimmingCharacters(in: .whitespaces)
    }

    private func openSource(_ s: AssistantSource) {
        switch s.kind {
        case "recording": appState.openRecording(s.ref, at: s.start)
        case "inbox": inbox = s.ref
        default: break
        }
    }

    private var composer: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkle").font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.ai).padding(.trailing, 2)
            TextField(voice.state == .listening ? "Hört zu … (nochmal tippen zum Senden)" : "Frag etwas über alle Aufnahmen, Mails und Aufgaben …",
                      text: $question, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 14.5)).lineLimit(1...5).focused($focused)
                .onSubmit { ask(question) }
            IconButton(symbol: "doc.on.clipboard", help: "Mail oder To-do-Liste einfügen (Text oder Screenshot)") { paste = true }
            IconButton(symbol: voice.state == .listening ? "stop.fill" : "mic", help: "Einsprechen",
                       tint: voice.state == .listening ? Theme.recordRed : nil) {
                voice.toggle(onText: { ask($0) }, onError: { toast = Toast(text: "Nicht verstanden: \($0)") })
            }
            SendButton(enabled: pending == nil && !question.trimmingCharacters(in: .whitespaces).isEmpty) { ask(question) }
        }
        .padding(.leading, 18).padding(.trailing, 8).padding(.vertical, 9)
        .floatingStyle(cornerRadius: 24)
        .frame(maxWidth: 780)
        .padding(.horizontal, 40).padding(.bottom, 22).padding(.top, 8)
        .frame(maxWidth: .infinity)
        .background(alignment: .bottom) {
            LinearGradient(colors: [Theme.canvas.opacity(0), Theme.canvas], startPoint: .top, endPoint: .init(x: 0.5, y: 0.4))
                .allowsHitTesting(false)
        }
    }

    private func ask(_ text: String) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, pending == nil else { return }
        question = ""
        pending = q
        failed = nil
        Task {
            do {
                let entry = try await AssistantService.answer(q, client: LLMClient.current,
                                                              passages: ConfigStore.shared.config.memoryPassages)
                thread.append(entry)
            } catch {
                failed = error.localizedDescription
            }
            pending = nil
        }
    }

    private func pasted(_ r: InboxResult) {
        var lines = [r.summary.isEmpty ? r.toastText : r.summary]
        for (n, e) in r.list.enumerated() {
            let due = InboxItemSheet.dueLabel(e)
            lines.append("\(e.order.flatMap { $0 > 0 ? $0 : nil } ?? n + 1). \(e.task)\(due.isEmpty ? "" : " (\(due))") · \(e.status == "bekannt" ? "war schon da" : "neu")")
        }
        let entry = AssistantEntry(q: "✉ \(r.title)", a: lines.joined(separator: "\n"),
                                   sources: [AssistantSource(n: nil, kind: "inbox", ref: r.id, title: r.title)], at: RecordingLibrary.nowISO())
        AssistantHistory.append(entry)
        thread.append(entry)
    }
}

/// "Gedächtnis" – what the AI remembered.
struct MemorySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var facts: [MemoryFact] = []
    @State private var learning = false
    @State private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                IconTile(symbol: "brain.head.profile", size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Gedächtnis").font(.system(size: 18, weight: .bold))
                    Text("\(facts.count) gemerkte Fakten").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    learning = true
                    status = "Die KI lernt aus deinen Aufnahmen und Nachrichten … (läuft im Hintergrund)"
                    Task {
                        await Memory.shared.resetEmbedder()
                        await Memory.shared.syncAndLearn(nil)
                        await reload()
                        status = "Gedächtnis aktualisiert: \(facts.count) Fakten ✓"
                        learning = false
                    }
                } label: {
                    if learning { ProgressView().controlSize(.mini) }
                    Label("Jetzt lernen", systemImage: "arrow.clockwise")
                }
                .buttonStyle(PillButtonStyle(kind: .soft, size: .small))
                .disabled(learning).help("Neue Aufnahmen und Nachrichten jetzt einlernen")
                Button("Fertig") { dismiss() }.buttonStyle(.pill).keyboardShortcut(.defaultAction)
            }
            .padding(22)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(facts.isEmpty
                         ? "Noch nichts gemerkt. Mit ⟳ lernt die KI aus deinen bisherigen Aufnahmen und Nachrichten."
                         : "\(facts.count) gemerkte Fakten. Die KI lernt sie aus jeder neuen Aufnahme und Nachricht und nutzt nur die passenden pro Frage. Falsches einfach löschen.")
                        .font(.callout).foregroundStyle(.secondary)
                    if !status.isEmpty { Text(status).font(.callout).foregroundStyle(Color.accentColor) }
                    ForEach(groups, id: \.0) { subject, items in
                        VStack(alignment: .leading, spacing: 8) {
                            SectionLabel(text: subject, count: items.count)
                            RowGroup {
                                ForEach(items) { fact in
                                    HStack(alignment: .top) {
                                        Text(fact.text).font(.system(size: 13.5)).lineSpacing(2).textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Spacer()
                                        IconButton(symbol: "trash", help: "Vergessen", size: 24) {
                                            Task { await Memory.shared.deleteFact(fact.id); await reload() }
                                        }
                                    }
                                    .padding(.horizontal, 14).padding(.vertical, 10)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 22).padding(.bottom, 22)
            }
        }
        .frame(width: 660, height: 660)
        .background(Theme.canvas)
        .task { await reload() }
    }

    private var groups: [(String, [MemoryFact])] {
        var out: [(String, [MemoryFact])] = []
        for f in facts {
            let s = f.subject.isEmpty ? "Allgemein" : f.subject
            if let i = out.firstIndex(where: { $0.0 == s }) { out[i].1.append(f) } else { out.append((s, [f])) }
        }
        return out
    }

    private func reload() async { facts = await Memory.shared.allFacts() }
}

/// Settings group "Gedächtnis".
struct MemorySettingsSection: View {
    @State private var showMemory = false

    var body: some View {
        @Bindable var store = ConfigStore.shared
        Section {
            Toggle(isOn: $store.config.memoryEnabled) {
                Text("Gedächtnis aktiv")
                Text("Lernt aus jeder Aufnahme und Nachricht – für den Assistenten und die KI-Hilfe bei Aufgaben.")
            }
            Toggle(isOn: $store.config.memoryEmbeddings) {
                Text("Bedeutungssuche (Vektoren)")
                Text("Findet auch anders formulierte Stellen. Nutzt das Ollama-Modell unten, sonst Apples Sprachmodell auf dem Mac.")
            }
            .disabled(!store.config.memoryEnabled)
            TextField("Embedding-Modell (Ollama)", text: $store.config.memoryEmbedModel)
                .disabled(!store.config.memoryEnabled || !store.config.memoryEmbeddings)
            Stepper(value: $store.config.memoryPassages, in: 4...20) {
                Text("Fundstellen pro Frage: \(store.config.memoryPassages)")
            }
            LabeledContent("Gemerkte Fakten") { Button("Ansehen …") { showMemory = true } }
        } header: { Text("Gedächtnis") }
        Section {
            Toggle(isOn: $store.config.assistantTools) {
                Text("Assistent darf Änderungen vornehmen")
                Text("Aufgaben anlegen, abhaken, zusammenführen, Aufnahmen umbenennen, verschieben, Dokumente speichern – jede Änderung lässt sich unter der Antwort rückgängig machen. Nur mit Claude.")
            }
            Toggle(isOn: $store.config.assistantExternalMCP) {
                Text("Deine Claude-Verbindungen nutzen")
                Text("Gmail, Kalender, Drive, Docs … aus deinem Claude-Konto. Nach außen schreibt der Assistent nur, wenn du es in der Frage ausdrücklich verlangst.")
            }
            .disabled(!store.config.assistantTools)
        } header: { Text("Assistent – Werkzeuge") }
        .sheet(isPresented: $showMemory) { MemorySheet() }
    }
}
