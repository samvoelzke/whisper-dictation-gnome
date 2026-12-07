import Foundation
import WhisperKit

/// Whisper model catalog (CoreML builds of the GNOME model lineup).
nonisolated struct WhisperModel: Identifiable, Hashable, Sendable {
    let variant: String
    let name: String
    let detail: String
    let size: String
    let quality: Int
    let speed: Int
    let englishOnly: Bool
    var recommended: Bool = false

    var id: String { variant }

    static let defaultVariant = "openai_whisper-large-v3-v20240930_turbo"

    static let catalog: [WhisperModel] = [
        .init(variant: "openai_whisper-large-v3-v20240930_turbo", name: "Turbo",
              detail: "Beste Standardwahl: stark und schnell, auch für DE/EN gemischt.",
              size: "1,6 GB", quality: 5, speed: 5, englishOnly: false, recommended: true),
        .init(variant: "openai_whisper-large-v3-v20240930_turbo_632MB", name: "Turbo kompakt",
              detail: "Quantisiert – fast gleiche Qualität, ein Drittel Speicher.",
              size: "632 MB", quality: 4, speed: 5, englishOnly: false),
        .init(variant: "openai_whisper-large-v3", name: "Large v3",
              detail: "Höchste Genauigkeit – ideal für Aufnahmen, braucht viel Speicher.",
              size: "3,1 GB", quality: 5, speed: 2, englishOnly: false),
        .init(variant: "openai_whisper-large-v3_947MB", name: "Large v3 kompakt",
              detail: "Large v3 quantisiert – sehr genau, deutlich leichter. Standard für Aufnahmen.",
              size: "947 MB", quality: 5, speed: 3, englishOnly: false),
        .init(variant: "openai_whisper-medium", name: "Medium",
              detail: "Deutlich genauer als Small, aber merklich schwerer.",
              size: "1,5 GB", quality: 4, speed: 3, englishOnly: false),
        .init(variant: "openai_whisper-small", name: "Small",
              detail: "Guter Mittelweg für ältere Macs.",
              size: "483 MB", quality: 3, speed: 4, englishOnly: false),
        .init(variant: "openai_whisper-base", name: "Base",
              detail: "Sehr leicht. Reicht für Zeitstempel-Abgleich.",
              size: "145 MB", quality: 2, speed: 5, englishOnly: false),
        .init(variant: "openai_whisper-tiny", name: "Tiny",
              detail: "Extrem schnell, geringste Genauigkeit.",
              size: "75 MB", quality: 1, speed: 5, englishOnly: false),
        .init(variant: "openai_whisper-large-v2", name: "Large v2",
              detail: "Älteres großes Modell – meist nur für Vergleiche.",
              size: "3,1 GB", quality: 4, speed: 2, englishOnly: false),
        .init(variant: "distil-whisper_distil-large-v3", name: "Distil Large v3",
              detail: "Nur Englisch: sehr schnell bei hoher Qualität.",
              size: "1,5 GB", quality: 4, speed: 5, englishOnly: true),
        .init(variant: "openai_whisper-small.en", name: "Small.en",
              detail: "Nur Englisch, guter Kompromiss.",
              size: "483 MB", quality: 3, speed: 4, englishOnly: true),
        .init(variant: "openai_whisper-base.en", name: "Base.en",
              detail: "Nur Englisch, kompakt.",
              size: "145 MB", quality: 2, speed: 5, englishOnly: true),
    ]

    static func named(_ variant: String) -> WhisperModel {
        catalog.first { $0.variant == variant }
            ?? .init(variant: variant, name: variant, detail: "", size: "–", quality: 3, speed: 3, englishOnly: false)
    }

    static var repoFolder: URL {
        AppPaths.models.appending(path: "models/argmaxinc/whisperkit-coreml", directoryHint: .isDirectory)
    }

    static func folder(for variant: String) -> URL {
        repoFolder.appending(path: variant, directoryHint: .isDirectory)
    }

    static func isDownloaded(_ variant: String) -> Bool {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: folder(for: variant).path) else { return false }
        return items.contains { $0.hasPrefix("AudioEncoder") } && items.contains { $0.hasPrefix("TextDecoder") }
    }
}

nonisolated struct WordTime: Codable, Hashable, Sendable {
    var start: Double
    var end: Double
    var word: String
}

/// One Whisper segment with absolute times (GNOME: one line of `<base>.segments.jsonl`).
nonisolated struct TranscriptSegment: Codable, Hashable, Sendable {
    var start: Double
    var end: Double
    var text: String
    var words: [WordTime]?
}

nonisolated struct TranscriptionOptions: Sendable {
    var language: String?
    var prompt: String = ""
    var vad = true
    var wordTimestamps = false
    /// Timestamp mode: Whisper's normal long-form decoding – drops less text in longer clips.
    var timestamps = true
    /// Raise quiet recordings (speech from across the room, a TV) before decoding.
    var normalizeGain = true
    /// Extra decoding attempts at higher temperature when a result looks unreliable.
    var fallbackCount = 2
}

/// Level normalisation for quiet input: scales so the loud parts sit around −20 dBFS (max +28 dB),
/// with a soft limiter so peaks never clip.
nonisolated enum AudioGain {
    static func normalize(_ samples: [Float]) -> (samples: [Float], gain: Float) {
        let frame = 1600  // 100 ms
        guard samples.count >= frame else { return (samples, 1) }
        var energies: [Float] = []
        energies.reserveCapacity(samples.count / frame)
        var i = 0
        while i + frame <= samples.count {
            var sum: Float = 0
            for j in i..<(i + frame) { sum += samples[j] * samples[j] }
            energies.append((sum / Float(frame)).squareRoot())
            i += frame
        }
        // Loudness of the speech = 90th percentile frame RMS (ignores pauses).
        let sorted = energies.sorted()
        let loud = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))]
        guard loud > 1e-5 else { return (samples, 1) }
        let gain = min(25, max(1, 0.1 / loud))
        guard gain > 1.2 else { return (samples, 1) }
        return (samples.map { tanhf($0 * gain * 0.95) / 0.95 * 0.95 }, gain)
    }

    /// Share of 100 ms frames that carry sound well above the quietest part (rough speech/sound share).
    static func speechShare(_ samples: [Float]) -> Double {
        let frame = 1600
        guard samples.count >= frame * 10 else { return 0 }
        var energies: [Float] = []
        var i = 0
        while i + frame <= samples.count {
            var sum: Float = 0
            for j in i..<(i + frame) { sum += samples[j] * samples[j] }
            energies.append((sum / Float(frame)).squareRoot())
            i += frame
        }
        let floor = max(energies.sorted()[energies.count / 10], 1e-4)
        return Double(energies.filter { $0 > floor * 4 && $0 > 0.003 }.count) / Double(energies.count)
    }
}

enum EngineError: LocalizedError {
    case notLoaded
    var errorDescription: String? { "Das Whisper-Modell ist noch nicht geladen." }
}

/// Owns one WhisperKit pipeline. Calls are serialized through `queue`, hence @unchecked Sendable.
nonisolated final class WhisperEngine: @unchecked Sendable {
    private var kit: WhisperKit?
    private(set) var loadedVariant: String?
    private let queue = SerialQueue()

    var isLoaded: Bool { kit != nil }

    static func download(_ variant: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await WhisperKit.download(variant: variant, downloadBase: AppPaths.models,
                                          progressCallback: { p in progress(p.fractionCompleted) })
    }

    /// Where the networks run: "ane" (Neural Engine, default), "gpu", "encgpu" (encoder on GPU),
    /// "decgpu" (decoder on GPU).
    func load(variant: String, compute: String = "ane") async throws {
        try await queue.run {
            self.kit = nil
            self.loadedVariant = nil
            var computeOptions: ModelComputeOptions?
            switch compute {
            case "gpu": computeOptions = ModelComputeOptions(audioEncoderCompute: .cpuAndGPU, textDecoderCompute: .cpuAndGPU)
            case "encgpu": computeOptions = ModelComputeOptions(audioEncoderCompute: .cpuAndGPU, textDecoderCompute: .cpuAndNeuralEngine)
            case "decgpu": computeOptions = ModelComputeOptions(audioEncoderCompute: .cpuAndNeuralEngine, textDecoderCompute: .cpuAndGPU)
            default: computeOptions = nil
            }
            let config = WhisperKitConfig(
                model: variant,
                downloadBase: AppPaths.models,
                modelFolder: WhisperModel.folder(for: variant).path,
                tokenizerFolder: AppPaths.models,
                computeOptions: computeOptions,
                verbose: false,
                logLevel: .error,
                prewarm: true,
                load: true,
                download: false
            )
            self.kit = try await WhisperKit(config)
            self.loadedVariant = variant
        }
    }

    func unload() async {
        await queue.run {
            self.kit = nil
            self.loadedVariant = nil
        }
    }

    /// Plain text transcription for dictation.
    func transcribe(_ samples: [Float], options: TranscriptionOptions) async throws -> String {
        let input = options.normalizeGain ? AudioGain.normalize(samples).samples : samples
        let segments = try await transcribeSegments(input, offset: 0, options: options)
        return segments.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Segments with absolute times (offset added) – used by the long-form recorder.
    func transcribeSegments(_ samples: [Float], offset: Double, options: TranscriptionOptions) async throws -> [TranscriptSegment] {
        try await queue.run {
            guard let kit = self.kit else { throw EngineError.notLoaded }
            var promptTokens: [Int]?
            let prompt = options.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !prompt.isEmpty, let tokenizer = kit.tokenizer {
                let limit = tokenizer.specialTokens.specialTokenBegin
                promptTokens = Array(tokenizer.encode(text: " " + prompt).filter { $0 < limit }.suffix(200))
            }
            let decode = DecodingOptions(
                task: .transcribe,
                language: options.language,
                temperature: 0,
                temperatureFallbackCount: options.fallbackCount,
                usePrefillPrompt: true,
                detectLanguage: options.language == nil,
                skipSpecialTokens: true,
                withoutTimestamps: !(options.timestamps || options.wordTimestamps),
                wordTimestamps: options.wordTimestamps,
                promptTokens: promptTokens,
                chunkingStrategy: options.vad ? .vad : ChunkingStrategy.none
            )
            let results = try await kit.transcribe(audioArray: samples, decodeOptions: decode)
            var out: [TranscriptSegment] = []
            for result in results {
                for seg in result.segments {
                    let text = Self.clean(seg.text)
                    guard !text.isEmpty else { continue }
                    let words = seg.words?.map {
                        WordTime(start: Double($0.start) + offset, end: Double($0.end) + offset,
                                   word: $0.word)
                    }
                    out.append(TranscriptSegment(start: Double(seg.start) + offset, end: Double(seg.end) + offset,
                                                 text: text, words: words))
                }
            }
            return out
        }
    }

    /// Language of a stretch of audio, judged on up to three 30-second windows spread across it.
    /// Returns nil when the windows disagree (mixed-language video) or the model is unsure – the caller
    /// then lets Whisper decide per window. Never returns a language the audio isn't in, so Whisper
    /// transcribes instead of translating.
    func detectLanguage(_ samples: [Float]) async throws -> String? {
        try await queue.run {
            guard let kit = self.kit else { throw EngineError.notLoaded }
            let window = 480_000  // 30 s at 16 kHz
            let count = samples.count
            guard count >= 48_000 else { return nil }
            var starts = [0]
            if count > window * 2 { starts.append(count / 2 - window / 2) }
            if count > window * 3 { starts.append(count - window) }
            var votes: [String] = []
            for start in starts {
                let slice = Array(samples[start..<min(count, start + window)])
                guard AudioGain.speechShare(slice) > 0.15 else { continue }
                let result = try await kit.detectLangauge(audioArray: slice)
                let confidence = exp(result.langProbs[result.language] ?? -10)
                guard confidence >= 0.6 else { return nil }
                votes.append(result.language)
            }
            guard let first = votes.first, votes.allSatisfy({ $0 == first }) else { return nil }
            return first
        }
    }

    /// Whisper's well-known hallucinations from subtitle credits in its training data.
    private static let creditPatterns = [
        "(?i)untertitel(ung)? (im auftrag |von |des |der |by )[^.!?]*[.!?]?",
        "(?i)subtitles by[^.!?]*[.!?]?",
        "(?i)amara\\.org[^.!?]*[.!?]?",
        "(?i)copyright[^.!?]*(wdr|zdf|ard|swr|ndr|br)[^.!?]*[.!?]?",
        "Корректор[^.!?\\n]*",
        "Редактор субтитров[^.!?\\n]*",
        "(?i)sous-titrage[^.!?]*[.!?]?",
    ]

    static func clean(_ text: String) -> String {
        var text = text
        for pattern in creditPatterns {
            text = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return text.replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\[(BLANK_AUDIO|MUSIK|Musik|Music|MUSIC|Applaus)\\]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Runs async operations strictly one after another.
nonisolated final class SerialQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var tail: Task<Void, Never>?

    func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let task: Task<T, Error> = lock.withLock {
            let previous = tail
            let task = Task { () async throws -> T in
                await previous?.value
                return try await operation()
            }
            tail = Task { _ = try? await task.value }
            return task
        }
        return try await task.value
    }

    func run(_ operation: @escaping @Sendable () async -> Void) async {
        _ = try? await run { () async throws -> Bool in await operation(); return true }
    }
}
