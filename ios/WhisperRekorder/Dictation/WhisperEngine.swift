import CoreML
import Foundation
import Observation
import WhisperKit

/// On-device Whisper (WhisperKit, Neural Engine) for the keyboard's dictation. Plain Whisper –
/// no AI post-processing. Models live in Application Support (no iCloud backup).
@Observable
final class WhisperEngine {
    static let shared = WhisperEngine()

    enum Choice: String, CaseIterable, Identifiable {
        case auto, turbo, small
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto: "Automatisch"
            case .turbo: "Large v3 Turbo"
            case .small: "Small"
            }
        }
    }

    enum State: Equatable {
        case notDownloaded, downloading(Double), loading, ready, failed(String)
    }

    static let turbo = "openai_whisper-large-v3-v20240930_turbo"
    static let small = "openai_whisper-small"
    static let defaultPrompt = "Diktat auf Deutsch, teils mit englischen Fachbegriffen wie Pull Request, Deployment, Bug, Backend, Repository, Meeting."

    var choice: Choice {
        didSet { UserDefaults.standard.set(choice.rawValue, forKey: "whisperModel"); Task { await unload(); refreshState() } }
    }
    var initialPrompt: String {
        didSet { UserDefaults.standard.set(initialPrompt, forKey: "whisperPrompt") }
    }
    var dictionary: [String] {
        didSet { UserDefaults.standard.set(dictionary, forKey: "whisperTerms") }
    }
    private(set) var state: State = .notDownloaded
    private(set) var lastDuration: Double?

    private let worker = WhisperWorker()

    /// Devices with less than 6 GB RAM get Small; everything else Turbo.
    static var recommended: String {
        ProcessInfo.processInfo.physicalMemory >= 6 * 1_073_741_824 ? turbo : small
    }

    var variant: String {
        switch choice {
        case .auto: Self.recommended
        case .turbo: Self.turbo
        case .small: Self.small
        }
    }

    var variantTitle: String { variant == Self.turbo ? "Large v3 Turbo (~1,6 GB)" : "Small (~480 MB)" }

    nonisolated static var downloadBase: URL {
        let url = URL.applicationSupportDirectory.appending(path: "WhisperRekorder/Models", directoryHint: .isDirectory)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            var u = url
            var v = URLResourceValues(); v.isExcludedFromBackup = true
            try? u.setResourceValues(v)
        }
        return url
    }

    nonisolated static func folder(_ variant: String) -> URL {
        downloadBase.appending(path: "models/argmaxinc/whisperkit-coreml/\(variant)", directoryHint: .isDirectory)
    }

    var isDownloaded: Bool {
        let f = Self.folder(variant)
        return FileManager.default.fileExists(atPath: f.appending(path: "AudioEncoder.mlmodelc").path)
    }

    private init() {
        choice = Choice(rawValue: UserDefaults.standard.string(forKey: "whisperModel") ?? "") ?? .auto
        initialPrompt = UserDefaults.standard.string(forKey: "whisperPrompt") ?? Self.defaultPrompt
        dictionary = UserDefaults.standard.stringArray(forKey: "whisperTerms") ?? []
        refreshState()
    }

    func refreshState() {
        if case .downloading = state { return }
        if state == .loading { return }
        state = isDownloaded ? .ready : .notDownloaded
    }

    /// Prompt like the Mac (`TextPipeline.effectivePrompt`).
    var effectivePrompt: String {
        let terms = dictionary.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var prompt = initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !terms.isEmpty { prompt += (prompt.isEmpty ? "" : " ") + "Begriffe: " + terms.joined(separator: ", ") + "." }
        return prompt
    }

    func download() async {
        guard !isDownloaded else { state = .ready; return }
        state = .downloading(0)
        let variant = self.variant
        do {
            _ = try await WhisperKit.download(variant: variant, downloadBase: Self.downloadBase, useBackgroundSession: false) { progress in
                let f = progress.fractionCompleted
                Task { @MainActor in
                    if case .downloading = WhisperEngine.shared.state { WhisperEngine.shared.state = .downloading(f) }
                }
            }
            state = .ready
        } catch {
            state = .failed("Download fehlgeschlagen: \(error.localizedDescription)")
        }
    }

    func unload() async { await worker.unload() }

    /// Loads the model (once) so the first dictation is fast.
    func prepare() async throws {
        guard isDownloaded else { throw EngineError.notDownloaded }
        if await worker.loadedVariant == variant { return }
        state = .loading
        do {
            try await worker.load(variant: variant, folder: Self.folder(variant), downloadBase: Self.downloadBase)
            state = .ready
        } catch {
            state = .failed("Modell konnte nicht geladen werden: \(error.localizedDescription)")
            throw error
        }
    }

    /// 16 kHz mono samples → text (German).
    func transcribe(_ samples: [Float]) async throws -> String {
        try await prepare()
        let start = Date()
        let text = try await worker.transcribe(samples, prompt: effectivePrompt)
        lastDuration = Date().timeIntervalSince(start)
        return text
    }

    func transcribeFile(_ url: URL) async throws -> String {
        let samples = try AudioProcessor.loadAudioAsFloatArray(fromPath: url.path)
        return try await transcribe(samples)
    }

    enum EngineError: LocalizedError {
        case notDownloaded
        var errorDescription: String? {
            "Das Sprachmodell ist noch nicht geladen. Öffne Whisper Rekorder › Einstellungen › Diktat & Tastatur."
        }
    }
}

/// Owns the (non-Sendable) WhisperKit instance off the main thread.
actor WhisperWorker {
    private var kit: WhisperKit?
    private(set) var loadedVariant: String?

    func unload() {
        kit = nil
        loadedVariant = nil
    }

    func load(variant: String, folder: URL, downloadBase: URL) async throws {
        kit = nil
        let compute = ModelComputeOptions(melCompute: .cpuAndGPU, audioEncoderCompute: .cpuAndNeuralEngine,
                                          textDecoderCompute: .cpuAndNeuralEngine)
        let config = WhisperKitConfig(model: variant, downloadBase: downloadBase, modelFolder: folder.path,
                                      computeOptions: compute, verbose: false, logLevel: .error,
                                      prewarm: false, load: true, download: false)
        kit = try await WhisperKit(config)
        loadedVariant = variant
    }

    func transcribe(_ samples: [Float], prompt: String) async throws -> String {
        guard let kit else { throw WhisperEngine.EngineError.notDownloaded }
        var promptTokens: [Int]?
        if !prompt.isEmpty, let tokenizer = kit.tokenizer {
            let limit = tokenizer.specialTokens.specialTokenBegin
            promptTokens = Array(tokenizer.encode(text: " " + prompt).filter { $0 < limit }.suffix(200))
        }
        let options = DecodingOptions(task: .transcribe, language: "de", temperature: 0, temperatureFallbackCount: 3,
                                      usePrefillPrompt: true, detectLanguage: false, skipSpecialTokens: true,
                                      withoutTimestamps: true, promptTokens: promptTokens)
        let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
        return results.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
