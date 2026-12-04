import FluidAudio
import Foundation
import Observation

// Who speaks when (GNOME speaker.py + recorder.py diarize/rename/mark-me/reassign).
// Models: FluidAudio's pyannote segmentation + WeSpeaker embeddings (CoreML, on device).

nonisolated struct SpeakerTurn: Codable, Hashable, Sendable {
    var start: Double
    var end: Double
    var label: String
}

nonisolated struct SpeakersFile: Codable, Sendable {
    var segments: [SpeakerTurn] = []
    var voices: [String: [Double]] = [:]
    var model: String = SpeakerService.modelKey
}

nonisolated struct VoiceEntry: Codable, Sendable {
    var vector: [Double]
    var count: Int
    var prototypes: [[Double]] = []
}

enum SpeakerError: LocalizedError {
    case modelsMissing, audioMissing, audioTooShort, noSpeakers, noVoiceData, modelMismatch, badName, notFound
    var errorDescription: String? {
        switch self {
        case .modelsMissing: "Sprecher-Modelle fehlen (Einstellungen → aktivieren)."
        case .audioMissing: "Keine Audiodatei vorhanden."
        case .audioTooShort: "Aufnahme zu kurz."
        case .noSpeakers: "Keine Sprecher erkannt."
        case .noVoiceData: "Keine Stimmdaten — einmal „Sprecher neu erkennen“ ausführen."
        case .modelMismatch: "Mit anderem Stimm-Modell erkannt — einmal „Sprecher neu erkennen“."
        case .badName: "Name bitte ohne Doppelpunkt, max. 20 Zeichen."
        case .notFound: "Sprecher nicht gefunden."
        }
    }
}

/// Owns the CoreML models; all calls are serialized.
nonisolated final class SpeakerEngine: @unchecked Sendable {
    private var manager: DiarizerManager?
    private let queue = SerialQueue()

    static var modelsDir: URL { AppPaths.models.appending(path: "speaker-models/diarizer", directoryHint: .isDirectory) }

    static var modelsPresent: Bool {
        let dir = modelsDir.deletingLastPathComponent()
        guard let e = FileManager.default.enumerator(atPath: dir.path) else { return false }
        let names = e.compactMap { $0 as? String }
        return names.contains { $0.hasSuffix(ModelNames.Diarizer.segmentationFile) } && names.contains { $0.hasSuffix(ModelNames.Diarizer.embeddingFile) }
    }

    func load() async throws {
        try await queue.run {
            guard self.manager == nil else { return }
            let models = try await DiarizerModels.downloadIfNeeded(to: Self.modelsDir)
            let manager = DiarizerManager(config: DiarizerConfig(minSpeechDuration: 0.3, minSilenceGap: 0.5))
            manager.initialize(models: models)
            self.manager = manager
        }
    }

    func unload() async { await queue.run { self.manager = nil } }

    /// Speech regions (start, end) of a block; speaker ids are discarded.
    func speechRegions(_ samples: [Float], offset: Double) async throws -> [(Double, Double)] {
        try await queue.run {
            guard let manager = self.manager else { throw SpeakerError.modelsMissing }
            let result = try manager.performCompleteDiarization(samples, sampleRate: 16_000, atTime: offset)
            return result.segments.map { (Double($0.startTimeSeconds), Double($0.endTimeSeconds)) }
        }
    }

    /// Unit embedding of ≥ 1 s of audio, or nil.
    func embed(_ samples: ArraySlice<Float>) async throws -> [Double]? {
        guard samples.count >= 16_000 else { return nil }
        let clip = Array(samples)
        return try await queue.run {
            guard let manager = self.manager else { throw SpeakerError.modelsMissing }
            let e = try manager.extractSpeakerEmbedding(from: clip)
            return SpeakerMath.unit(e.map(Double.init))
        }
    }
}

@Observable
final class SpeakerService {
    static let shared = SpeakerService()
    nonisolated static let modelKey = "wespeaker"

    private(set) var downloading = false
    private(set) var modelsReady = SpeakerEngine.modelsPresent
    @ObservationIgnored let engine = SpeakerEngine()
    private let log = LogStore.shared

    private init() {}

    // MARK: Profile & registry

    nonisolated static var profileURL: URL { AppPaths.voices.appending(path: "voice-profile-\(modelKey).json") }
    nonisolated static var registryURL: URL { AppPaths.voices.appending(path: "named-voices-\(modelKey).json") }

    nonisolated static func loadProfile() -> VoiceEntry? {
        guard let data = try? Data(contentsOf: profileURL) else { return nil }
        return try? JSONDecoder().decode(VoiceEntry.self, from: data)
    }

    nonisolated static func saveProfile(_ p: VoiceEntry?) {
        guard let p else { try? FileManager.default.removeItem(at: profileURL); return }
        if let data = try? JSONEncoder().encode(p) { try? data.write(to: profileURL, options: .atomic) }
    }

    nonisolated static func loadRegistry() -> [String: VoiceEntry] {
        guard let data = try? Data(contentsOf: registryURL) else { return [:] }
        return (try? JSONDecoder().decode([String: VoiceEntry].self, from: data)) ?? [:]
    }

    nonisolated static func saveRegistry(_ r: [String: VoiceEntry]) {
        if let data = try? JSONEncoder().encode(r) { try? data.write(to: registryURL, options: .atomic) }
    }

    nonisolated static func profileRefs() -> [[Double]] {
        guard let p = loadProfile() else { return [] }
        return [p.vector] + p.prototypes
    }

    /// Running mean into the user's profile ("Ich").
    @discardableResult
    nonisolated static func enroll(_ v: [Double], prototype: Bool) -> Int {
        guard let u = SpeakerMath.unit(v) else { return loadProfile()?.count ?? 0 }
        var p = loadProfile() ?? VoiceEntry(vector: u.map { _ in 0 }, count: 0)
        let merged = zip(p.vector, u).map { ($0 * Double(p.count) + $1) / Double(p.count + 1) }
        p.vector = SpeakerMath.unit(merged) ?? u
        p.count += 1
        if prototype { p.prototypes = Array((p.prototypes + [u]).suffix(12)) }
        saveProfile(p)
        return p.count
    }

    nonisolated static func saveNamedVoice(_ name: String, _ v: [Double]) {
        var r = loadRegistry()
        var e = r[name] ?? VoiceEntry(vector: v.map { _ in 0 }, count: 0)
        let merged = zip(e.vector, v).map { ($0 * Double(e.count) + $1) / Double(e.count + 1) }
        e.vector = SpeakerMath.unit(merged) ?? v
        e.count += 1
        if let u = SpeakerMath.unit(v) { e.prototypes = Array((e.prototypes + [u]).suffix(12)) }
        r[name] = e
        saveRegistry(r)
    }

    func forgetVoice(_ name: String) {
        var r = Self.loadRegistry()
        r[name] = nil
        Self.saveRegistry(r)
    }

    func resetProfile() { Self.saveProfile(nil) }

    // MARK: Models

    func ensureModels() async throws {
        if !modelsReady { downloading = true }
        defer { downloading = false }
        try await engine.load()
        modelsReady = true
    }

    /// Dictation clips ≥ 2 s teach the voice profile (background).
    func learnFromDictation(_ samples: [Float]) {
        let cfg = ConfigStore.shared.config
        guard cfg.speakerEnabled, cfg.speakerAutolearn, samples.count >= 32_000, modelsReady else { return }
        Task.detached(priority: .background) { [engine] in
            try? await engine.load()
            if let v = try? await engine.embed(samples[...]) { Self.enroll(v, prototype: false) }
        }
    }

    // MARK: Files

    nonisolated static func readFile(_ base: String) -> SpeakersFile? {
        guard let data = try? Data(contentsOf: RecordingLibrary.url(base, "speakers.json")) else { return nil }
        if let f = try? JSONDecoder().decode(SpeakersFile.self, from: data) { return f }
        if let legacy = try? JSONDecoder().decode([SpeakerTurn].self, from: data) { return SpeakersFile(segments: legacy, voices: [:], model: "campplus") }
        return nil
    }

    nonisolated static func writeFile(_ base: String, _ file: SpeakersFile) {
        if let data = try? JSONEncoder().encode(file) { try? data.write(to: RecordingLibrary.url(base, "speakers.json"), options: .atomic) }
    }

    /// Talk time per label, longest first.
    nonisolated static func talkTime(_ base: String) -> [(String, Double)] {
        guard let f = readFile(base) else { return [] }
        var t: [String: Double] = [:]
        for s in f.segments { t[s.label, default: 0] += s.end - s.start }
        return t.sorted { $0.value > $1.value }.map { ($0.key, $0.value) }
    }

    // MARK: Diarize

    func diarize(_ base: String, speakers k: Int = 0) async throws {
        guard let audio = RecordingLibrary.audioURL(base) else { throw SpeakerError.audioMissing }
        try await ensureModels()
        let engine = self.engine
        let result: (Int, Bool) = try await Task.detached(priority: .utility) {
            try await Self.runDiarization(base, audio: audio, k: k, engine: engine)
        }.value
        log.info("Sprecher erkannt (\(base)): \(result.0)\(result.1 ? " inkl. dir" : "")")
        RecordingLibrary.shared.reload()
    }

    nonisolated private static func runDiarization(_ base: String, audio: URL, k: Int, engine: SpeakerEngine) async throws -> (Int, Bool) {
        // 1.+2. Block by block (600 s) so even 6-hour recordings stay small in memory:
        // speech regions, then ~3 s pieces embedded and averaged per region.
        let total = await AudioFiles.duration(of: audio)
        guard total >= 1 else { throw SpeakerError.audioTooShort }
        var regions: [(Double, Double)] = []
        var vectors: [[Double]?] = []
        var blockStart = 0.0
        while blockStart < total {
            let blockEnd = min(total, blockStart + 600)
            let samples = try await AudioFiles.samples(of: audio, from: blockStart, to: blockEnd)
            guard samples.count >= 16_000 else { break }
            let found = try await engine.speechRegions(samples, offset: blockStart).sorted { $0.0 < $1.0 }
            for (s, e) in found {
                regions.append((s, e))
                let length = e - s
                guard length >= 1.0 else { vectors.append(nil); continue }
                let n = max(1, Int((length / 3.0).rounded()))
                let step = length / Double(n)
                var acc: [Double]?
                var used = 0
                for p in 0..<n {
                    let a = max(0, Int((s - blockStart + Double(p) * step) * 16_000))
                    let b = min(samples.count, Int((s - blockStart + Double(p + 1) * step) * 16_000))
                    guard a < b, let v = try await engine.embed(samples[a..<b]) else { continue }
                    acc = acc.map { zip($0, v).map(+) } ?? v
                    used += 1
                }
                vectors.append(used > 0 ? acc.flatMap(SpeakerMath.unit) : nil)
            }
            blockStart = blockEnd
        }
        guard !regions.isEmpty else { throw SpeakerError.noSpeakers }

        // 3. Clustering of embedded segments.
        let embeddedIdx = vectors.indices.filter { vectors[$0] != nil }
        guard !embeddedIdx.isEmpty else { throw SpeakerError.noSpeakers }
        let x = embeddedIdx.map { vectors[$0]! }
        let w = embeddedIdx.map { regions[$0].1 - regions[$0].0 }
        let (embLabels, centroids) = SpeakerMath.cluster(x, weights: w, k: min(12, max(0, k)))
        var labels = [Int](repeating: -1, count: regions.count)
        for (pos, idx) in embeddedIdx.enumerated() { labels[idx] = embLabels[pos] }
        for i in regions.indices where labels[i] < 0 {
            let (s, e) = regions[i]
            let nearest = embeddedIdx.min { a, b in
                max(0, regions[a].0 - e, s - regions[a].1) < max(0, regions[b].0 - e, s - regions[b].1)
            }!
            labels[i] = labels[nearest]
        }
        var remap: [Int: Int] = [:]
        labels = labels.map { l in if let r = remap[l] { return r }; let r = remap.count; remap[l] = r; return r }
        var cents: [Int: [Double]] = [:]
        for (old, new) in remap { cents[new] = centroids[old] }

        // 4.–6. Names.
        let me = SpeakerMath.pickMe(cents, refs: profileRefs())
        var registry: [String: [[Double]]] = [:]
        for (name, e) in loadRegistry() { registry[name] = [e.vector] + e.prototypes }
        let named = SpeakerMath.matchNames(cents.filter { $0.key != me }, registry: registry)
        var counter = me != nil ? 1 : 0
        var names: [Int: String] = [:]
        for id in cents.keys.sorted() {
            if id == me { names[id] = "Ich" }
            else if let n = named[id] { names[id] = n }
            else { counter += 1; names[id] = "Sprecher \(counter)" }
        }
        for id in Set(labels) where names[id] == nil { counter += 1; names[id] = "Sprecher \(counter)" }

        // 7. Turns.
        var turns: [SpeakerTurn] = []
        for (i, (s, e)) in regions.enumerated() {
            let label = names[labels[i]] ?? "Sprecher"
            if var last = turns.last, last.label == label, s - last.end <= 1.0 {
                last.end = max(last.end, e); turns[turns.count - 1] = last
            } else {
                turns.append(SpeakerTurn(start: (s * 100).rounded() / 100, end: (e * 100).rounded() / 100, label: label))
            }
        }
        guard !turns.isEmpty else { throw SpeakerError.noSpeakers }
        var voices: [String: [Double]] = [:]
        for (id, c) in cents { if let n = names[id] { voices[n] = c } }
        writeFile(base, SpeakersFile(segments: turns, voices: voices, model: modelKey))

        // 8. Relabel transcript.
        let transcript = RecordingLibrary.transcript(base)
        if !transcript.isEmpty {
            RecordingLibrary.writeTranscript(base, relabel(transcript, turns: turns, segments: RecordingLibrary.segments(base)))
        }
        return (Set(turns.map(\.label)).count, me != nil)
    }

    // MARK: Relabel (word level when possible)

    nonisolated static func overlapLabel(_ turns: [SpeakerTurn], _ a: Double, _ b: Double, maxGap: Double) -> String {
        var totals: [(String, Double)] = []
        for t in turns {
            let o = min(b, t.end) - max(a, t.start)
            guard o > 0 else { continue }
            if let i = totals.firstIndex(where: { $0.0 == t.label }) { totals[i].1 += o } else { totals.append((t.label, o)) }
        }
        if let best = totals.reduce(nil, { (r: (String, Double)?, x) in r == nil || x.1 > r!.1 ? x : r }) { return best.0 }
        var bestLabel = "", bestDist = Double.infinity
        for t in turns {
            let d = max(0, t.start - b, a - t.end)
            if d <= bestDist { bestDist = d; bestLabel = t.label }
        }
        return bestDist <= maxGap ? bestLabel : ""
    }

    nonisolated static func relabel(_ transcript: String, turns: [SpeakerTurn], segments: [TranscriptSegment]) -> String {
        let paragraphs = Transcript.parse(transcript)
        let transcriptWords = paragraphs.flatMap { $0.body.split(whereSeparator: \.isWhitespace).map(String.init) }
        let segmentWords = segments.map { $0.text.trimmingCharacters(in: .whitespaces) }.joined(separator: " ").split(whereSeparator: \.isWhitespace).map(String.init)

        func norm(_ words: [String]) -> [String] {
            words.map { $0.lowercased().filter { $0.isLetter || $0.isNumber } }.filter { !$0.isEmpty }
        }
        if !segments.isEmpty && norm(transcriptWords) == norm(segmentWords) {
            // Word level, snapped to sentences: every word gets the speaker whose turn overlaps it,
            // then each sentence goes to the speaker who says most of it. Speaker changes therefore
            // only happen at sentence boundaries – never mid-sentence.
            struct W { var start: Double; var end: Double; var label: String; var text: String }
            var words: [W] = []
            for (index, seg) in segments.enumerated() {
                if var ws = seg.words, !ws.isEmpty {
                    // WhisperKit sometimes collapses all word times of a segment onto its start.
                    // Spread such words by length over the time until the next segment.
                    let collapsed = ws.filter { $0.end - $0.start < 0.01 }.count
                    if collapsed * 2 > ws.count {
                        let spanEnd = max(seg.end, index + 1 < segments.count ? segments[index + 1].start : seg.end, seg.start + 0.3 * Double(ws.count))
                        let total = Double(ws.reduce(0) { $0 + max(1, $1.word.count) })
                        var t = seg.start
                        for k in ws.indices {
                            let d = (spanEnd - seg.start) * Double(max(1, ws[k].word.count)) / total
                            ws[k].start = t; ws[k].end = t + d; t += d
                        }
                    }
                    for w in ws { words.append(W(start: w.start, end: w.end, label: overlapLabel(turns, w.start, w.end, maxGap: 1.0), text: w.word)) }
                } else {
                    words.append(W(start: seg.start, end: seg.end, label: overlapLabel(turns, seg.start, seg.end, maxGap: 2.0), text: " " + seg.text))
                }
            }
            struct Sentence { var start: Double; var end: Double; var label: String; var text: String }
            var sentences: [Sentence] = []
            var current: [W] = []
            var prevLabel = ""
            func closeSentence() {
                guard !current.isEmpty else { return }
                var weight: [String: Double] = [:]
                for w in current where !w.label.isEmpty { weight[w.label, default: 0] += max(0.05, w.end - w.start) }
                let label = weight.max { $0.value < $1.value }?.key ?? prevLabel
                prevLabel = label
                let text = current.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { sentences.append(Sentence(start: current[0].start, end: current[current.count - 1].end, label: label, text: text)) }
                current = []
            }
            for w in words {
                current.append(w)
                let t = w.text.trimmingCharacters(in: CharacterSet(charactersIn: " \"'“”„«»)"))
                if t.hasSuffix(".") || t.hasSuffix("?") || t.hasSuffix("!") || t.hasSuffix("…") { closeSentence() }
            }
            closeSentence()
            // The first sentences before any detected turn take the first known speaker.
            if let firstLabel = sentences.first(where: { !$0.label.isEmpty })?.label {
                for i in sentences.indices where sentences[i].label.isEmpty { sentences[i].label = firstLabel } 
            }
            var out: [String] = []
            var cur: [String] = [], curLabel = "", paraStart = 0.0, prevEnd = 0.0
            func flush() {
                guard !cur.isEmpty else { return }
                out.append("[\(Transcript.stamp(paraStart))] \(curLabel.isEmpty ? "" : curLabel + ": ")\(cur.joined(separator: " "))")
                cur = []
            }
            for s in sentences {
                if !cur.isEmpty && (s.label != curLabel || s.start - prevEnd > 2.0 || s.end - paraStart > 45.0) { flush() }
                if cur.isEmpty { paraStart = s.start; curLabel = s.label }
                cur.append(s.text)
                prevEnd = s.end
            }
            flush()
            return out.joined(separator: "\n\n") + "\n"
        }
        // Paragraph level.
        let lastEnd = turns.map(\.end).max() ?? 0
        var result: [String] = []
        for (i, p) in paragraphs.enumerated() {
            guard let stamp = p.stamp, let start = p.seconds else {
                result.append(Transcript.rawParagraphs(transcript)[i]); continue
            }
            let nextStart = paragraphs[(i + 1)...].first { $0.seconds != nil }?.seconds
            let end = nextStart ?? max(start + 45, lastEnd)
            let label = overlapLabel(turns, start, end, maxGap: 2.0)
            result.append("[\(stamp)] \(label.isEmpty ? "" : label + ": ")\(p.body)")
        }
        return result.joined(separator: "\n\n") + "\n"
    }

    // MARK: Edits

    nonisolated static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 20 && !name.contains(":") && !name.contains("\n")
    }

    nonisolated static func renameInRecording(_ base: String, from old: String, to new: String) -> Bool {
        var changed = false
        if var f = readFile(base) {
            for i in f.segments.indices where f.segments[i].label == old { f.segments[i].label = new; changed = true }
            if let v = f.voices.removeValue(forKey: old) { f.voices[new] = v }
            writeFile(base, f)
        }
        let text = RecordingLibrary.transcript(base)
        let pattern = #"(?m)^(\[\d+:\d{2}(?::\d{2})?\]\s+)"# + NSRegularExpression.escapedPattern(for: old) + ":"
        let replaced = text.replacingOccurrences(of: pattern, with: "$1" + NSRegularExpression.escapedTemplate(for: new) + ":", options: .regularExpression)
        if replaced != text { RecordingLibrary.writeTranscript(base, replaced); changed = true }
        return changed
    }

    /// "Benennen": rename here, remember the voice, name the same voice in other recordings.
    func rename(_ base: String, from old: String, to new: String) throws -> (voiceSaved: Bool, also: [String]) {
        let name = new.trimmingCharacters(in: .whitespaces)
        guard Self.validName(name), name != "Ich" else { throw SpeakerError.badName }
        guard Self.renameInRecording(base, from: old, to: name) else { throw SpeakerError.notFound }
        var saved = false
        var also: [String] = []
        if let f = Self.readFile(base), f.model == Self.modelKey, let v = f.voices[name] {
            Self.saveNamedVoice(name, v)
            saved = true
            var registry: [String: [[Double]]] = [:]
            for (n, e) in Self.loadRegistry() { registry[n] = [e.vector] + e.prototypes }
            for rec in RecordingLibrary.shared.recordings where rec.base != base {
                guard let other = Self.readFile(rec.base), other.model == Self.modelKey,
                      !other.segments.contains(where: { $0.label == name }) else { continue }
                let candidates = other.voices.filter { $0.key.hasPrefix("Sprecher ") }
                var ids: [Int: String] = [:], cents: [Int: [Double]] = [:]
                for (i, (label, v)) in candidates.enumerated() { ids[i] = label; cents[i] = v }
                for (id, matched) in SpeakerMath.matchNames(cents, registry: registry) where matched == name {
                    if let label = ids[id], Self.renameInRecording(rec.base, from: label, to: name) { also.append(rec.base) }
                }
            }
        }
        RecordingLibrary.shared.reload()
        return (saved, also)
    }

    /// "Das bin ich": learn the voice into the profile, label becomes "Ich".
    func markMe(_ base: String, label: String) throws -> Int {
        guard let f = Self.readFile(base), let v = f.voices[label] else { throw SpeakerError.noVoiceData }
        guard f.model == Self.modelKey else { throw SpeakerError.modelMismatch }
        let count = Self.enroll(v, prototype: true)
        if label != "Ich" {
            let used = Set(f.segments.map(\.label))
            if used.contains("Ich") {
                var n = 2
                while used.contains("Sprecher \(n)") { n += 1 }
                _ = Self.renameInRecording(base, from: "Ich", to: "Sprecher \(n)")
            }
            _ = Self.renameInRecording(base, from: label, to: "Ich")
        }
        RecordingLibrary.shared.reload()
        return count
    }

    /// One paragraph → another speaker.
    func reassign(_ base: String, stamp: String, to new: String) throws -> Int {
        let name = new.trimmingCharacters(in: .whitespaces)
        guard Self.validName(name) else { throw SpeakerError.badName }
        guard let start = Transcript.seconds(stamp) else { throw SpeakerError.notFound }
        var paragraphs = Transcript.parse(RecordingLibrary.transcript(base))
        guard let i = paragraphs.firstIndex(where: { $0.stamp == stamp }) else { throw SpeakerError.notFound }
        paragraphs[i].speaker = name
        let end = paragraphs[(i + 1)...].first { $0.seconds != nil }?.seconds ?? .infinity
        RecordingLibrary.writeTranscript(base, Transcript.compose(paragraphs))
        var moved = 0
        if var f = Self.readFile(base) {
            for k in f.segments.indices {
                let mid = (f.segments[k].start + f.segments[k].end) / 2
                if mid >= start && mid < end { f.segments[k].label = name; moved += 1 }
            }
            Self.writeFile(base, f)
        }
        RecordingLibrary.shared.reload()
        return moved
    }
}
