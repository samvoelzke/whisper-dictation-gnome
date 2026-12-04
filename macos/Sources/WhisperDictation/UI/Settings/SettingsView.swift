import SwiftUI

/// Settings apply immediately (no save button), like the GNOME preferences dialog.
struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Diktat", systemImage: "mic") { DictationSettings() }
            Tab("KI & Kontext", systemImage: "sparkles") { AISettings() }
            Tab("Wörterbuch", systemImage: "character.book.closed") { DictionarySettings() }
            Tab("Heimserver", systemImage: "externaldrive.connected.to.line.below") { HubSettings() }
            Tab("System", systemImage: "gearshape.2") { SystemSettings() }
        }
        .frame(width: 680, height: 640)
    }
}

// MARK: - Diktat

struct DictationSettings: View {
    @Environment(DictationController.self) private var controller
    @State private var devices: [AudioInputDevice] = []
    @State private var showModels = false

    var body: some View {
        @Bindable var store = controller.store
        Form {
            Section("Erkennung") {
                LabeledContent("Modell") {
                    HStack {
                        Text(WhisperModel.named(store.config.model).name).fontWeight(.medium)
                        if controller.loadedVariant == store.config.model {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        } else if controller.phase == .loading || controller.phase == .downloading {
                            ProgressView().controlSize(.small)
                        }
                        Button("Modell wählen …") { showModels = true }
                    }
                }
                Picker("Sprache", selection: $store.config.language) {
                    ForEach(LanguageOption.all) { Text("\($0.flag)  \($0.name)").tag($0.code) }
                }
                Toggle("Stille filtern (weniger Halluzinationen)", isOn: $store.config.vadFilter)
                Toggle(isOn: $store.config.voiceCommands) {
                    Text("Sprachbefehle")
                    Text("„neuer Absatz“, „neue Zeile“, „Doppelpunkt“, „Fragezeichen“ …")
                }
            }
            Section("Eingabe") {
                Picker("Modus", selection: $store.config.hotkeyMode) {
                    ForEach(HotkeyMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                KeyPicker(title: "Aufnahme-Taste", key: Binding(get: { store.config.hotkey }, set: { if let k = $0 { store.config.hotkey = k } }),
                          allowsNone: false)
                if store.config.hotkeyMode == .doubleTap {
                    LabeledContent("Doppel-Tipp-Fenster") {
                        HStack {
                            Slider(value: Binding(get: { Double(store.config.doubleTapWindowMs) }, set: { store.config.doubleTapWindowMs = Int($0) }),
                                   in: 150...1200, step: 10).frame(width: 200)
                            Text("\(store.config.doubleTapWindowMs) ms").monospacedDigit().frame(width: 64, alignment: .trailing)
                        }
                    }
                } else {
                    Text("Taste halten = aufnehmen, loslassen = einfügen. Kurze Tipps (< 0,25 s, z. B. ⌃C) starten keine Aufnahme.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker("Einfügen", selection: $store.config.pasteMode) {
                    ForEach(PasteMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                LabeledContent("Max. Aufnahme") {
                    HStack {
                        Slider(value: Binding(get: { Double(store.config.maxRecordSeconds) }, set: { store.config.maxRecordSeconds = Int($0) }),
                               in: 15...900, step: 15).frame(width: 200)
                        Text(formatClock(Double(store.config.maxRecordSeconds))).monospacedDigit().frame(width: 64, alignment: .trailing)
                    }
                }
                Toggle("Ton bei Start und Ende", isOn: $store.config.soundCue)
                Toggle(isOn: $store.config.restoreClipboard) {
                    Text("Zwischenablage schonen")
                    Text("Stellt den vorherigen Inhalt wieder her – pausiert automatisch, wenn ein Clipboard-Manager (Raycast, Maccy …) läuft.")
                }
                Toggle("Verlauf speichern", isOn: $store.config.saveHistory)
                Toggle("Leerzeichen anhängen", isOn: $store.config.appendSpace)
            }
            Section("Audio") {
                Picker("Mikrofon", selection: $store.config.inputDeviceUID) {
                    Text("Systemstandard").tag("")
                    ForEach(devices) { Text($0.name).tag($0.uid) }
                }
                Picker("Live-Visualisierung", selection: $store.config.visualizer) {
                    ForEach(VisualizerStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Toggle("Schwebende Anzeige beim Diktieren", isOn: $store.config.showOverlay)
            }
        }
        .formStyle(.grouped)
        .onAppear { devices = AudioDevices.inputDevices() }
        .sheet(isPresented: $showModels) { ModelGallery(selection: $store.config.model, onUse: { controller.use($0) }) }
    }
}

/// Key binding row with presets, the current custom key and "Taste erfassen".
struct KeyPicker: View {
    @Environment(DictationController.self) private var controller
    let title: String
    @Binding var key: HotkeySpec?
    var allowsNone = true
    @State private var capturing = false

    var body: some View {
        LabeledContent(title) {
            HStack {
                if capturing {
                    Text("Drücke eine Taste … (esc bricht ab)").foregroundStyle(.orange)
                } else {
                    Menu {
                        if allowsNone { Button("Aus") { key = nil } }
                        ForEach(HotkeySpec.presets.filter { $0.keyCode != controller.config.hotkey.keyCode || title == "Aufnahme-Taste" }) { preset in
                            Button(preset.label) { key = preset }
                        }
                    } label: {
                        Text(key?.label ?? "Aus")
                    }
                    .fixedSize()
                }
                Button(capturing ? "Abbrechen" : "Taste erfassen") {
                    if capturing {
                        controller.hotkeys.captureHandler = nil
                        capturing = false
                    } else {
                        capturing = true
                        controller.hotkeys.captureHandler = { spec in
                            capturing = false
                            if let spec { key = spec }
                        }
                    }
                }
            }
        }
    }
}

struct ModelGallery: View {
    @Environment(DictationController.self) private var controller
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: String
    var title = "Modell wählen"
    var onUse: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("Fertig") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(18)
            Divider()
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 12)], spacing: 12) {
                    ForEach(WhisperModel.catalog) { model in
                        ModelCard(model: model, selected: selection == model.variant) {
                            selection = model.variant
                            onUse(model.variant)
                        }
                    }
                }
                .padding(18)
            }
        }
        .frame(width: 640, height: 560)
    }
}

struct ModelCard: View {
    @Environment(DictationController.self) private var controller
    let model: WhisperModel
    let selected: Bool
    let use: () -> Void

    var body: some View {
        let downloaded = controller.downloadedVariants.contains(model.variant)
        let progress = controller.downloads[model.variant]
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.name).font(.system(size: 15, weight: .bold))
                if model.recommended {
                    Text("Empfohlen").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2).background(Theme.brand, in: .capsule)
                }
                if model.englishOnly { Text("EN").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary) }
                Spacer()
                Text(model.size).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Text(model.detail).font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: 30, alignment: .topLeading)
            HStack(spacing: 14) {
                HStack(spacing: 5) { Text("Qualität").font(.caption2).foregroundStyle(.secondary); Dots(value: model.quality, color: .indigo) }
                HStack(spacing: 5) { Text("Tempo").font(.caption2).foregroundStyle(.secondary); Dots(value: model.speed, color: .orange) }
            }
            HStack {
                if let progress {
                    ProgressView(value: progress)
                    Text("\(Int(progress * 100)) %").font(.caption).monospacedDigit()
                } else if selected {
                    Label("Ausgewählt", systemImage: "checkmark.circle.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(.green)
                    Spacer()
                } else {
                    Image(systemName: downloaded ? "arrow.down.circle.fill" : "icloud.and.arrow.down").foregroundStyle(.secondary)
                        .help(downloaded ? "Heruntergeladen" : "Wird beim Verwenden geladen")
                    Spacer()
                    if downloaded && controller.loadedVariant != model.variant && controller.config.recorderModel != model.variant {
                        Button { controller.deleteModel(model.variant) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).help("Vom Mac löschen")
                    }
                    Button("Verwenden", action: use).buttonStyle(.glassProminent)
                }
            }
            .frame(height: 26)
        }
        .padding(14)
        .background(.background.secondary, in: .rect(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(selected ? AnyShapeStyle(Theme.brand) : AnyShapeStyle(.separator.opacity(0.6)), lineWidth: selected ? 2 : 0.5))
    }
}

// MARK: - KI & Kontext

struct AISettings: View {
    @Environment(DictationController.self) private var controller
    @State private var claudeStatus: (Bool, String)?
    @State private var checkingClaude = false
    @State private var perAppText = ""

    var body: some View {
        @Bindable var store = controller.store
        Form {
            Section {
                Picker("Anbieter", selection: $store.config.llmProvider) {
                    ForEach(LLMProviderKind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                switch store.config.llmProvider {
                case .claude:
                    Picker("Claude-Modell", selection: $store.config.claudeModel) {
                        ForEach(ClaudeCLI.modelOrder, id: \.self) { Text(ClaudeCLI.models[$0] ?? $0).tag($0) }
                    }
                    LabeledContent("Claude-CLI") {
                        HStack {
                            if checkingClaude { ProgressView().controlSize(.small) }
                            if let claudeStatus {
                                Text(claudeStatus.1).foregroundStyle(claudeStatus.0 ? .green : .red).font(.caption).lineLimit(2)
                            }
                            Button("Prüfen") { checkClaude() }
                        }
                    }
                    Text("Nutzt dein Claude-Abo über die angemeldete Claude-CLI – kein API-Schlüssel. Der Text geht dabei an Anthropic.")
                        .font(.caption).foregroundStyle(.secondary)
                case .apple:
                    let availability = AppleModel.availability
                    LabeledContent("Status") {
                        Text(availability.1).foregroundStyle(availability.0 ? .green : .orange).font(.caption)
                    }
                    Text("Apples Sprachmodell läuft vollständig auf diesem Mac. Schnell und privat, aber kleiner als Ollama-Modelle oder Claude.")
                        .font(.caption).foregroundStyle(.secondary)
                case .ollama:
                    ollamaRows
                }
            } header: { Text("KI-Anbieter") } footer: {
                Text("Gilt für alle KI-Funktionen: Feinschliff, Werkbank, Notizen, Aufgaben und Assistent.")
            }

            Section("Diktier-Modus") {
                Picker("Modus", selection: $store.config.dictationMode) {
                    ForEach(DictationMode.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
                }
                Toggle(isOn: $store.config.perAppEnabled) {
                    Text("Modus je nach App wählen")
                    Text("Terminal → Roh, Mail → E-Mail, Messenger → Chat …")
                }
                if store.config.perAppEnabled {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("App-Zuordnung (App-Name oder Bundle-ID = standard | email | chat | raw)").font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $perAppText)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(height: 120)
                            .onChange(of: perAppText) { store.config.perAppModes = TextPipeline.parsePairs(perAppText) }
                    }
                }
                Toggle("Aus Korrekturen lernen", isOn: $store.config.learnCorrections)
            }

            Section("Textverbesserung beim Diktieren") {
                Toggle(isOn: $store.config.postprocess) {
                    Text("KI-Feinschliff im Standard-Modus")
                    Text("Entfernt Füllwörter, korrigiert Grammatik und Zeichensetzung.")
                }
                KeyPicker(title: "KI an/aus per Doppeltipp", key: $store.config.llmToggleKey)
                KeyPicker(title: "Befehl-Taste (markierten Text umschreiben)", key: $store.config.commandKey)
            }

            Section {
                TextEditor(text: $store.config.initialPrompt).font(.system(size: 12.5)).frame(height: 70)
            } header: { Text("Kontext für Whisper (Initial-Prompt)") } footer: {
                Text("Wörterbuch-Begriffe werden automatisch angehängt.")
            }
            Section {
                TextEditor(text: $store.config.cleanupPrompt).font(.system(size: 12.5)).frame(height: 70)
            } header: { Text("Eigener Feinschliff-Prompt (optional)") } footer: {
                Text("Leer lassen für die eingebauten Regeln mit Beispielen.")
            }
            Section {
                TextField("Name", text: $store.config.userName, prompt: Text(NSFullUserName().split(separator: " ").first.map(String.init) ?? "Vorname"))
                TextField("Über dich", text: $store.config.userAbout, prompt: Text("z. B. Werkstudent, baut KI-Workflows und Automatisierungen"), axis: .vertical)
                    .lineLimit(1...3)
            } header: { Text("Über dich") } footer: {
                Text("Die KI weiß damit, für wen sie arbeitet. In Transkripten bist du „Ich“.")
            }
            SpeakerSettingsSection()
            MemorySettingsSection()
        }
        .formStyle(.grouped)
        .onAppear {
            perAppText = TextPipeline.formatPairs(controller.config.perAppModes)
            Task { await controller.refreshOllama() }
        }
    }

    @ViewBuilder private var ollamaRows: some View {
        @Bindable var store = controller.store
        LabeledContent("Server") {
            HStack {
                if controller.ollamaRunning {
                    StatusPill(text: "Läuft", color: .green)
                } else if OllamaClient.isInstalled {
                    StatusPill(text: "Gestoppt", color: .orange)
                    Button("Starten") { controller.startOllama() }
                } else {
                    StatusPill(text: "Nicht installiert", color: .red)
                    Link("brew install ollama", destination: URL(string: "https://ollama.com/download")!)
                }
                Button { Task { await controller.refreshOllama() } } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless)
            }
        }
        TextField("Adresse", text: $store.config.ollamaHost)
        ForEach(OllamaClient.catalog, id: \.name) { item in
            HStack {
                Image(systemName: store.config.ollamaModel == item.name ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(store.config.ollamaModel == item.name ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name).fontWeight(.medium)
                    Text(item.note).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Dots(value: item.quality, color: .purple)
                if let progress = controller.ollamaPulls[item.name] {
                    ProgressView(value: progress).frame(width: 80)
                } else if controller.isOllamaModelInstalled(item.name) {
                    Text("installiert").font(.caption).foregroundStyle(.green)
                } else {
                    Button("Laden") { controller.pullOllamaModel(item.name) }.disabled(!controller.ollamaRunning)
                }
            }
            .contentShape(.rect)
            .onTapGesture { store.config.ollamaModel = item.name }
        }
        Picker("Im Speicher halten", selection: $store.config.ollamaKeepAlive) {
            Text("Sofort entladen").tag("0")
            Text("5 Minuten").tag("5m")
            Text("10 Minuten").tag("10m")
            Text("1 Stunde").tag("1h")
        }
        Toggle("Denkmodus (Reasoning-Modelle, langsamer)", isOn: $store.config.ollamaThinking)
    }

    private func checkClaude() {
        checkingClaude = true
        Task {
            claudeStatus = await ClaudeCLI.status()
            checkingClaude = false
        }
    }
}

// MARK: - Wörterbuch

struct DictionarySettings: View {
    @Environment(DictationController.self) private var controller
    @State private var terms = ""
    @State private var replacements = ""
    @State private var snippets = ""

    var body: some View {
        Form {
            Section {
                TextEditor(text: $terms).font(.system(size: 12.5, design: .monospaced)).frame(height: 110)
                    .onChange(of: terms) {
                        controller.store.config.dictionary = terms.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    }
            } header: { Text("Eigene Begriffe") } footer: {
                Text("Namen und Fachbegriffe, ein Begriff pro Zeile – fließen in die Erkennung ein.")
            }
            Section {
                TextEditor(text: $replacements).font(.system(size: 12.5, design: .monospaced)).frame(height: 110)
                    .onChange(of: replacements) { controller.store.config.replacements = TextPipeline.parsePairs(replacements) }
            } header: { Text("Ersetzungen") } footer: {
                Text("Hartnäckige Fehlerkennungen korrigieren: falsch = richtig (ganze Wörter, Groß-/Kleinschreibung egal).")
            }
            Section {
                TextEditor(text: $snippets).font(.system(size: 12.5, design: .monospaced)).frame(height: 110)
                    .onChange(of: snippets) { controller.store.config.snippets = TextPipeline.parsePairs(snippets) }
            } header: { Text("Sprach-Schnipsel") } footer: {
                Text("Sprich exakt den Auslöser, und der Text wird eingefügt: auslöser = Text. \\n = Umbruch. Variablen: {{date}}, {{time}}, {{datetime}}, {{name}}, {{clipboard}}.")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            terms = controller.config.dictionary.joined(separator: "\n")
            replacements = TextPipeline.formatPairs(controller.config.replacements)
            snippets = TextPipeline.formatPairs(controller.config.snippets)
        }
    }
}

// MARK: - System

struct SystemSettings: View {
    @Environment(DictationController.self) private var controller
    @State private var showLog = false

    var body: some View {
        @Bindable var store = controller.store
        Form {
            Section("Berechtigungen") {
                LabeledContent("Mikrofon") {
                    if controller.micStatus == .authorized { StatusPill(text: "Erlaubt", color: .green) } else {
                        Button(controller.micStatus == .notDetermined ? "Erlauben" : "Einstellungen öffnen") {
                            controller.micStatus == .notDetermined ? controller.requestMicrophone() : controller.openMicrophoneSettings()
                        }
                    }
                }
                LabeledContent("Bedienungshilfen") {
                    if controller.hasAccessibility { StatusPill(text: "Erlaubt", color: .green) } else {
                        Button("Einstellungen öffnen") {
                            TextInserter.requestAccessibility()
                            TextInserter.openAccessibilitySettings()
                        }
                    }
                }
            }
            Section("Dienst") {
                LabeledContent("Status") { StatusPill(text: controller.phase.title, color: controller.phase.color) }
                Toggle("Tasten aktiv", isOn: Binding(get: { controller.isListening }, set: { controller.setListening($0) }))
                Button("Modell neu laden") { Task { await controller.prepareModel() } }
                    .disabled(controller.phase == .recording || controller.phase.isBusy)
            }
            Section("Start") {
                Toggle("Bei Anmeldung starten", isOn: Binding(get: { controller.launchAtLogin }, set: { controller.setLaunchAtLogin($0) }))
                Toggle("Symbol im Dock", isOn: $store.config.showDockIcon)
                    .onChange(of: store.config.showDockIcon) { controller.applyDockIcon() }
            }
            Section("Diagnose") {
                LabeledContent("Whisper", value: controller.loadedVariant.map { WhisperModel.named($0).name + " · CoreML" } ?? "nicht geladen")
                LabeledContent("KI", value: LLMClient.current.displayName)
                LabeledContent("Ollama", value: controller.ollamaRunning ? "läuft (\(controller.ollamaModels.count) Modelle)" : "aus")
                LabeledContent("Clipboard-Manager", value: TextInserter.clipboardManagerRunning ? "erkannt" : "keiner")
                HStack {
                    Button("Protokoll anzeigen") { showLog = true }
                    Button("Daten im Finder") { NSWorkspace.shared.open(AppPaths.support) }
                    Button("Log im Finder") { NSWorkspace.shared.activateFileViewerSelecting([AppPaths.logFile]) }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showLog) { LogSheet() }
    }
}

struct LogSheet: View {
    @Environment(DictationController.self) private var controller
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Protokoll").font(.headline)
                Spacer()
                Button("Kopieren") { TextInserter.copy(controller.log.plainText) }
                Button("Fertig") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                List(controller.log.lines) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(line.date.formatted(date: .omitted, time: .standard)).foregroundStyle(.secondary)
                        Text(line.message).foregroundStyle(line.level == .error ? .red : line.level == .warn ? .orange : .primary)
                            .textSelection(.enabled)
                    }
                    .font(.system(size: 11, design: .monospaced))
                    .id(line.id)
                }
                .onAppear { if let last = controller.log.lines.last { proxy.scrollTo(last.id, anchor: .bottom) } }
            }
        }
        .frame(width: 720, height: 480)
    }
}
