import SwiftUI

/// "Diktieren" – dictate into a scratch pad, then reshape the text with AI (GNOME: Werkbank).
struct WorkbenchView: View {
    @Environment(DictationController.self) private var controller
    @Environment(AppState.self) private var appState
    @State private var voice = VoiceInput()
    @State private var instructionVoice = VoiceInput()
    @State private var instruction = ""
    @State private var status: String?
    @State private var statusIsError = false
    @State private var aiBusy = false
    @State private var undoText: String?
    @State private var toast: Toast?
    @State private var learned: [Pair] = []
    @FocusState private var editorFocused: Bool

    var body: some View {
        Page(maxWidth: 860) {
            PageHeader(title: "Diktieren", subtitle: subtitle)
            editorCard
            aiCard
        }
        .toast($toast)
        .onChange(of: appState.workbenchRecordRequest) { toggleDictation() }
        .sheet(isPresented: Binding(get: { !learned.isEmpty }, set: { if !$0 { learned = [] } })) {
            LearnSheet(pairs: learned) { accepted in
                if !accepted.isEmpty {
                    var config = controller.store.config
                    for pair in accepted where !config.replacements.contains(where: { $0.key.lowercased() == pair.key.lowercased() }) {
                        config.replacements.append(pair)
                    }
                    controller.store.config = config
                    toast = Toast(text: "\(accepted.count) Korrektur(en) ins Wörterbuch übernommen")
                }
                learned = []
            }
        }
    }

    private var subtitle: String {
        let how = controller.config.hotkeyMode == .pushToTalk ? "halte" : "tippe zweimal auf"
        return "Sprich hier in die Werkbank – oder überall: \(how) \(controller.config.hotkey.label)."
    }

    // MARK: Editor

    private var editorCard: some View {
        @Bindable var appState = appState
        return VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $appState.workbenchText)
                    .font(.system(size: 16))
                    .lineSpacing(5)
                    .scrollContentBackground(.hidden)
                    .focused($editorFocused)
                    .padding(.horizontal, 18).padding(.top, 18).padding(.bottom, 8)
                    .frame(minHeight: 280)
                if appState.workbenchText.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Sprich einfach los.").font(.system(size: 22, weight: .semibold)).tracking(-0.3)
                        Text("Mit dem Knopf unten oder ⌘R – der Text landet hier und lässt sich danach mit KI umformen.")
                            .font(.system(size: 13.5))
                    }
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 23).padding(.top, 22)
                    .allowsHitTesting(false)
                }
            }
            HStack(spacing: 12) {
                RecordButton(recording: voice.state == .listening, busy: voice.state == .transcribing, size: 40) { toggleDictation() }
                if voice.state == .listening {
                    AudioVisualizer(levels: voice.levels, style: controller.config.visualizer == .off ? .waves : controller.config.visualizer,
                                    color: Theme.recordRed)
                        .frame(width: 160, height: 24)
                        .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .leading)))
                }
                statusView
                Spacer()
                if !appState.workbenchText.isEmpty {
                    let words = appState.workbenchText.split(whereSeparator: \.isWhitespace).count
                    Text("\(words) Wörter")
                        .font(.system(size: 12)).foregroundStyle(.tertiary).monospacedDigit()
                    IconButton(symbol: "trash", help: "Leeren") {
                        let previous = appState.workbenchText
                        appState.workbenchText = ""
                        appState.workbenchOriginal = ""
                        toast = Toast(text: "Text geleert") { appState.workbenchText = previous }
                    }
                    Button { copyText() } label: { Label("Kopieren", systemImage: "doc.on.doc") }
                        .buttonStyle(.soft)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .animation(.snappy, value: voice.state)
        }
        .cardStyle()
    }

    @ViewBuilder private var statusView: some View {
        let text: String? = switch voice.state {
        case .listening: "Hört zu …"
        case .transcribing: "Transkribiere …"
        case .idle: aiBusy ? "KI arbeitet …" : status
        }
        if let text {
            HStack(spacing: 6) {
                if voice.state == .transcribing || aiBusy { ProgressView().controlSize(.mini) }
                Text(text).font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(statusIsError && voice.state == .idle && !aiBusy ? Theme.recordRed : .secondary)
            }
        }
    }

    // MARK: AI

    private var aiCard: some View {
        Card(padding: 16) {
            HStack {
                Eyebrow(text: "Mit KI umformen", ai: true)
                Spacer()
                Text(LLMClient.current.displayName).font(.system(size: 11.5)).foregroundStyle(.tertiary)
            }
            HStack(spacing: 8) {
                TextField("Anweisung – z. B. „mach daraus eine höfliche Absage“", text: $instruction)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .onSubmit { runInstruction(instruction) }
                IconButton(symbol: instructionVoice.state == .listening ? "stop.fill" : "mic",
                           help: "Anweisung sprechen", tint: instructionVoice.state == .listening ? Theme.recordRed : nil) {
                    instructionVoice.toggle(onText: { text in
                        instruction = text
                        runInstruction(text)
                    }, onError: { showStatus($0, error: true) })
                }
                SendButton(enabled: !instruction.isEmpty && !appState.workbenchText.isEmpty && !aiBusy) { runInstruction(instruction) }
            }
            .padding(.leading, 12).padding(.trailing, 5).frame(height: 40)
            .wellStyle(cornerRadius: 12)
            FlowLayout(spacing: 6) {
                ForEach(Prompts.workbenchPresets, id: \.label) { preset in
                    Chip(title: preset.label, symbol: preset.symbol) { runInstruction(preset.instruction) }
                        .disabled(appState.workbenchText.isEmpty || aiBusy)
                }
            }
            if let undoText {
                Button {
                    appState.workbenchText = undoText
                    self.undoText = nil
                } label: { Label("Vorherige Fassung wiederherstellen", systemImage: "arrow.uturn.backward") }
                .buttonStyle(PillButtonStyle(kind: .soft, size: .small))
            }
        }
    }

    // MARK: Actions

    private func toggleDictation() {
        voice.toggle(onText: { text in
            let separator = appState.workbenchText.isEmpty || appState.workbenchText.hasSuffix("\n") ? "" : " "
            appState.workbenchText += separator + text
            appState.workbenchOriginal += (appState.workbenchOriginal.isEmpty ? "" : " ") + text
            status = nil
        }, onError: { showStatus($0, error: true) })
    }

    private func runInstruction(_ text: String) {
        let instruction = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty, !appState.workbenchText.isEmpty, !aiBusy else { return }
        aiBusy = true
        let source = appState.workbenchText
        Task {
            do {
                let result = try await LLMClient.current.chat(Prompts.instructMessages(text: source, instruction: instruction),
                                                              temperature: 0.3, timeout: 180)
                undoText = source
                appState.workbenchText = result
                self.instruction = ""
                status = nil
            } catch {
                showStatus("Das hat nicht geklappt: \(error.localizedDescription)", error: true)
            }
            aiBusy = false
        }
    }

    private func copyText() {
        TextInserter.copy(appState.workbenchText)
        toast = Toast(text: "Kopiert")
        if controller.config.learnCorrections, !appState.workbenchOriginal.isEmpty {
            let pairs = TextPipeline.learnCorrections(original: appState.workbenchOriginal, edited: appState.workbenchText)
                .filter { pair in !controller.config.replacements.contains { $0.key.lowercased() == pair.key.lowercased() } }
            if !pairs.isEmpty { learned = pairs }
        }
    }

    private func showStatus(_ text: String, error: Bool) {
        status = text
        statusIsError = error
    }
}

struct LearnSheet: View {
    let pairs: [Pair]
    let done: ([Pair]) -> Void
    @State private var selected: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Korrekturen ins Wörterbuch übernehmen?", systemImage: "character.book.closed")
                .font(.system(size: 17, weight: .semibold))
            Text("Du hast diese Wörter korrigiert. Übernommen werden sie künftig automatisch ersetzt.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(pairs) { pair in
                    Toggle(isOn: Binding(get: { selected.contains(pair.id) },
                                         set: { if $0 { selected.insert(pair.id) } else { selected.remove(pair.id) } })) {
                        HStack {
                            Text(pair.key).strikethrough().foregroundStyle(.secondary)
                            Image(systemName: "arrow.right").font(.caption)
                            Text(pair.value).fontWeight(.semibold)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            HStack {
                Spacer()
                Button("Nicht jetzt") { done([]) }
                Button("Übernehmen") { done(pairs.filter { selected.contains($0.id) }) }
                    .buttonStyle(.pill).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
        .onAppear { selected = Set(pairs.map(\.id)) }
    }
}
