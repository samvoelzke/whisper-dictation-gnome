import AppKit
import AVFoundation
import IOKit.pwr_mgt
import Observation
import UserNotifications

/// Live state of one running long recording.
struct ActiveRecording: Equatable {
    var base: String
    var title: String
    var source: RecorderSource
    var started: Date
}

/// Progress of one background job on a recording (transcription or AI step).
struct RecordingJob: Equatable {
    enum Kind: Equatable { case transcribe, summarize, chapters, organize, speakers, tasks }
    var kind: Kind
    var phase: String = "queued"        // queued, loading, running, speakers, title, chapters, note, tasks, memory
    var secondsDone: Double = 0
    var duration: Double = 0
    var chunkSeconds: Double = 300
    var started = Date()
    var checkpointSeconds: Double = 0
    var checkpointAt = Date()

    /// Smoothed percentage between chunk checkpoints (GNOME A4.4).
    func percent(now: Date = .now) -> Int? {
        guard duration > 0 else { return nil }
        if phase == "done" { return 100 }
        let elapsedToCheckpoint = checkpointAt.timeIntervalSince(started)
        let rate = checkpointSeconds > 0 && elapsedToCheckpoint > 0 ? checkpointSeconds / elapsedToCheckpoint : chunkSeconds / 12
        let estimate = min(checkpointSeconds + rate * now.timeIntervalSince(checkpointAt), checkpointSeconds + chunkSeconds, duration)
        return max(1, min(99, Int(estimate / duration * 100)))
    }

    var label: String {
        switch kind {
        case .summarize: return "Fasse zusammen …"
        case .chapters: return "Erkenne Kapitel …"
        case .organize: return "Ordne ein: Art, Titel, Ordner …"
        case .speakers: return "Erkenne Sprecher …"
        case .tasks: return "Suche Aufgaben …"
        case .transcribe: break
        }
        switch phase {
        case "queued": return "Wartet auf Transkription …"
        case "loading": return "Lädt Modell …"
        case "title": return "Ordne ein: Art, Titel, Ordner …"
        case "speakers": return "Erkenne Sprecher …"
        case "chapters": return "Erkenne Kapitel …"
        case "note": return "Erstelle Notiz …"
        case "tasks": return "Suche Aufgaben …"
        case "memory": return "Ins Gedächtnis aufnehmen …"
        default:
            guard let pct = percent() else { return "Transkribiere …" }
            let elapsed = Date().timeIntervalSince(started)
            let eta = pct > 2 ? " · noch ~\(formatClock(elapsed / Double(pct) * 100 - elapsed))" : ""
            return "Transkribiere … \(pct) %\(eta)"
        }
    }
}

@Observable
final class RecorderController {
    static let shared = RecorderController()

    let library = RecordingLibrary.shared
    var config: AppConfig { ConfigStore.shared.config }

    private(set) var active: ActiveRecording?
    private(set) var paused = false
    private(set) var elapsed: Double = 0
    private(set) var fileSize: Int64 = 0
    private(set) var micLevels: [Float] = Array(repeating: 0, count: 120)
    private(set) var systemLevels: [Float] = Array(repeating: 0, count: 120)
    private(set) var jobs: [String: RecordingJob] = [:]
    private(set) var asking: Set<String> = []
    /// Latest user-facing message; views show it as a toast.
    var notice: Toast?

    @ObservationIgnored private var recorder: LongRecorder?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var sleepAssertion: IOPMAssertionID = 0
    @ObservationIgnored private var renameTask: Task<Void, Never>?
    @ObservationIgnored private var queue: [(base: String, restart: Bool)] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored let engine = WhisperEngine()
    private let log = LogStore.shared

    private init() {}

    func bootstrap() {
        recoverUnfinished()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        // Learn new material in the background shortly after launch (GNOME: 8 s after start).
        Task {
            try? await Task.sleep(for: .seconds(8))
            await Memory.shared.syncAndLearn(nil)
        }
    }

    func say(_ text: String) { notice = Toast(text: text) }

    // MARK: Recording

    var isRecording: Bool { active != nil }

    func toggleRecording(title: String = "") {
        if isRecording { stopRecording() } else { startRecording(title: title) }
    }

    func startRecording(title: String = "", source: RecorderSource? = nil) {
        guard active == nil else { return }
        let source = source ?? config.recorderSource
        let title = title.trimmingCharacters(in: .whitespaces).isEmpty ? "Aufnahme" : title
        let base = RecordingLibrary.makeBase(title: title)
        let audioURL = RecordingLibrary.url(base, "caf")
        let recorder = LongRecorder()
        recorder.onLevels = { [weak self] mic, sys in
            Task { @MainActor in self?.pushLevels(mic: mic, system: sys) }
        }
        do {
            let micUID = config.recorderMicUID.isEmpty ? (config.inputDeviceUID.isEmpty ? nil : config.inputDeviceUID) : config.recorderMicUID
            try recorder.start(to: audioURL, source: source, micUID: micUID)
        } catch {
            say("Aufnahme-Fehler: \(error.localizedDescription)")
            log.error("Aufnahme-Fehler: \(error.localizedDescription)")
            return
        }
        var meta = RecordingMeta(title: title, source: source.rawValue, created: RecordingLibrary.nowISO(), audio: "\(base).caf")
        if title != "Aufnahme" { meta.titleSource = "user" }
        RecordingLibrary.writeMeta(base, meta)
        self.recorder = recorder
        active = ActiveRecording(base: base, title: title, source: source, started: .now)
        paused = false
        elapsed = 0
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn), "Langaufnahme läuft" as CFString, &sleepAssertion)
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, let rec = self.recorder, let active = self.active else { return }
                self.elapsed = rec.seconds
                self.fileSize = AppPaths.fileSize(RecordingLibrary.url(active.base, "caf"))
            }
        }
        library.reload()
        log.info("Aufnahme gestartet: \(base) (\(source.rawValue))")
    }

    func togglePause() {
        guard let recorder else { return }
        paused.toggle()
        recorder.setPaused(paused)
        if paused {
            micLevels = Array(repeating: 0, count: micLevels.count)
            systemLevels = Array(repeating: 0, count: systemLevels.count)
        }
    }

    func stopRecording() {
        guard let recorder, let active else { return }
        ticker?.cancel()
        let seconds = recorder.stop()
        self.recorder = nil
        self.active = nil
        paused = false
        if sleepAssertion != 0 { IOPMAssertionRelease(sleepAssertion); sleepAssertion = 0 }
        micLevels = Array(repeating: 0, count: micLevels.count)
        systemLevels = Array(repeating: 0, count: systemLevels.count)
        say("Aufnahme gespeichert (\(formatClock(seconds)))")
        log.info("Aufnahme beendet: \(active.base), \(formatClock(seconds))")
        let base = active.base
        Task {
            await finalizeAudio(base)
            if config.recorderAutoProcess { transcribe(base) }
            HubService.shared.syncSoon()
        }
    }

    /// Live rename while recording (debounced 800 ms).
    func renameActive(_ title: String) {
        guard var active else { return }
        active.title = title
        self.active = active
        renameTask?.cancel()
        let base = active.base
        renameTask = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            library.rename(base, title: title)
        }
    }

    private func pushLevels(mic: Float, system: Float) {
        guard active != nil, !paused else { return }
        micLevels.removeFirst(); micLevels.append(mic)
        systemLevels.removeFirst(); systemLevels.append(system)
    }

    /// CAF (written live) → compressed M4A; duration into meta.
    private func finalizeAudio(_ base: String) async {
        let caf = RecordingLibrary.url(base, "caf")
        let m4a = RecordingLibrary.url(base, "m4a")
        let bitrate = config.recorderBitrate
        do {
            try await Task.detached(priority: .utility) {
                try await AudioFiles.compress(caf, to: m4a, bitrateKbps: bitrate)
            }.value
            let duration = await AudioFiles.duration(of: m4a)
            guard duration > 0 else { throw CaptureError.file("leere Datei") }
            if var meta = RecordingLibrary.readMeta(base) {
                meta.audio = "\(base).m4a"
                meta.durationSeconds = (duration * 10).rounded() / 10
                RecordingLibrary.writeMeta(base, meta)
            }
            try? FileManager.default.removeItem(at: caf)
        } catch {
            // Keep the CAF – it is a valid recording on its own.
            let duration = await AudioFiles.duration(of: caf)
            if var meta = RecordingLibrary.readMeta(base) {
                meta.durationSeconds = (duration * 10).rounded() / 10
                RecordingLibrary.writeMeta(base, meta)
            }
            log.warn("Komprimieren fehlgeschlagen (\(base)): \(error.localizedDescription)")
        }
        library.reload()
    }

    /// After a crash: recordings whose audio is still the live CAF get finalized.
    private func recoverUnfinished() {
        for rec in library.recordings where rec.meta.audio.hasSuffix(".caf") && rec.base != active?.base {
            log.info("Stelle unterbrochene Aufnahme fertig: \(rec.base)")
            Task { await finalizeAudio(rec.base) }
        }
        // Transcriptions that were interrupted mid-way resume automatically.
        for rec in library.recordings where !rec.transcribed && rec.progressStatus != nil && rec.progressStatus != "done" && rec.hasAudio {
            transcribe(rec.base)
        }
    }

    // MARK: Import

    func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        say("Importiere \(urls.count) Datei(en) …")
        Task {
            var imported: [String] = []
            for url in urls {
                do { imported.append(try await importFile(url)) } catch {
                    say("Import fehlgeschlagen: \(error.localizedDescription)")
                    log.error("Import fehlgeschlagen (\(url.lastPathComponent)): \(error.localizedDescription)")
                }
            }
            library.reload()
            if imported.count == 1 { transcribe(imported[0]) }
            else if imported.count > 1 {
                say("\(imported.count) importiert — Transkription pro Aufnahme starten")
            }
        }
    }

    private func importFile(_ url: URL) async throws -> String {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let stem = String(url.deletingPathExtension().lastPathComponent.prefix(80))
        let base = RecordingLibrary.makeBase(title: "Import")
        let target = RecordingLibrary.url(base, "m4a")
        let bitrate = config.recorderBitrate
        // Decode to 16 kHz mono and encode as AAC – handles audio and video containers alike.
        try await Task.detached(priority: .utility) {
            // Streamed: decode → 16 kHz PCM file → AAC, never the whole file in memory.
            let tmp = RecordingLibrary.url(base, "caf")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let frames = try await AudioFiles.transcodeToPCM(url, to: tmp)
            guard frames > 1600 else { throw CaptureError.file("Keine verwertbare Tonspur") }
            try await AudioFiles.compress(tmp, to: target, bitrateKbps: bitrate)
        }.value
        var meta = RecordingMeta(title: stem.isEmpty ? "Import" : stem, source: "import",
                                 created: RecordingLibrary.nowISO(), audio: "\(base).m4a")
        meta.importedFrom = url.path
        meta.durationSeconds = ((await AudioFiles.duration(of: target)) * 10).rounded() / 10
        RecordingLibrary.writeMeta(base, meta)
        return base
    }

    // MARK: Transcription queue (one Whisper run at a time)

    func isBusy(_ base: String) -> Bool { jobs[base] != nil }

    func transcribe(_ base: String, restart: Bool = false) {
        guard jobs[base]?.kind != .transcribe else { return }
        guard RecordingLibrary.audioURL(base) != nil else { say("Keine Audiodatei vorhanden."); return }
        jobs[base] = RecordingJob(kind: .transcribe)
        queue.append((base, restart))
        let model = WhisperModel.named(config.recorderModel).name
        say(restart ? "Transkribiere neu mit \(model) …" : "Transkribiere mit \(model) …")
        if worker == nil {
            worker = Task { await runQueue() }
        }
    }

    private func runQueue() async {
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                             reason: "Aufnahmen transkribieren")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        while !queue.isEmpty {
            let item = queue.removeFirst()
            await runTranscription(item.base, restart: item.restart)
        }
        worker = nil
        await engine.unload()
    }

    private func ensureEngine() async throws {
        let variant = config.recorderModel
        if engine.loadedVariant == variant { return }
        if !WhisperModel.isDownloaded(variant) {
            log.info("Lade Aufnahme-Modell \(WhisperModel.named(variant).name) herunter …")
            try await DictationController.shared.download(variant)
        }
        try await engine.load(variant: variant)
    }

    private func updateJob(_ base: String, _ change: (inout RecordingJob) -> Void) {
        guard var job = jobs[base] else { return }
        change(&job)
        jobs[base] = job
    }

    private func runTranscription(_ base: String, restart: Bool) async {
        guard let audio = RecordingLibrary.audioURL(base) else { jobs[base] = nil; return }
        let cfg = config
        if restart {
            try? FileManager.default.removeItem(at: RecordingLibrary.url(base, "txt"))
            try? FileManager.default.removeItem(at: RecordingLibrary.url(base, "segments.jsonl"))
            try? FileManager.default.removeItem(at: RecordingLibrary.url(base, "progress.json"))
        }
        var progress = RecordingLibrary.readProgress(base) ?? TranscribeProgress()
        if restart || progress.status == "done" && !FileManager.default.fileExists(atPath: RecordingLibrary.url(base, "txt").path) {
            progress = TranscribeProgress()
        }
        let chunk = Double(max(5, restart || progress.secondsDone == 0 ? cfg.recorderChunkSeconds : progress.chunkSeconds))
        progress.chunkSeconds = Int(chunk)
        let duration = await AudioFiles.duration(of: audio)
        progress.duration = duration
        progress.model = cfg.recorderModel
        progress.status = "loading"
        RecordingLibrary.writeProgress(base, progress)
        updateJob(base) { $0.phase = "loading"; $0.duration = duration; $0.chunkSeconds = chunk; $0.started = .now
            $0.checkpointSeconds = progress.secondsDone; $0.checkpointAt = .now; $0.secondsDone = progress.secondsDone }
        library.reload()

        do {
            try await ensureEngine()
            let language = LanguageOption.whisperCode(cfg.recorderLanguage)
            // Word timings only matter for word-level speaker labels; they cost ~15 % extra time.
            var options = TranscriptionOptions(language: language, prompt: "", vad: cfg.vadFilter, wordTimestamps: cfg.speakerEnabled)
            options.normalizeGain = false
            let userPrompt = ([cfg.initialPrompt] + (cfg.dictionary.isEmpty ? [] : [cfg.dictionary.joined(separator: ", ")]))
                .filter { !$0.isEmpty }.joined(separator: " ")
            if language != nil { options.prompt = userPrompt }
            var pos = progress.secondsDone
            let jobStart = Date()
            updateJob(base) { $0.phase = "running"; $0.started = jobStart; $0.checkpointAt = jobStart }
            while duration <= 0.5 || pos < duration - 0.5 {
                try Task.checkCancellation()
                let target = pos + chunk
                var end = target
                if duration > 0.5 && target >= duration { end = duration }
                else if let cut = await Self.findSilenceCut(audio, target: target, window: min(15, chunk / 3)), cut > pos + 1 { end = cut }
                let from = pos, to = end
                let samples = try await Task.detached(priority: .userInitiated) {
                    try await AudioFiles.samples(of: audio, from: from, to: to)
                }.value
                if samples.count < 8000 { break }
                var chunkOptions = options
                if language == nil {
                    // Auto: one clear language for the whole chunk → transcribe in exactly that language
                    // (the German context prompt only for German speech). Mixed or unclear → Whisper
                    // decides per 30-second window. Either way nothing gets translated.
                    let detected = try await engine.detectLanguage(samples)
                    chunkOptions.language = detected
                    chunkOptions.prompt = detected == "de" ? userPrompt : ""
                }
                let segments = try await engine.transcribeSegments(samples, offset: pos, options: chunkOptions)
                RecordingLibrary.appendSegments(base, segments)
                RecordingLibrary.appendTranscript(base, Transcript.paragraphs(from: segments))
                pos = duration > 0.5 ? end : pos + Double(samples.count) / 16_000
                progress.secondsDone = (pos * 10).rounded() / 10
                progress.segments += 1
                progress.percent = duration > 0 ? min(100, Int(pos / duration * 100)) : nil
                progress.status = "running"
                RecordingLibrary.writeProgress(base, progress)
                let done = pos
                updateJob(base) { $0.secondsDone = done; $0.checkpointSeconds = done; $0.checkpointAt = .now }
                library.reload()
            }
            if !FileManager.default.fileExists(atPath: RecordingLibrary.url(base, "txt").path) {
                RecordingLibrary.writeTranscript(base, "")
            }
            await runPostAnalysis(base, total: duration > 0 ? duration : pos, progress: &progress)
            progress.status = "done"
            RecordingLibrary.writeProgress(base, progress)
            jobs[base] = nil
            library.reload()
            let chars = RecordingLibrary.transcript(base).count
            say("Transkription fertig")
            HubService.shared.syncSoon()
            notify("Transkription fertig", "\(library.recording(base)?.displayTitle ?? base) (\(chars) Zeichen)")
            log.info("Transkription fertig: \(base), \(chars) Zeichen")
        } catch {
            jobs[base] = nil
            library.reload()
            say("Transkription fehlgeschlagen")
            log.error("Transkription fehlgeschlagen (\(base)): \(error.localizedDescription)")
        }
    }

    /// Post steps only (speakers, organize, chapters, note, tasks, memory) – for hub "post" jobs.
    func postProcess(_ base: String) async {
        guard hasTranscript(base) else { return }
        jobs[base] = RecordingJob(kind: .transcribe, phase: "title")
        var progress = RecordingLibrary.readProgress(base) ?? TranscribeProgress()
        let total = RecordingLibrary.readMeta(base)?.durationSeconds ?? progress.duration
        await runPostAnalysis(base, total: total, progress: &progress)
        progress.status = "done"
        RecordingLibrary.writeProgress(base, progress)
        jobs[base] = nil
        library.reload()
    }

    /// Steps after transcription; each one is best effort.
    private func runPostAnalysis(_ base: String, total: Double, progress: inout TranscribeProgress) async {
        let cfg = config
        let client = LLMClient.current
        func phase(_ name: String) {
            progress.status = name
            RecordingLibrary.writeProgress(base, progress)
            updateJob(base) { $0.phase = name }
        }
        if cfg.speakerEnabled && cfg.recorderAutoSpeakers && total >= 20 {
            phase("speakers")
            do { try await SpeakerService.shared.diarize(base) } catch { log.warn("Sprecher: \(error.localizedDescription)") }
        }
        if cfg.recorderAutoTitle {
            phase("title")
            do { _ = try await RecorderAI.organize(base, client: client, folders: library.folders, autoFolder: cfg.recorderAutoFolder) }
            catch {
                log.warn("Einordnen: \(error.localizedDescription)")
                await RecorderAI.autoTitle(base, client: client)
            }
        }
        if cfg.recorderAutoChapters && total >= 120 {
            phase("chapters")
            do { _ = try await RecorderAI.chapters(base, client: client) } catch { log.warn("Kapitel: \(error.localizedDescription)") }
        }
        if cfg.recorderAutoNote {
            phase("note")
            do { try await RecorderAI.autoNote(base, client: client) } catch { log.warn("Notiz: \(error.localizedDescription)") }
        }
        if cfg.recorderAutoTasks && RecordingLibrary.readMeta(base)?.kind == .meeting {
            phase("tasks")
            do { _ = try await TaskStore.shared.extract(base) } catch { log.warn("Aufgaben: \(error.localizedDescription)") }
        }
        if cfg.memoryEnabled {
            phase("memory")
            await Memory.shared.syncAndLearn("rec:\(base)")
        }
    }

    /// Midpoint of the speech pause closest to `target` (−35 dBFS, ≥ 0.35 s), or nil.
    nonisolated static func findSilenceCut(_ audio: URL, target: Double, window: Double) async -> Double? {
        let lo = max(0, target - window)
        guard let samples = try? await AudioFiles.samples(of: audio, from: lo, to: lo + 2 * window), !samples.isEmpty else { return nil }
        let frame = 160  // 10 ms
        var silentRunStart: Int?
        var candidates: [Double] = []
        let frames = samples.count / frame
        for i in 0...frames {
            var silent = false
            if i < frames {
                var sum: Float = 0
                for j in (i * frame)..<((i + 1) * frame) { sum += samples[j] * samples[j] }
                let rms = (sum / Float(frame)).squareRoot()
                silent = 20 * log10(max(rms, 1e-7)) < -35
            }
            if silent { if silentRunStart == nil { silentRunStart = i } }
            else if let s = silentRunStart {
                if i - s >= 35 { candidates.append(lo + Double(s + i) / 2 * 0.01) }
                silentRunStart = nil
            }
        }
        return candidates.filter { $0 > lo + 0.2 }.min { abs($0 - target) < abs($1 - target) }
    }

    // MARK: AI on one recording

    private func runAIJob(_ base: String, kind: RecordingJob.Kind, _ work: @escaping () async throws -> Void) async throws {
        jobs[base] = RecordingJob(kind: kind)
        defer { jobs[base] = nil; library.reload() }
        try await work()
    }

    func summarize(_ base: String, focus: String, label: String) {
        guard hasTranscript(base) else { say("Erst transkribieren — die KI arbeitet auf dem Transkript."); return }
        say("Erstelle Zusammenfassung …")
        Task {
            do {
                try await runAIJob(base, kind: .summarize) {
                    try await RecorderAI.summarize(base, focus: focus, label: label, client: LLMClient.current)
                }
                say("Zusammenfassung fertig")
                Task { await Memory.shared.syncAndLearn(nil) }
            } catch {
                say("Zusammenfassung fehlgeschlagen: \(error.localizedDescription)")
            }
        }
    }

    func detectChapters(_ base: String) {
        guard hasTranscript(base) else { say("Erst transkribieren — Kapitel entstehen aus dem Transkript."); return }
        say("Erkenne Kapitel …")
        Task {
            do {
                var count = 0
                try await runAIJob(base, kind: .chapters) { count = try await RecorderAI.chapters(base, client: LLMClient.current).count }
                say("\(count) Kapitel erkannt ✓")
            } catch { say("Kapitel fehlgeschlagen: \(error.localizedDescription)") }
        }
    }

    func organizeAll() {
        let bases = library.recordings.filter(\.transcribed).map(\.base)
        guard !bases.isEmpty else { say("Keine transkribierten Aufnahmen."); return }
        say("Ordne \(bases.count) Aufnahmen ein …")
        Task {
            var changed = 0
            for base in bases {
                jobs[base] = RecordingJob(kind: .organize)
                if let r = try? await RecorderAI.organize(base, client: LLMClient.current, folders: library.folders,
                                                          autoFolder: config.recorderAutoFolder), !r.changes.isEmpty { changed += 1 }
                jobs[base] = nil
                library.reload()
            }
            say("\(changed) von \(bases.count) Aufnahmen eingeordnet ✓")
        }
    }

    func rediarize(_ base: String, speakers: Int = 0) {
        guard config.speakerEnabled else { say("Aktiviere erst „Sprechererkennung“ in den Einstellungen."); return }
        guard hasTranscript(base) else { say("Erst transkribieren."); return }
        say("Erkenne Sprecher … (kann etwas dauern)")
        Task {
            do {
                try await runAIJob(base, kind: .speakers) { try await SpeakerService.shared.diarize(base, speakers: speakers) }
                let labels = Set((SpeakerService.readFile(base)?.segments ?? []).map(\.label))
                say("\(labels.count) Sprecher erkannt\(labels.contains("Ich") ? " (inkl. dir)" : "") ✓")
            } catch { say("Sprecher: \(error.localizedDescription)") }
        }
    }

    func rediarizeAll() {
        let bases = library.recordings.filter { $0.transcribed && $0.hasAudio }.map(\.base)
        guard !bases.isEmpty else { return }
        guard config.speakerEnabled else { say("Aktiviere erst „Sprechererkennung“ in den Einstellungen."); return }
        say("Erkenne Sprecher in allen Aufnahmen neu … (läuft im Hintergrund, dauert etwa 1 Minute pro 10 Minuten Audio)")
        Task {
            var ok = 0
            for base in bases {
                jobs[base] = RecordingJob(kind: .speakers)
                if (try? await SpeakerService.shared.diarize(base)) != nil { ok += 1 }
                jobs[base] = nil
                library.reload()
            }
            say("Sprecher in \(ok) von \(bases.count) Aufnahmen neu erkannt ✓")
        }
    }

    func findTasks(_ base: String) {
        guard hasTranscript(base) else { say("Erst transkribieren."); return }
        say("Suche Aufgaben …")
        Task {
            do {
                var mine = 0
                try await runAIJob(base, kind: .tasks) { mine = try await TaskStore.shared.extract(base) }
                say("\(mine) Aufgaben für dich gefunden ✓")
            } catch { say("Aufgaben: \(error.localizedDescription)") }
        }
    }

    func ask(_ base: String, question: String, title: String) async -> ChatEntry {
        asking.insert(base)
        defer { asking.remove(base) }
        let answer: String
        do {
            let context = await Memory.shared.context(for: question, excluding: "rec:\(base)", passages: 4)
            answer = try await RecorderAI.ask(base, question: question, client: LLMClient.current, memoryContext: context)
        } catch {
            answer = "Das hat nicht geklappt: \(error.localizedDescription)"
        }
        let entry = ChatEntry(q: question, a: answer, title: title, at: RecordingLibrary.nowISO())
        var chat = RecordingLibrary.readChat(base)
        chat.append(entry)
        RecordingLibrary.writeChat(base, chat)
        return entry
    }

    func hasTranscript(_ base: String) -> Bool {
        !RecordingLibrary.transcript(base).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func notify(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

extension AudioFiles {
    /// Any audio/video file → 16 kHz mono 16-bit CAF, streamed buffer by buffer. Returns frames written.
    nonisolated static func transcodeToPCM(_ source: URL, to destination: URL) async throws -> Int64 {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw CaptureError.file("Keine Tonspur gefunden") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        guard reader.startReading() else { throw CaptureError.file(reader.error?.localizedDescription ?? "Lesen fehlgeschlagen") }
        let file = try AVAudioFile(forWriting: destination, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000.0, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        var written: Int64 = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            let n = length / 4
            guard n > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { continue }
            buffer.frameLength = AVAudioFrameCount(n)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: n * 4, destination: buffer.floatChannelData![0])
            try file.write(from: buffer)
            written += Int64(n)
        }
        if reader.status == .failed { throw CaptureError.file(reader.error?.localizedDescription ?? "Lesen fehlgeschlagen") }
        return written
    }

    nonisolated static func writePCM(_ samples: [Float], to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000.0, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        var offset = 0
        while offset < samples.count {
            let n = min(1 << 18, samples.count - offset)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { break }
            buffer.frameLength = AVAudioFrameCount(n)
            samples.withUnsafeBufferPointer { src in
                buffer.floatChannelData![0].update(from: src.baseAddress! + offset, count: n)
            }
            try file.write(from: buffer)
            offset += n
        }
    }
}
