import AVFoundation
import AppKit
import Observation
import ServiceManagement

enum DictationPhase: Equatable {
    case starting, downloading, loading, ready, recording, transcribing, refining
    case failed(String)

    var title: String {
        switch self {
        case .starting: "Startet …"
        case .downloading: "Modell wird geladen …"
        case .loading: "Modell wird vorbereitet …"
        case .ready: "Bereit"
        case .recording: "Aufnahme läuft"
        case .transcribing: "Transkribiere …"
        case .refining: "KI verfeinert …"
        case .failed: "Fehler"
        }
    }

    var isBusy: Bool { self == .transcribing || self == .refining }
}

/// Transient overlay feedback (GNOME used one in-place desktop notification for this).
struct Flash: Equatable {
    enum Kind { case success, info, warning }
    let kind: Kind
    let title: String
    let detail: String
}

/// The in-process replacement of the GNOME background daemon.
@Observable
final class DictationController {
    static let shared = DictationController()

    let store = ConfigStore.shared
    let history = HistoryStore.shared
    let log = LogStore.shared
    var config: AppConfig { store.config }

    // State
    private(set) var phase: DictationPhase = .starting
    private(set) var isListening = true
    private(set) var isCommandRecording = false
    private(set) var recordingStartedAt: Date?
    private(set) var levels: [Float] = Array(repeating: 0, count: 48)
    private(set) var flash: Flash?
    private(set) var lastEntry: DictationEntry?
    private(set) var lastHotkeyAt: Date?

    // Models
    private(set) var loadedVariant: String?
    private(set) var downloads: [String: Double] = [:]
    private(set) var downloadedVariants: Set<String> = []

    // Permissions
    private(set) var hasAccessibility = TextInserter.hasAccessibility
    private(set) var micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled

    // Ollama
    private(set) var ollamaRunning = false
    private(set) var ollamaModels: [OllamaModelInfo] = []
    private(set) var ollamaPulls: [String: Double] = [:]

    @ObservationIgnored let engine = WhisperEngine()
    @ObservationIgnored let hotkeys = HotkeyMonitor()
    @ObservationIgnored private let recorder = MicRecorder()
    @ObservationIgnored private var autoStopTask: Task<Void, Never>?
    @ObservationIgnored private var flashTask: Task<Void, Never>?
    @ObservationIgnored private var pttRevealTask: Task<Void, Never>?
    @ObservationIgnored private var targetApp: NSRunningApplication?
    @ObservationIgnored private var commandSelection: String?
    @ObservationIgnored var overlay: OverlayPanel?

    private init() {}

    // MARK: Lifecycle

    func bootstrap() {
        log.info("Whisper Dictation startet (macOS \(ProcessInfo.processInfo.operatingSystemVersionString))")
        refreshDownloaded()
        hotkeys.onAction = { [weak self] action in self?.handle(action) }
        hotkeys.start()
        recorder.onLevel = { [weak self] level in Task { @MainActor in self?.push(level: level) } }
        if !hasAccessibility { TextInserter.requestAccessibility() }
        if micStatus == .notDetermined { requestMicrophone() }
        Task { await pollPermissions() }
        Task { await prepareModel() }
        Task { await refreshOllama() }
    }

    private func pollPermissions() async {
        while true {
            try? await Task.sleep(for: .seconds(2))
            let ax = TextInserter.hasAccessibility
            if ax != hasAccessibility {
                hasAccessibility = ax
                log.info("Bedienungshilfen: \(ax ? "erteilt" : "fehlt")")
                if ax { hotkeys.start() }
            }
            micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    /// GNOME: daemon start/stop – here it pauses the global keys.
    func setListening(_ on: Bool) {
        isListening = on
        if on { hotkeys.start() } else { hotkeys.stop() }
        log.info(on ? "Tasten aktiv" : "Tasten pausiert")
    }

    // MARK: Models

    func refreshDownloaded() {
        downloadedVariants = Set(WhisperModel.catalog.map(\.variant).filter(WhisperModel.isDownloaded))
        for v in [config.model, config.recorderModel] where WhisperModel.isDownloaded(v) { downloadedVariants.insert(v) }
    }

    func prepareModel() async {
        let variant = config.model
        let name = WhisperModel.named(variant).name
        if phase == .recording { _ = recorder.stop() }
        do {
            if !WhisperModel.isDownloaded(variant) {
                phase = .downloading
                log.info("Lade Modell \(name) herunter …")
                try await download(variant)
            }
            guard variant == config.model else { return }
            phase = .loading
            loadedVariant = nil
            let start = Date()
            try await engine.load(variant: variant)
            guard variant == config.model else { return }
            loadedVariant = variant
            phase = .ready
            log.info("Modell \(name) bereit nach \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
            let hint = config.hotkeyMode == .pushToTalk ? "\(config.hotkey.label) halten zum Diktieren"
                                                         : "Doppelt \(config.hotkey.label) startet die Aufnahme"
            showFlash(.init(kind: .success, title: "Bereit", detail: hint))
        } catch {
            log.error("Modell konnte nicht geladen werden: \(error.localizedDescription)")
            phase = .failed(error.localizedDescription)
        }
    }

    func download(_ variant: String) async throws {
        guard downloads[variant] == nil else { return }
        downloads[variant] = 0
        defer { downloads[variant] = nil }
        try await WhisperEngine.download(variant) { fraction in
            Task { @MainActor in
                let shared = DictationController.shared
                if shared.downloads[variant] != nil { shared.downloads[variant] = fraction }
            }
        }
        refreshDownloaded()
        log.info("Download abgeschlossen: \(WhisperModel.named(variant).name)")
    }

    func downloadOnly(_ variant: String) {
        Task {
            do { try await download(variant) } catch { log.error("Download fehlgeschlagen: \(error.localizedDescription)") }
        }
    }

    func use(_ variant: String) {
        guard variant != loadedVariant || phase != .ready else { return }
        store.config.model = variant
        Task { await prepareModel() }
    }

    func deleteModel(_ variant: String) {
        guard variant != loadedVariant else { return }
        try? FileManager.default.removeItem(at: WhisperModel.folder(for: variant))
        log.info("Modell gelöscht: \(WhisperModel.named(variant).name)")
        refreshDownloaded()
    }

    // MARK: Hotkey actions

    private func handle(_ action: HotkeyMonitor.Action) {
        guard isListening || action == .escape else { return }
        lastHotkeyAt = .now
        switch action {
        case .toggle:
            toggle()
        case .pttStart:
            if phase == .ready { startRecording(revealDelay: HotkeyMonitor.pttMinHold) }
        case .pttStop:
            if phase == .recording { stopRecording() }
        case .pttCancel:
            if phase == .recording { cancelRecording(silent: true) }
        case .escape:
            if phase == .recording { cancelRecording(silent: false) }
        case .llmToggle:
            store.config.postprocess.toggle()
            NSSound(named: "Pop")?.play()
            showFlash(.init(kind: .info, title: config.postprocess ? "KI-Feinschliff AN" : "KI-Feinschliff AUS",
                            detail: LLMClient.current.displayName))
        case .command:
            if phase == .recording, isCommandRecording { stopRecording() } else { startCommand() }
        }
    }

    func toggle() {
        switch phase {
        case .recording: stopRecording()
        case .ready: startRecording()
        case .transcribing, .refining:
            showFlash(.init(kind: .info, title: "Noch beschäftigt", detail: "Die letzte Aufnahme wird noch verarbeitet."))
        case .downloading, .loading, .starting:
            showFlash(.init(kind: .info, title: "Einen Moment", detail: "Das Modell wird noch vorbereitet."))
        case .failed:
            showFlash(.init(kind: .warning, title: "Kein Modell bereit", detail: "Bitte in den Einstellungen ein Modell wählen."))
        }
    }

    private func startCommand() {
        guard phase == .ready else { return }
        Task {
            guard let selection = await TextInserter.selectedText(), !selection.isEmpty else {
                showFlash(.init(kind: .warning, title: "Nichts markiert", detail: "Markiere zuerst den Text, den die KI umschreiben soll."))
                return
            }
            commandSelection = selection
            startRecording(command: true)
        }
    }

    // MARK: Recording

    func startRecording(command: Bool = false, revealDelay: TimeInterval = 0) {
        guard phase == .ready else { return }
        guard micStatus == .authorized else {
            requestMicrophone()
            showFlash(.init(kind: .warning, title: "Mikrofon nicht erlaubt", detail: "Bitte Zugriff in den Systemeinstellungen erlauben."))
            return
        }
        targetApp = NSWorkspace.shared.frontmostApplication
        do {
            try recorder.start(deviceUID: config.inputDeviceUID.isEmpty ? nil : config.inputDeviceUID)
        } catch {
            log.error("Aufnahme konnte nicht starten: \(error.localizedDescription)")
            showFlash(.init(kind: .warning, title: "Aufnahme fehlgeschlagen", detail: error.localizedDescription))
            return
        }
        isCommandRecording = command
        if !command { commandSelection = nil }
        levels = Array(repeating: 0, count: levels.count)
        recordingStartedAt = .now
        phase = .recording
        flash = nil
        pttRevealTask?.cancel()
        pttRevealTask = Task { [weak self] in
            if revealDelay > 0 { try? await Task.sleep(for: .seconds(revealDelay)) }
            guard let self, !Task.isCancelled, self.phase == .recording else { return }
            self.cue("Tink")
            self.overlay?.show()
        }
        log.info("Aufnahme gestartet\(command ? " (Befehl)" : "") – Ziel: \(targetApp?.localizedName ?? "–")")

        let limit = config.maxRecordSeconds
        autoStopTask?.cancel()
        autoStopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            guard let self, !Task.isCancelled, self.phase == .recording else { return }
            self.showFlash(.init(kind: .info, title: "Aufnahme wird beendet", detail: "Maximale Aufnahmedauer erreicht."))
            self.stopRecording()
        }
    }

    func cancelRecording(silent: Bool) {
        guard phase == .recording else { return }
        autoStopTask?.cancel()
        pttRevealTask?.cancel()
        _ = recorder.stop()
        recordingStartedAt = nil
        isCommandRecording = false
        commandSelection = nil
        phase = .ready
        if silent {
            overlay?.hide()
        } else {
            cue("Funk")
            showFlash(.init(kind: .info, title: "✖ Abgebrochen", detail: "Die Aufnahme wurde verworfen."))
        }
    }

    func stopRecording() {
        guard phase == .recording else { return }
        autoStopTask?.cancel()
        pttRevealTask?.cancel()
        let samples = recorder.stop()
        let duration = recordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        recordingStartedAt = nil
        let command = isCommandRecording ? commandSelection : nil
        isCommandRecording = false
        commandSelection = nil
        phase = .transcribing
        overlay?.show()
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        log.info("Aufnahme gestoppt – \(String(format: "%.1f", duration)) s, \(samples.count) Samples (\(recorder.diagnostics)), Pegel RMS \(String(format: "%.4f", rmsOf(samples))) / Spitze \(String(format: "%.3f", peak)), Verstärkung ×\(String(format: "%.1f", AudioGain.normalize(samples).gain))")
        // Keep the last dictation (overwritten each time) – lets problems be reproduced exactly.
        let keep = samples
        Task.detached(priority: .utility) { try? AudioFiles.writePCM(keep, to: AppPaths.lastDictation) }
        Task { await process(samples, duration: duration, commandSelection: command) }
    }

    private var transcriptionOptions: TranscriptionOptions {
        TranscriptionOptions(language: LanguageOption.whisperCode(config.language),
                             prompt: TextPipeline.effectivePrompt(initialPrompt: config.initialPrompt, dictionary: config.dictionary),
                             vad: config.vadFilter)
    }

    /// Plain transcription for the workbench / voice inputs (GNOME IPC `transcribe`): no snippets,
    /// replacements or AI.
    func transcribeSnippet(_ samples: [Float]) async throws -> String {
        guard engine.isLoaded else { throw EngineError.notLoaded }
        guard samples.count > 1_600, rmsOf(samples) >= 0.002 else { return "" }
        return try await engine.transcribe(samples, options: transcriptionOptions)
    }

    private func process(_ samples: [Float], duration: Double, commandSelection: String?) async {
        // The app sits in the background while you dictate into another app; without this,
        // App Nap throttles it and transcription takes about twice as long.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                             reason: "Diktat transkribieren")
        defer {
            ProcessInfo.processInfo.endActivity(activity)
            if phase.isBusy { phase = .ready }
        }
        guard samples.count > 1_600 else {
            showFlash(.init(kind: .warning, title: "Kein Text erkannt", detail: "Die Aufnahme war leer."))
            return
        }
        let rms = rmsOf(samples)
        guard rms >= 0.002 else {
            showFlash(.init(kind: .warning, title: "Kein Text erkannt", detail: "Die Aufnahme war leer oder zu leise."))
            return
        }
        do {
            let started = Date()
            let raw = try await engine.transcribe(samples, options: transcriptionOptions)
            SpeakerService.shared.learnFromDictation(samples)
            log.info("Transkription: \(raw.count) Zeichen in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
            guard !raw.isEmpty else {
                showFlash(.init(kind: .warning, title: "Kein Text erkannt", detail: "Nichts verstanden."))
                return
            }

            // Command mode: the transcript is an instruction for the selected text.
            if let selection = commandSelection {
                phase = .refining
                let result = try await LLMClient.current.chat(Prompts.instructMessages(text: selection, instruction: raw),
                                                              temperature: 0.3, timeout: 180)
                await TextInserter.insert(result, mode: .paste, restoreClipboard: false)
                phase = .ready
                cue("Pop")
                showFlash(.init(kind: .success, title: "✓ Umgeschrieben", detail: raw))
                return
            }

            var text: String
            var mode = config.dictationMode
            if let snippet = TextPipeline.matchSnippet(config.snippets, text: raw) {
                text = snippet
                log.info("Schnipsel erkannt")
            } else {
                text = TextPipeline.applyReplacements(config.replacements, to: raw)
                if config.perAppEnabled, let appMode = TextPipeline.perAppMode(config.perAppModes, app: targetApp) {
                    mode = appMode
                }
                let wantsAI = mode == .email || mode == .chat || (mode == .standard && config.postprocess)
                if wantsAI {
                    phase = .refining
                    do {
                        let client = LLMClient.current
                        let cleaned = try await client.chat(Prompts.cleanupMessages(text, mode: mode, customPrompt: config.cleanupPrompt),
                                                            temperature: 0.1, timeout: 120)
                        if Prompts.isRefusal(cleaned) {
                            log.warn("KI hat verweigert/leer – Rohtext wird verwendet")
                        } else {
                            text = cleaned
                            log.info("KI-Feinschliff fertig (\(client.displayName), Modus \(mode.rawValue))")
                        }
                    } catch {
                        log.warn("KI fehlgeschlagen, verwende Rohtext: \(error.localizedDescription)")
                    }
                }
                if config.voiceCommands {
                    text = TextPipeline.applyVoiceCommands(text)
                    guard !text.isEmpty else {
                        showFlash(.init(kind: .info, title: "Nichts übrig", detail: "Nur Sprachbefehle erkannt."))
                        return
                    }
                }
            }

            var output = text
            if config.appendSpace { output += " " }
            let ownApp = targetApp?.bundleIdentifier == Bundle.main.bundleIdentifier
            let pasted = await TextInserter.insert(output, mode: ownApp ? .clipboard : config.pasteMode,
                                                   restoreClipboard: config.restoreClipboard)
            let entry = DictationEntry(date: .now, text: text, raw: raw == text ? nil : raw, duration: duration,
                                       appName: targetApp?.localizedName, mode: mode.rawValue)
            if config.saveHistory { history.add(entry) }
            lastEntry = entry
            phase = .ready
            cue("Pop")
            showFlash(.init(kind: .success, title: pasted ? "✓ Eingefügt" : "📋 In der Zwischenablage",
                            detail: pasted ? String(text.prefix(120)) : "Mit ⌘V einfügen"))
        } catch {
            log.error("Fehler: \(error.localizedDescription)")
            phase = .ready
            showFlash(.init(kind: .warning, title: "Fehler", detail: error.localizedDescription))
        }
    }

    private func push(level: Float) {
        guard phase == .recording else { return }
        levels.removeFirst()
        levels.append(level)
    }

    // MARK: Feedback

    func showFlash(_ value: Flash) {
        flash = value
        overlay?.show()
        flashTask?.cancel()
        flashTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(value.kind == .warning ? 6 : 2.5))
            guard let self, !Task.isCancelled else { return }
            self.flash = nil
            if !self.phase.isBusy && self.phase != .recording { self.overlay?.hide() }
        }
    }

    private func cue(_ name: String) {
        guard config.soundCue else { return }
        NSSound(named: NSSound.Name(name))?.play()
    }

    // MARK: Permissions & system

    func requestMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Task { @MainActor in
                DictationController.shared.micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                DictationController.shared.log.info("Mikrofon: \(granted ? "erlaubt" : "verweigert")")
            }
        }
    }

    func openMicrophoneSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log.error("Autostart: \(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func applyDockIcon() {
        NSApp.setActivationPolicy(config.showDockIcon ? .regular : .accessory)
    }

    // MARK: Ollama

    func refreshOllama() async {
        let client = OllamaClient(host: config.ollamaHost)
        ollamaRunning = await client.isRunning()
        ollamaModels = ollamaRunning ? ((try? await client.models()) ?? []) : []
    }

    func startOllama() {
        OllamaClient.startServer()
        Task {
            for _ in 0..<20 {
                try? await Task.sleep(for: .milliseconds(500))
                await refreshOllama()
                if ollamaRunning { log.info("Ollama läuft"); return }
            }
            log.warn("Ollama antwortet nicht")
        }
    }

    func pullOllamaModel(_ name: String) {
        guard ollamaPulls[name] == nil else { return }
        ollamaPulls[name] = 0
        log.info("Ollama: lade \(name) …")
        Task {
            do {
                try await OllamaClient(host: config.ollamaHost).pull(name) { fraction in
                    Task { @MainActor in
                        let s = DictationController.shared
                        if s.ollamaPulls[name] != nil { s.ollamaPulls[name] = max(s.ollamaPulls[name] ?? 0, fraction) }
                    }
                }
                log.info("Ollama: \(name) bereit")
            } catch {
                log.error("Ollama-Download fehlgeschlagen: \(error.localizedDescription)")
            }
            ollamaPulls[name] = nil
            await refreshOllama()
        }
    }

    func isOllamaModelInstalled(_ name: String) -> Bool {
        ollamaModels.contains { $0.name == name || $0.name == name + ":latest" }
    }
}

/// Push-button voice input used by the workbench, AI composers etc. (GNOME `VoiceInput`):
/// records the mic, transcribes with the dictation model, hands back plain text.
@Observable
final class VoiceInput {
    enum State: Equatable { case idle, listening, transcribing }
    private(set) var state: State = .idle
    private(set) var levels: [Float] = Array(repeating: 0, count: 40)
    @ObservationIgnored private let recorder = MicRecorder()

    func toggle(onText: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
        switch state {
        case .idle: start(onError: onError)
        case .listening: stop(onText: onText, onError: onError)
        case .transcribing: break
        }
    }

    private func start(onError: (String) -> Void) {
        let controller = DictationController.shared
        guard controller.micStatus == .authorized else { controller.requestMicrophone(); onError("Mikrofon nicht erlaubt"); return }
        recorder.onLevel = { [weak self] level in
            Task { @MainActor in
                guard let self, self.state == .listening else { return }
                self.levels.removeFirst()
                self.levels.append(level)
            }
        }
        do {
            let uid = controller.config.inputDeviceUID
            try recorder.start(deviceUID: uid.isEmpty ? nil : uid)
            state = .listening
        } catch {
            onError(error.localizedDescription)
        }
    }

    private func stop(onText: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
        let samples = recorder.stop()
        state = .transcribing
        levels = Array(repeating: 0, count: levels.count)
        Task {
            do {
                let text = try await DictationController.shared.transcribeSnippet(samples)
                state = .idle
                if text.isEmpty { onError("Nichts erkannt") } else { onText(text) }
            } catch {
                state = .idle
                onError(error.localizedDescription)
            }
        }
    }

    func cancel() {
        _ = recorder.stop()
        state = .idle
    }
}
