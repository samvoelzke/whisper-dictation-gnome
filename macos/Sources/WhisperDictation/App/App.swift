import AppKit
import SwiftUI

@main
struct WhisperDictationApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let controller = DictationController.shared
    private let appState = AppState.shared
    private let recorder = RecorderController.shared

    init() {
        // Test mode: WhisperDictation --transcribe <file> [--model <variant>] [--no-gain] [--no-timestamps]
        // Transcribes like a dictation, prints the text and exits (no UI, no hotkeys).
        let args = CommandLine.arguments
        if args.contains("--mcp") {
            // MCP server for the assistant (started by the Claude CLI): stdio JSON-RPC, no UI.
            Task { await AppMCPServer.run(); exit(0) }
            dispatchMain()
        }
        if let i = args.firstIndex(of: "--assistant"), i + 1 < args.count {
            // Test mode: ask the assistant once (with tools), print answer + changes.
            let question = args[i + 1]
            Task {
                do {
                    let e = try await AssistantService.answer(question, client: LLMClient.current, passages: 6)
                    print("ANTWORT:", e.a)
                    print("ÄNDERUNGEN:", e.changes ?? [], "UNDO:", e.undo ?? "-")
                } catch { print("Fehler:", error.localizedDescription) }
                exit(0)
            }
            dispatchMain()
        }
        if let i = args.firstIndex(of: "--assistant-undo"), i + 1 < args.count {
            do { try AssistantTools.undo(args[i + 1]); print("rückgängig gemacht") } catch { print("Fehler:", error.localizedDescription) }
            exit(0)
        }
        if let i = args.firstIndex(of: "--relabel"), i + 1 < args.count {
            // Re-apply speaker labels to a recording's transcript (prints, writes nothing).
            let base = args[i + 1]
            let raw = RecordingLibrary.transcript(base)
            let stripped = Transcript.compose(Transcript.parse(raw).map { var p = $0; p.speaker = nil; return p })
            let turns = SpeakerService.readFile(base)?.segments ?? []
            print(SpeakerService.relabel(stripped, turns: turns, segments: RecordingLibrary.segments(base)))
            exit(0)
        }
        if let i = args.firstIndex(of: "--transcribe"), i + 1 < args.count {
            let file = URL(filePath: args[i + 1])
            let model = args.firstIndex(of: "--model").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? ConfigStore.shared.config.model
            let cfg = ConfigStore.shared.config
            var options = TranscriptionOptions(language: LanguageOption.whisperCode(cfg.language),
                                               prompt: TextPipeline.effectivePrompt(initialPrompt: cfg.initialPrompt, dictionary: cfg.dictionary),
                                               vad: cfg.vadFilter)
            options.normalizeGain = !args.contains("--no-gain")
            options.timestamps = !args.contains("--no-timestamps")
            if args.contains("--no-prompt") { options.prompt = "" }
            if let l = args.firstIndex(of: "--language").flatMap({ $0 + 1 < args.count ? args[$0 + 1] : nil }) {
                options.language = l == "auto" ? nil : l
            }
            if args.contains("--no-vad") { options.vad = false }
            if args.contains("--words") { options.wordTimestamps = true }
            if let f = args.firstIndex(of: "--fallback").flatMap({ $0 + 1 < args.count ? Int(args[$0 + 1]) : nil }) { options.fallbackCount = f }
            let repeats = args.firstIndex(of: "--repeat").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 1
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                do {
                    let engine = WhisperEngine()
                    let compute = args.firstIndex(of: "--compute").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "ane"
                    if !WhisperModel.isDownloaded(model) {
                        print("[Lade \(model) herunter …]")
                        try await WhisperEngine.download(model) { _ in }
                    }
                    let loadStart = Date()
                    try await engine.load(variant: model, compute: compute)
                    print("[Rechenwerk \(compute) · geladen in \(String(format: "%.1f", Date().timeIntervalSince(loadStart))) s]")
                    let samples = try await AudioFiles.samples(of: file)
                    var options = options
                    if args.contains("--detect") {
                        let t = Date()
                        let detected = try await engine.detectLanguage(samples)
                        options.language = detected
                        print("[Erkannte Sprache: \(detected ?? "gemischt/unklar") · \(String(format: "%.2f", Date().timeIntervalSince(t))) s]")
                    }
                    for run in 1...max(1, repeats) {
                        let started = Date()
                        let text = try await engine.transcribe(samples, options: options)
                        print("[Lauf \(run) · \(model) · Prompt \(options.prompt.isEmpty ? "aus" : "an") · Zeitstempel \(options.timestamps ? "an" : "aus") · VAD \(options.vad ? "an" : "aus") · Wörter \(options.wordTimestamps ? "an" : "aus") · Fallback \(options.fallbackCount) · \(String(format: "%.2f", Date().timeIntervalSince(started))) s für \(String(format: "%.1f", Double(samples.count) / 16000)) s Audio]")
                        if run == repeats { print(text) }
                    }
                } catch {
                    print("Fehler: \(error.localizedDescription)")
                }
                done.signal()
            }
            done.wait()
            exit(0)
        }
    }

    var body: some Scene {
        Window("Whisper Dictation", id: "main") {
            RootView()
                .environment(controller)
                .environment(appState)
                .environment(recorder)
                .tint(Theme.accent)
                .frame(minWidth: 860, minHeight: 580)
        }
        .defaultSize(width: 1120, height: 780)
        .windowToolbarStyle(.unified)
        .commands { AppCommands(appState: appState, controller: controller) }

        Settings {
            SettingsView()
                .environment(controller)
                .environment(appState)
                .environment(recorder)
                .tint(Theme.accent)
        }

        MenuBarExtra {
            MenuBarView().environment(controller).environment(appState).environment(recorder)
        } label: {
            MenuBarLabel(controller: controller)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = DictationController.shared
        controller.overlay = OverlayPanel(controller: controller)
        controller.applyDockIcon()
        controller.bootstrap()
        RecorderController.shared.bootstrap()
        HubService.shared.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// "Öffnen mit" / drop on the Dock icon: import audio and video files as recordings.
    func application(_ application: NSApplication, open urls: [URL]) {
        // whisperhub://pair?... – pairing link from the NAS
        if let link = urls.first(where: { $0.scheme == "whisperhub" }) {
            Task {
                do {
                    try await HubService.shared.pair(link: link.absoluteString)
                    RecorderController.shared.say("Mit dem Heimserver gekoppelt ✓")
                } catch {
                    RecorderController.shared.say("Kopplung fehlgeschlagen: \(error.localizedDescription)")
                }
            }
            return
        }
        let media = urls.filter { $0.isFileURL }
        guard !media.isEmpty else { return }
        AppState.shared.select(.recordings)
        RecorderController.shared.importFiles(media)
    }
}

/// UI-wide state shared between views (navigation, the workbench draft).
@Observable
final class AppState {
    static let shared = AppState()
    var selection: SidebarItem = .dictate
    /// Navigation stack of the recordings page (recording bases).
    var recordingPath: [String] = []
    /// Seek request for the open recording (seconds), consumed by the detail page.
    var pendingSeek: Double?
    var sidebarVisible = true
    var workbenchText = ""
    /// Text as Whisper produced it – compared against edits to learn corrections.
    var workbenchOriginal = ""
    var workbenchRecordRequest = 0
    var historySearchFocus = 0

    func select(_ item: SidebarItem) {
        if item != selection { recordingPath = [] }
        selection = item
    }

    /// Open a recording's detail page, optionally playing from `seconds`.
    func openRecording(_ base: String, at seconds: Double? = nil) {
        if !selection.isRecordingsPage { selection = .recordings }
        recordingPath = [base]
        if let seconds {
            pendingSeek = seconds
        }
    }
}

struct AppCommands: Commands {
    let appState: AppState
    let controller: DictationController
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("In der Werkbank diktieren") {
                appState.selection = .dictate
                appState.workbenchRecordRequest += 1
            }
            .keyboardShortcut("r", modifiers: .command)
            Button("Überall diktieren (wie Doppeltipp)") { controller.toggle() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Button(RecorderController.shared.isRecording ? "Aufnahme beenden" : "Neue Aufnahme") {
                appState.select(.recordings)
                RecorderController.shared.toggleRecording()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
        }
        CommandGroup(after: .sidebar) {
            ForEach(Array(SidebarItem.main.enumerated()), id: \.offset) { index, item in
                Button(item.title) { appState.select(item) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
        }
        CommandGroup(after: .textEditing) {
            Button("Verlauf durchsuchen") {
                appState.selection = .history
                appState.historySearchFocus += 1
            }
            .keyboardShortcut("f", modifiers: [.command, .option])
        }
    }
}

struct MenuBarLabel: View {
    let controller: DictationController
    var body: some View {
        switch controller.phase {
        case .recording: Image(systemName: "record.circle.fill")
        case .transcribing, .refining: Image(systemName: "ellipsis.circle")
        case .downloading, .loading, .starting: Image(systemName: "arrow.down.circle")
        case .failed: Image(systemName: "exclamationmark.circle")
        case .ready: Image(systemName: controller.isListening ? "waveform" : "waveform.slash")
        }
    }
}
