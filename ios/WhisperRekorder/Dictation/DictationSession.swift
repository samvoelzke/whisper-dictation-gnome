@preconcurrency import AVFoundation
import Foundation
import Observation
import Synchronization

/// Dictation for the keyboard ("Whisper Tastatur"). Keyboard extensions have no microphone access,
/// so the app runs a session: audio session active, microphone engine running in the background
/// (background mode `audio`). The keyboard starts/stops recording via Darwin notifications and
/// receives the text through the App Group (see `DictationShared`). Ends after 5 min without use.
@Observable
final class DictationSession {
    static let shared = DictationSession()

    enum Phase: String { case off, idle, recording, transcribing, loading, error }

    private(set) var phase: Phase = .off
    private(set) var message: String?
    private(set) var level: Double = 0
    private(set) var lastText: String?
    var isActive: Bool { phase != .off }

    private let engine = AVAudioEngine()
    private let capture = AudioCapture()
    private var heartbeat: Task<Void, Never>?
    private var lastUse = Date()
    private var recordStart = Date()
    static let idleTimeout: TimeInterval = 5 * 60

    private init() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for name in [DictationShared.Note.start, DictationShared.Note.stop, DictationShared.Note.cancel] {
            CFNotificationCenterAddObserver(center, nil, { _, _, name, _, _ in
                let n = name?.rawValue as String? ?? ""
                Task { @MainActor in DictationSession.shared.handle(n) }
            }, name as CFString, nil, .deliverImmediately)
        }
    }

    // MARK: Session

    func start() {
        guard phase == .off else { lastUse = .now; publish(); return }
        guard !RecorderModel.shared.isActive else {
            fail("Während einer Aufnahme ist kein Diktat möglich.")
            return
        }
        // Erst die Mikrofon-Erlaubnis klären – ohne sie liefert der Eingang kein gültiges Format.
        switch AVAudioApplication.shared.recordPermission {
        case .granted: break
        case .denied:
            fail("Kein Zugriff aufs Mikrofon. Bitte in den Einstellungen erlauben.")
            return
        default:
            Task {
                if await AVAudioApplication.requestRecordPermission() { start() }
                else { fail("Kein Zugriff aufs Mikrofon. Bitte in den Einstellungen erlauben.") }
            }
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker])
            try session.setActive(true)
            guard session.isInputAvailable else {
                fail("Kein Mikrofon verfügbar.")
                return
            }
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                fail("Mikrofon liefert kein Signal.")
                return
            }
            capture.configure(input: format)
            let capture = self.capture
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in capture.append(buffer) }
            engine.prepare()
            try engine.start()
        } catch {
            fail("Mikrofon nicht verfügbar: \(error.localizedDescription)")
            return
        }
        phase = .idle
        message = nil
        lastUse = .now
        publish()
        startHeartbeat()
        Task {
            if WhisperEngine.shared.isDownloaded {
                phase = .loading; publish()
                do { try await WhisperEngine.shared.prepare(); if phase == .loading { phase = .idle } }
                catch { phase = .idle; message = error.localizedDescription }
                publish()
            } else {
                message = WhisperEngine.EngineError.notDownloaded.localizedDescription
                publish()
            }
        }
    }

    func end() {
        guard phase != .off else { return }
        heartbeat?.cancel()
        heartbeat = nil
        capture.stopRecording()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        phase = .off
        level = 0
        publish()
    }

    private func startHeartbeat() {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                guard let self else { return }
                try? await Task.sleep(for: .milliseconds(100))
                tick += 1
                if self.phase == .recording {
                    self.level = self.capture.level
                    self.publish()
                } else if tick % 10 == 0 {
                    if self.phase == .idle && Date().timeIntervalSince(self.lastUse) > Self.idleTimeout { self.end(); return }
                    self.publish()
                }
            }
        }
    }

    // MARK: Keyboard commands

    func handle(_ name: String) {
        switch name {
        case DictationShared.Note.start: startRecording()
        case DictationShared.Note.stop: stopRecording()
        case DictationShared.Note.cancel:
            capture.stopRecording()
            if phase == .recording { phase = .idle }
            lastUse = .now
            publish()
        default: break
        }
    }

    func startRecording() {
        guard phase != .off else { return }
        guard phase != .recording && phase != .transcribing else { return }
        guard WhisperEngine.shared.isDownloaded else {
            fail(WhisperEngine.EngineError.notDownloaded.localizedDescription, keepSession: true)
            return
        }
        lastUse = .now
        recordStart = .now
        message = nil
        capture.startRecording()
        phase = .recording
        publish()
    }

    func stopRecording() {
        guard phase == .recording else { return }
        let samples = capture.stopRecording()
        lastUse = .now
        phase = .transcribing
        level = 0
        publish()
        Task {
            do {
                let text = samples.count < 16_000 / 3 ? "" : try await WhisperEngine.shared.transcribe(samples)
                DictationShared.writeResult(DictationResult(id: UUID(), text: text, at: .now))
                DictationShared.post(DictationShared.Note.result)
                lastText = text
                phase = .idle
                message = text.isEmpty ? "Nichts verstanden." : nil
            } catch {
                phase = .error
                message = error.localizedDescription
            }
            lastUse = .now
            publish()
            if phase == .error { try? await Task.sleep(for: .seconds(3)); if phase == .error { phase = .idle; publish() } }
        }
    }

    private func fail(_ text: String, keepSession: Bool = false) {
        message = text
        let wasOff = phase == .off
        phase = .error
        publish()
        Task {
            try? await Task.sleep(for: .seconds(3))
            if phase == .error { phase = wasOff && !keepSession ? .off : .idle; publish() }
        }
    }

    private func publish() {
        let state = DictationState(phase: phase.rawValue, sessionActive: phase != .off, updated: .now, level: level,
                                   elapsed: phase == .recording ? Date().timeIntervalSince(recordStart) : 0, message: message)
        DictationShared.writeState(state)
        DictationShared.post(DictationShared.Note.state)
    }
}

/// Microphone samples → 16 kHz mono Float, collected only while recording. Called on the audio thread.
nonisolated final class AudioCapture: @unchecked Sendable {
    private struct State {
        var recording = false
        var samples: [Float] = []
        var level: Double = 0
        var converter: AVAudioConverter?
    }
    private let state = Mutex(State())
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    var level: Double { state.withLock { $0.level } }

    func configure(input: AVAudioFormat) {
        let converter = AVAudioConverter(from: input, to: target)
        state.withLock { $0.converter = converter }
    }

    func startRecording() {
        state.withLock { $0.samples.removeAll(keepingCapacity: true); $0.recording = true; $0.level = 0 }
    }

    @discardableResult
    func stopRecording() -> [Float] {
        state.withLock { s in
            s.recording = false
            let out = s.samples
            s.samples = []
            return out
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard state.withLock({ $0.recording }), let converter = state.withLock({ $0.converter }) else { return }
        let ratio = 16_000 / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        nonisolated(unsafe) var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let data = out.floatChannelData?[0] else { return }
        let n = Int(out.frameLength)
        let chunk = Array(UnsafeBufferPointer(start: data, count: n))
        var sum: Float = 0
        for v in chunk { sum += v * v }
        let rms = n > 0 ? sqrt(sum / Float(n)) : 0
        let db = 20 * log10(max(rms, 1e-6))
        let lvl = max(0, min(1, Double(db + 50) / 50))
        state.withLock { s in
            guard s.recording else { return }
            s.samples.append(contentsOf: chunk)
            s.level = lvl
        }
    }
}
