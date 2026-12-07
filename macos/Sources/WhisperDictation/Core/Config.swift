import AppKit
import Observation

// MARK: - Option enums (mirroring the GNOME config keys)

nonisolated enum HotkeyMode: String, Codable, CaseIterable, Sendable {
    case doubleTap = "double_tap"
    case pushToTalk = "push_to_talk"

    var title: String { self == .doubleTap ? "Doppel-Tipp" : "Push-to-Talk" }
}

nonisolated enum PasteMode: String, Codable, CaseIterable, Sendable {
    case paste, type, clipboard

    var title: String {
        switch self {
        case .paste: "Einfügen (⌘V)"
        case .type: "Eintippen"
        case .clipboard: "Nur Zwischenablage"
        }
    }
}

nonisolated enum DictationMode: String, Codable, CaseIterable, Sendable {
    case standard, email, chat, raw

    var title: String {
        switch self {
        case .standard: "Standard"
        case .email: "E-Mail — formell"
        case .chat: "Chat — locker"
        case .raw: "Roh — ohne KI"
        }
    }

    var symbol: String {
        switch self {
        case .standard: "text.alignleft"
        case .email: "envelope"
        case .chat: "bubble.left.and.bubble.right"
        case .raw: "chevron.left.forwardslash.chevron.right"
        }
    }
}

nonisolated enum LLMProviderKind: String, Codable, CaseIterable, Sendable {
    case ollama, claude, apple

    var title: String {
        switch self {
        case .ollama: "Lokal (Ollama)"
        case .claude: "Claude (Abo)"
        case .apple: "Apple Intelligence"
        }
    }
}

nonisolated enum VisualizerStyle: String, Codable, CaseIterable, Sendable {
    case waves, bars, off
    var title: String {
        switch self {
        case .waves: "Wellen"
        case .bars: "Balken"
        case .off: "Aus"
        }
    }
}

nonisolated enum RecorderSource: String, Codable, CaseIterable, Sendable {
    case both, system, mic

    var title: String {
        switch self {
        case .both: "Mikrofon + Systemton"
        case .system: "Nur Systemton"
        case .mic: "Nur Mikrofon"
        }
    }

    var short: String {
        switch self {
        case .both: "Mic + System"
        case .system: "System"
        case .mic: "Mic"
        }
    }

    var symbol: String {
        switch self {
        case .both: "person.wave.2"
        case .system: "speaker.wave.2"
        case .mic: "mic"
        }
    }
}

nonisolated struct Pair: Codable, Hashable, Sendable, Identifiable {
    var key: String
    var value: String
    var id: String { key + "\u{1}" + value }
}

nonisolated struct NotePreset: Codable, Hashable, Sendable, Identifiable {
    var label: String
    var focus: String
    var id: String { label }
}

// MARK: - Config

/// The complete app configuration. Persisted as JSON (like GNOME's config.json); missing keys
/// fall back to the defaults below, so new options never break an existing file.
nonisolated struct AppConfig: Codable, Equatable, Sendable {
    // Diktat – Erkennung
    var model = WhisperModel.defaultVariant
    var language = "de"
    var vadFilter = true
    var voiceCommands = false
    // Diktat – Eingabe
    var hotkeyMode: HotkeyMode = .doubleTap
    var hotkey = HotkeySpec.rightCommand
    var doubleTapWindowMs = 400
    var pasteMode: PasteMode = .paste
    var maxRecordSeconds = 180
    var soundCue = true
    var restoreClipboard = true
    var saveHistory = true
    var appendSpace = false
    // Audio
    var inputDeviceUID = ""
    var visualizer: VisualizerStyle = .waves
    var showOverlay = true
    var showDockIcon = true
    // KI & Kontext
    var llmProvider: LLMProviderKind = .ollama
    var claudeModel = "sonnet"
    var ollamaModel = "qwen2.5:7b"
    var ollamaHost = "http://localhost:11434"
    var ollamaKeepAlive = "10m"
    var ollamaThinking = false
    var cleanupPrompt = ""
    var postprocess = false
    var dictationMode: DictationMode = .standard
    var perAppEnabled = false
    var perAppModes: [Pair] = AppConfig.defaultPerAppModes
    var learnCorrections = true
    var llmToggleKey: HotkeySpec? = nil
    var commandKey: HotkeySpec? = nil
    var initialPrompt = "Diktat auf Deutsch, teils mit englischen Fachbegriffen wie Pull Request, Deployment, Bug, Backend, Repository, Meeting."
    // Wörterbuch
    var dictionary: [String] = []
    var replacements: [Pair] = []
    var snippets: [Pair] = []
    // Rekorder
    var recorderSource: RecorderSource = .both
    var recorderMicUID = ""
    var recorderModel = WhisperModel.defaultVariant
    var recorderLanguage = "auto"
    var recorderChunkSeconds = 300
    var recorderBitrate = 32
    var recorderAutoProcess = true
    var recorderAutoTitle = true
    var recorderAutoFolder = true
    var recorderAutoChapters = true
    var recorderAutoSpeakers = true
    var recorderAutoNote = true
    var recorderAutoTasks = true
    var recorderFolders: [String] = []
    var obsidianVault = ""
    var notePresets: [NotePreset] = []
    // Sprechererkennung
    var speakerEnabled = false
    var speakerAutolearn = true
    // Gedächtnis
    var memoryEnabled = true
    var memoryEmbeddings = true
    var memoryEmbedModel = "bge-m3"
    var memoryPassages = 10
    // Heimserver (Whisper Hub auf dem NAS)
    var hubEnabled = false
    var hubHost = ""
    var hubPort = 8765
    var hubFingerprint = ""
    var hubDeviceName = ""
    var hubSync = true
    var hubWorker = true
    // Assistent: Werkzeuge (MCP)
    var assistantTools = true
    var assistantExternalMCP = true
    // Über dich (für die KI-Prompts)
    var userName = ""
    var userAbout = ""

    static let defaultPerAppModes: [Pair] = [
        .init(key: "terminal", value: "raw"), .init(key: "iterm", value: "raw"),
        .init(key: "ghostty", value: "raw"), .init(key: "warp", value: "raw"),
        .init(key: "xcode", value: "raw"), .init(key: "vscode", value: "raw"),
        .init(key: "jetbrains", value: "raw"), .init(key: "cursor", value: "raw"),
        .init(key: "com.apple.mail", value: "email"), .init(key: "outlook", value: "email"),
        .init(key: "spark", value: "email"), .init(key: "thunderbird", value: "email"),
        .init(key: "mobilesms", value: "chat"), .init(key: "whatsapp", value: "chat"),
        .init(key: "signal", value: "chat"), .init(key: "telegram", value: "chat"),
        .init(key: "discord", value: "chat"), .init(key: "slack", value: "chat"),
        .init(key: "teams", value: "chat"),
    ]
}

/// Observable owner of the config. Every change is written to disk (debounced) – settings apply
/// immediately, like the GNOME preferences dialog. No save button.
@Observable
final class ConfigStore {
    static let shared = ConfigStore()

    var config: AppConfig {
        didSet { if config != oldValue { Persona.update(config); scheduleSave() } }
    }

    @ObservationIgnored private var saveTask: Task<Void, Never>?

    private init() {
        config = Self.load()
        Persona.update(config)
    }

    private static func load() -> AppConfig {
        let url = AppPaths.configFile
        guard let data = try? Data(contentsOf: url) else { return AppConfig() }
        // Merge stored keys over the encoded defaults so missing keys get default values.
        do {
            let defaults = try JSONEncoder().encode(AppConfig())
            var base = try JSONSerialization.jsonObject(with: defaults) as? [String: Any] ?? [:]
            let stored = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            base.merge(stored) { _, new in new }
            let merged = try JSONSerialization.data(withJSONObject: base)
            return try JSONDecoder().decode(AppConfig.self, from: merged)
        } catch {
            try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("broken"))
            return AppConfig()
        }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let snapshot = config
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            await Task.detached(priority: .utility) {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let data = try? encoder.encode(snapshot) {
                    try? data.write(to: AppPaths.configFile, options: .atomic)
                }
            }.value
        }
    }
}

// MARK: - Languages

nonisolated struct LanguageOption: Identifiable, Hashable, Sendable {
    let code: String
    let name: String
    let flag: String
    var id: String { code }

    static let all: [LanguageOption] = [
        .init(code: "auto", name: "Automatisch erkennen", flag: "🌐"),
        .init(code: "de", name: "Deutsch", flag: "🇩🇪"),
        .init(code: "en", name: "Englisch", flag: "🇬🇧"),
        .init(code: "fr", name: "Französisch", flag: "🇫🇷"),
        .init(code: "es", name: "Spanisch", flag: "🇪🇸"),
        .init(code: "it", name: "Italienisch", flag: "🇮🇹"),
        .init(code: "nl", name: "Niederländisch", flag: "🇳🇱"),
        .init(code: "pt", name: "Portugiesisch", flag: "🇵🇹"),
        .init(code: "pl", name: "Polnisch", flag: "🇵🇱"),
        .init(code: "tr", name: "Türkisch", flag: "🇹🇷"),
        .init(code: "uk", name: "Ukrainisch", flag: "🇺🇦"),
        .init(code: "ru", name: "Russisch", flag: "🇷🇺"),
        .init(code: "sv", name: "Schwedisch", flag: "🇸🇪"),
        .init(code: "ja", name: "Japanisch", flag: "🇯🇵"),
        .init(code: "zh", name: "Chinesisch", flag: "🇨🇳"),
    ]

    static func named(_ code: String) -> LanguageOption {
        all.first { $0.code == code } ?? .init(code: code, name: code.uppercased(), flag: "🏳️")
    }

    /// Whisper language code or nil for auto-detect ("" / "auto").
    static func whisperCode(_ code: String) -> String? {
        let c = code.trimmingCharacters(in: .whitespaces).lowercased()
        return (c.isEmpty || c == "auto") ? nil : c
    }
}


/// Who the AI works for – replaces the GNOME version's hard-coded "Sam" in every prompt.
nonisolated enum Persona {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _name = "Ich"
    nonisolated(unsafe) private static var _about = ""

    static func update(_ config: AppConfig) {
        let fallback = NSFullUserName().split(separator: " ").first.map(String.init) ?? ""
        let name = config.userName.trimmingCharacters(in: .whitespaces).isEmpty ? fallback : config.userName.trimmingCharacters(in: .whitespaces)
        lock.lock(); defer { lock.unlock() }
        _name = name.isEmpty ? "der Nutzer" : name
        _about = config.userAbout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var name: String { lock.lock(); defer { lock.unlock() }; return _name }

    /// German genitive: "Sams", but "Max'" for names ending in s/x/z.
    static var genitive: String {
        let n = name
        return n.hasSuffix("s") || n.hasSuffix("x") || n.hasSuffix("z") || n.hasSuffix("ß") ? n + "'" : n + "s"
    }

    /// Optional self-description, ending with a space when set.
    static var about: String {
        lock.lock(); defer { lock.unlock() }
        guard !_about.isEmpty else { return "" }
        return _about.hasSuffix(".") ? _about + " " : _about + ". "
    }
}
