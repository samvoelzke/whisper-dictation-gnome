import SwiftUI

/// "Assistent" – chat over all recordings, mails and tasks, with sources (Mac `AssistantView`).
struct AssistantView: View {
    @State private var store = AssistantStore.shared
    @State private var app = AppModel.shared
    @State private var connection = HubConnection.shared
    @State private var question = ""
    @State private var voice = VoiceInput()
    @State private var showMemory = false
    @State private var paste = false
    @State private var inbox: String?
    @FocusState private var focused: Bool

    static let suggestions: [(String, String)] = [
        ("Was steht diese Woche an?", "calendar"),
        ("Was wollte Björn zuletzt von mir?", "person.crop.circle"),
        ("Welche Fristen laufen bald ab?", "clock.badge.exclamationmark"),
        ("Fasse die letzten Meetings zusammen", "text.badge.star"),
    ]

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        if store.thread.isEmpty && store.pending == nil { emptyState }
                        ForEach(Array(store.thread.enumerated()), id: \.offset) { i, entry in item(entry).id(i) }
                        if let pending = store.pending {
                            VStack(alignment: .leading, spacing: 12) {
                                QuestionBubble(text: pending)
                                WorkerHint(status: store.pendingStatus)
                            }
                            .id(-1)
                        }
                        if let failed = store.failed {
                            Label("Das hat nicht geklappt: \(failed)", systemImage: "exclamationmark.triangle").foregroundStyle(.red).id(-2)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 20).padding(.vertical, 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .defaultScrollAnchor(.bottom)
                .background(Color(.systemBackground))
                .onChange(of: store.thread.count) { withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: store.pending) { if store.pending != nil { withAnimation { proxy.scrollTo("end", anchor: .bottom) } } }
            }
            .safeAreaInset(edge: .bottom) { composer }
            .navigationTitle("Assistent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showMemory = true } label: { Image(systemName: "brain.head.profile") }
                        .accessibilityLabel("Gedächtnis")
                }
            }
            .refreshable { await LibraryStore.shared.refreshNow() }
            .sheet(isPresented: $showMemory) { MemorySheet() }
            .sheet(isPresented: $paste) { PasteSheet { store.addPasted($0) } }
            .sheet(item: Binding(get: { inbox.map { InboxRef(id: $0) } }, set: { inbox = $0?.id })) { InboxItemSheet(id: $0.id) }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Frag mich alles über deine Arbeit").font(.title2.bold())
            Text("Ich durchsuche deine Aufnahmen, Mails und Aufgaben und nenne dir die Quellen.")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Self.suggestions, id: \.0) { text, _ in
                    Button { store.ask(text) } label: {
                        Text(text).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 13).contentShape(.rect)
                    }
                    .disabled(!connection.isPaired)
                    Divider()
                }
            }
            .padding(.top, 16)
        }
        .padding(.top, 24)
    }

    private func item(_ entry: AssistantEntry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            QuestionBubble(text: entry.q)
            AnswerView(text: entry.a) {
                if !entry.sources.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(entry.sources.prefix(8).enumerated()), id: \.offset) { _, s in
                            Button { open(s) } label: {
                                Label(sourceLabel(s), systemImage: s.kind == "inbox" ? "envelope" : s.kind == "recording" ? "waveform" : "doc")
                                    .font(.footnote).lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .disabled(s.kind != "recording" && s.kind != "inbox")
                        }
                    }
                }
            }
        }
    }

    private func sourceLabel(_ s: AssistantSource) -> String {
        let n = s.n.map { "\($0)  " } ?? ""
        if s.kind == "recording", let start = s.start {
            return (n + String(format: "%02d:%02d · ", Int(start) / 60, Int(start) % 60) + s.title).trimmingCharacters(in: .whitespaces)
        }
        return (n + s.title).trimmingCharacters(in: .whitespaces)
    }

    private func open(_ s: AssistantSource) {
        switch s.kind {
        case "recording": app.openRecording(s.ref, at: s.start)
        case "inbox": inbox = s.ref
        default: break
        }
    }

    private var composer: some View {
        HStack(spacing: 8) {
            Button { paste = true } label: { Image(systemName: "doc.on.clipboard") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Mail oder To-do-Liste einfügen")
            TextField(voice.state == .listening ? "Hört zu … (nochmal tippen zum Senden)" : "Frag etwas über alles …",
                      text: $question, axis: .vertical)
                .lineLimit(1...5)
                .focused($focused)
                .submitLabel(.send)
                .onSubmit { send() }
            if question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    voice.toggle(onText: { store.ask($0) }, onError: { AppModel.shared.show("Nicht verstanden: \($0)") })
                } label: {
                    Image(systemName: voice.state == .listening ? "stop.circle.fill" : "mic")
                        .foregroundStyle(voice.state == .listening ? .red : .accentColor)
                        .symbolEffect(.pulse, isActive: voice.state == .listening)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(voice.state == .listening ? "Fertig gesprochen" : "Frage einsprechen")
            } else {
                Button(action: send) { Image(systemName: "arrow.up").fontWeight(.semibold) }
                    .buttonStyle(.glassProminent).buttonBorderShape(.circle)
                    .disabled(store.pending != nil)
                    .accessibilityLabel("Senden")
            }
        }
        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
        .frame(minHeight: 50)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 25, style: .continuous))
        .padding(.horizontal, 12).padding(.bottom, 6)
        .disabled(!connection.isPaired)
    }

    private func send() {
        let q = question
        question = ""
        store.ask(q)
    }
}

/// "Gedächtnis" – what the AI remembered (`memory/facts.json`).
struct MemorySheet: View {
    @State private var store = AssistantStore.shared
    @Environment(\.dismiss) private var dismiss

    private var groups: [(String, [MemoryFact])] {
        var out: [(String, [MemoryFact])] = []
        for f in store.facts {
            let s = f.subject.isEmpty ? "Allgemein" : f.subject
            if let i = out.firstIndex(where: { $0.0 == s }) { out[i].1.append(f) } else { out.append((s, [f])) }
        }
        return out
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(store.facts.isEmpty
                         ? "Noch nichts gemerkt. Mit „Jetzt lernen“ lernt die KI auf deinem Mac aus deinen bisherigen Aufnahmen und Nachrichten."
                         : "\(store.facts.count) gemerkte Fakten. Die KI lernt sie aus jeder neuen Aufnahme und Nachricht und nutzt nur die passenden pro Frage. Falsches einfach wegwischen.")
                        .font(.callout).foregroundStyle(.secondary)
                    if !store.learnStatus.isEmpty {
                        HStack(spacing: 8) {
                            if store.learning { ProgressView() }
                            Text(store.learnStatus).font(.callout).foregroundStyle(.tint)
                        }
                    }
                }
                ForEach(groups, id: \.0) { subject, facts in
                    Section(subject) {
                        ForEach(facts) { fact in
                            Text(fact.text)
                                .swipeActions {
                                    Button("Vergessen", systemImage: "trash", role: .destructive) { store.forget(fact) }.tint(.red)
                                }
                                .contextMenu {
                                    Button("Vergessen", systemImage: "trash", role: .destructive) { store.forget(fact) }.tint(.red)
                                }
                        }
                    }
                }
            }
            .navigationTitle("Gedächtnis")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Jetzt lernen") { store.learn() }
                        .disabled(store.learning)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Fertig") { dismiss() } }
            }
            .refreshable { await LibraryStore.shared.refreshNow() }
        }
    }
}
