import SwiftUI

/// Bottom AI bar of a recording: ask questions, give tasks, quick chips, saved thread.
struct RecordingAIBar: View {
    let base: String
    @Binding var chat: [ChatEntry]
    let transcribed: Bool
    let focusRequest: Int
    let openTools: () -> Void
    @Environment(RecorderController.self) private var recorder
    @State private var question = ""
    @State private var drawerOpen = false
    @State private var pending: (q: String, title: String)?
    @State private var voice = VoiceInput()
    @FocusState private var focused: Bool
    private let player = AudioPlayer.shared

    struct QuickChip { let label: String; let prompt: String }
    static let chips: [QuickChip] = [
        .init(label: "Was muss ich tun?", prompt: "Was muss ich nach diesem Gespräch konkret tun? Nenne die Punkte kurz, jeweils mit Frist und von wem, falls genannt."),
        .init(label: "E-Mail mit Ergebnissen", prompt: "Entwirf eine kurze, freundliche E-Mail an die Beteiligten mit den Ergebnissen und den nächsten Schritten."),
        .init(label: "Offene Fragen", prompt: "Welche Fragen sind offen geblieben oder müssen noch geklärt werden?"),
    ]

    var body: some View {
        VStack(spacing: 10) {
            if drawerOpen && (!chat.isEmpty || pending != nil) { drawer }
            if !drawerOpen || (chat.isEmpty && pending == nil) {
                HStack(spacing: 6) {
                    ForEach(Self.chips, id: \.label) { chip in
                        Chip(title: chip.label) { send(chip.prompt, title: chip.label) }.help(chip.prompt)
                    }
                    Chip(title: "Protokoll", symbol: "doc.text") {
                        let p = NotePresetDef.named("Protokoll")!
                        recorder.summarize(base, focus: p.focus, label: p.label)
                    }
                    .help("Als Dokument erstellen")
                    Chip(title: "Mehr …", symbol: "ellipsis") { openTools() }.help("Lernnotizen, eigene Vorlagen, eigene Aufträge")
                    Spacer(minLength: 0)
                }
                .disabled(!transcribed)
                .opacity(transcribed ? 1 : 0.5)
            }
            HStack(spacing: 8) {
                Image(systemName: "sparkle").font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.ai)
                TextField(placeholder, text: $question, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .lineLimit(1...4)
                    .focused($focused)
                    .onSubmit { send(question, title: "") }
                    .disabled(!transcribed)
                if !chat.isEmpty {
                    IconButton(symbol: drawerOpen ? "chevron.down" : "text.bubble", help: "Bisheriges Gespräch anzeigen") {
                        withAnimation(.snappy) { drawerOpen.toggle() }
                    }
                }
                IconButton(symbol: voice.state == .listening ? "stop.fill" : "mic",
                           help: voice.state == .listening ? "Fertig gesprochen" : "Frage oder Auftrag einsprechen",
                           tint: voice.state == .listening ? Theme.recordRed : nil) {
                    voice.toggle(onText: { text in send(text, title: "") }, onError: { recorder.say("Nicht verstanden: \($0)") })
                }
                .disabled(!transcribed)
                SendButton(enabled: !question.trimmingCharacters(in: .whitespaces).isEmpty && pending == nil) { send(question, title: "") }
            }
            .padding(.leading, 16).padding(.trailing, 7).padding(.vertical, 7)
            .floatingStyle(cornerRadius: 22)
        }
        .frame(maxWidth: 1100)
        .padding(.horizontal, 40).padding(.top, 10).padding(.bottom, 18)
        .frame(maxWidth: .infinity)
        .background(alignment: .bottom) {
            LinearGradient(colors: [Theme.canvas.opacity(0), Theme.canvas], startPoint: .top, endPoint: .init(x: 0.5, y: 0.35))
                .allowsHitTesting(false)
        }
        .onChange(of: focusRequest) { focused = true }
    }

    private var placeholder: String {
        switch voice.state {
        case .listening: "Hört zu … (nochmal tippen zum Senden)"
        case .transcribing: "Wird verstanden …"
        case .idle: "Frag die Aufnahme oder gib der KI einen Auftrag …"
        }
    }

    private func send(_ text: String, title: String) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, pending == nil else { return }
        guard transcribed else { recorder.say("Erst transkribieren, dann kann die KI damit arbeiten."); return }
        question = ""
        pending = (q, title)
        drawerOpen = true
        Task {
            let entry = await recorder.ask(base, question: q, title: title)
            chat.append(entry)
            pending = nil
        }
    }

    // MARK: Drawer

    private var drawer: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                AIAvatar(size: 20)
                Text("Gespräch zu dieser Aufnahme").font(.system(size: 12.5, weight: .semibold))
                Spacer()
                IconButton(symbol: "trash", help: "Gespräch löschen", size: 24) {
                    try? FileManager.default.removeItem(at: RecordingLibrary.url(base, "chat.json"))
                    chat = []
                    drawerOpen = false
                }
                IconButton(symbol: "chevron.down", help: "Einklappen", size: 24) { withAnimation(.snappy) { drawerOpen = false } }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider().opacity(0.6)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(Array(chat.enumerated()), id: \.offset) { i, entry in
                            exchange(question: entry.title.isEmpty ? entry.q : entry.title, help: entry.q, answer: entry.a, entry: entry).id(i)
                        }
                        if let pending {
                            exchange(question: pending.title.isEmpty ? pending.q : pending.title, help: pending.q, answer: nil, entry: nil).id(-1)
                        }
                    }
                    .padding(16)
                }
                .onAppear { proxy.scrollTo(pending != nil ? -1 : chat.count - 1, anchor: .bottom) }
                .onChange(of: chat.count) { proxy.scrollTo(chat.count - 1, anchor: .bottom) }
            }
            .frame(maxHeight: 360)
        }
        .floatingStyle(cornerRadius: 18)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func exchange(question: String, help: String, answer: String?, entry: ChatEntry?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            QuestionBubble(text: question, help: help)
            HStack(alignment: .top, spacing: 10) {
                AIAvatar(size: 24)
                VStack(alignment: .leading, spacing: 8) {
                    if let answer {
                        let failed = answer.hasPrefix("Das hat nicht geklappt")
                        Text(Transcript.lightMarkdown(answer))
                            .font(.system(size: 14)).lineSpacing(3).textSelection(.enabled)
                            .foregroundStyle(failed ? AnyShapeStyle(Theme.recordRed) : AnyShapeStyle(.primary))
                            .fixedSize(horizontal: false, vertical: true)
                        if let entry, !failed { answerActions(entry) }
                    } else {
                        HStack(spacing: 7) { ProgressView().controlSize(.small); Text("Liest das Transkript …").foregroundStyle(.secondary) }
                            .padding(.top, 3)
                    }
                }
            }
        }
    }

    private func answerActions(_ entry: ChatEntry) -> some View {
        let stamps = Array(NSOrderedSet(array: Transcript.stamps(entry.a)).array.compactMap { $0 as? String }.prefix(5))
        return HStack(spacing: 6) {
            ForEach(stamps, id: \.self) { stamp in
                Chip(title: stamp, symbol: "play.fill") { if let s = Transcript.seconds(stamp) { player.play(base, from: s) } }
                    .help("Im Audio dorthin springen")
                    .disabled(RecordingLibrary.audioURL(base) == nil)
            }
            IconButton(symbol: "doc.on.doc", help: "Antwort kopieren", size: 26) { Exporter.copy(entry.a); recorder.say("In Zwischenablage kopiert ✓") }
            IconButton(symbol: "square.and.arrow.down", help: "Als Dokument speichern", size: 26) {
                let label = entry.title.isEmpty
                    ? entry.q.split(separator: " ").prefix(4).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: "?.! "))
                    : entry.title
                RecordingLibrary.appendNote(base, RecordingNote(label: String(label.prefix(30)), focus: entry.q,
                                                                created: RecordingLibrary.nowISO(), text: entry.a))
                RecordingLibrary.shared.reload()
                recorder.say("Als Dokument „\(label.prefix(30))“ gespeichert ✓")
            }
        }
    }
}

/// "KI-Tools": presets, own templates, own instruction.
struct AIToolsSheet: View {
    let base: String
    let askFocus: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(RecorderController.self) private var recorder
    @State private var label = ""
    @State private var instruction = ""
    @State private var saveAsPreset = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                AIAvatar(size: 26)
                Text("KI-Tools").font(.system(size: 18, weight: .bold))
                Spacer()
                Button("Schließen") { dismiss() }.buttonStyle(.soft).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 22).padding(.vertical, 16)
            Form {
                Section {
                    Button { dismiss(); askFocus() } label: {
                        row("Frag die Aufnahme", "Inhaltliche Fragen — die KI antwortet nur aus dem Transkript", "questionmark.bubble")
                    }
                    .buttonStyle(.plain)
                }
                Section("Was soll aus dem Transkript erstellt werden?") {
                    ForEach(NotePresetDef.builtIn, id: \.label) { preset in
                        Button { run(focus: preset.focus, label: preset.label) } label: { row(preset.label, preset.subtitle, preset.symbol) }
                            .buttonStyle(.plain)
                    }
                }
                let custom = ConfigStore.shared.config.notePresets
                if !custom.isEmpty {
                    Section("Eigene Vorlagen") {
                        ForEach(custom) { preset in
                            HStack {
                                Button { run(focus: preset.focus, label: preset.label) } label: { row(preset.label, preset.focus, "star") }
                                    .buttonStyle(.plain)
                                Button {
                                    ConfigStore.shared.config.notePresets.removeAll { $0.label == preset.label }
                                    recorder.say("Vorlage „\(preset.label)“ gelöscht")
                                } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless).help("Vorlage löschen")
                            }
                        }
                    }
                }
                Section("Eigener Auftrag") {
                    TextField("Name / Tab (z. B. Fragenliste)", text: $label)
                    TextField("Auftrag an die KI …", text: $instruction, axis: .vertical).lineLimit(2...5)
                    Toggle(isOn: $saveAsPreset) {
                        Text("Als Vorlage speichern")
                        Text("Wiederverwendbar im KI-Tools-Menü")
                    }
                    Button {
                        let focus = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !focus.isEmpty else { recorder.say("Bitte einen Auftrag eingeben."); return }
                        let name = label.trimmingCharacters(in: .whitespaces).isEmpty ? "Zusammenfassung" : String(label.prefix(30))
                        if saveAsPreset {
                            ConfigStore.shared.config.notePresets.removeAll { $0.label == name }
                            ConfigStore.shared.config.notePresets.append(NotePreset(label: name, focus: focus))
                            recorder.say("Vorlage „\(name)“ gespeichert ✓")
                        }
                        run(focus: focus, label: name)
                    } label: { Label("Ausführen", systemImage: "sparkles") }
                    .buttonStyle(.pill)
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 460, height: 620)
    }

    private func row(_ title: String, _ subtitle: String, _ symbol: String) -> some View {
        HStack(spacing: 12) {
            IconTile(symbol: symbol, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .contentShape(.rect)
    }

    private func run(focus: String, label: String) {
        dismiss()
        recorder.summarize(base, focus: focus, label: label)
    }
}
