import AVFoundation
import Observation
import UIKit

nonisolated enum AudioInfo {
    static func duration(_ url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        guard let d = try? await asset.load(.duration) else { return 0 }
        let s = CMTimeGetSeconds(d)
        return s.isFinite ? s : 0
    }
}

/// Voice recorder: AAC m4a, 16 kHz mono, 32 kbit/s (48 kHz fallback). Keeps running with the
/// screen locked (background mode `audio`), pauses on interruptions such as calls.
@Observable
final class RecorderModel {
    static let shared = RecorderModel()

    enum State: Equatable { case idle, recording, paused }

    private(set) var state: State = .idle
    private(set) var elapsed: Double = 0
    private(set) var level: Double = 0
    /// Recent levels for the live meter (newest last).
    private(set) var levels: [Double] = Array(repeating: 0, count: 48)
    private(set) var interrupted = false
    private(set) var errorMessage: String?
    private(set) var permissionDenied = false
    var title = ""

    private var recorder: AVAudioRecorder?
    private var fileName: String?
    private var startedAt: Date?
    private var meterTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            MainActor.assumeIsolated { RecorderModel.shared.handleInterruption(type, options: options) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { RecorderModel.shared.handleMediaReset() }
        })
    }

    var isActive: Bool { state != .idle }

    // MARK: Control

    /// From the App Intent / Control Center control.
    func startFromShortcut() {
        AppModel.shared.tab = .record
        if state == .idle { Task { await start() } }
    }

    func start() async {
        guard state == .idle else { return }
        errorMessage = nil
        DictationSession.shared.end()
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else {
            permissionDenied = true
            errorMessage = "Kein Zugriff aufs Mikrofon. Erlaube ihn in den Einstellungen unter Whisper Rekorder."
            return
        }
        permissionDenied = false
        do {
            try configureSession()
            let name = "\(UUID().uuidString).m4a"
            let url = Paths.recordings.appending(path: name)
            let recorder = try makeRecorder(url: url)
            guard recorder.record() else { throw RecorderError.couldNotStart }
            self.recorder = recorder
            fileName = name
            startedAt = .now
            elapsed = 0
            state = .recording
            UIApplication.shared.isIdleTimerDisabled = false
            startMeter()
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        } catch {
            errorMessage = "Aufnahme konnte nicht starten: \(error.localizedDescription)"
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func pause() {
        guard state == .recording, let recorder else { return }
        recorder.pause()
        elapsed = recorder.currentTime
        state = .paused
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func resume() {
        guard state == .paused, let recorder else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        if recorder.record() {
            state = .recording
            interrupted = false
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } else {
            errorMessage = "Fortsetzen nicht möglich – das Mikrofon wird gerade anderweitig genutzt."
        }
    }

    /// Stops, saves locally and queues the upload.
    func stop() {
        guard state != .idle, let recorder, let fileName else { return }
        let duration = max(elapsed, recorder.currentTime)
        recorder.stop()
        finishSession()
        let title = self.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let created = startedAt ?? .now
        Task {
            let measured = await AudioInfo.duration(Paths.recordings.appending(path: fileName))
            UploadQueue.shared.add(fileName: fileName, title: title.isEmpty ? "Aufnahme" : title, created: created,
                                   duration: measured > 0 ? measured : duration)
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        reset()
    }

    /// Throws the recording away.
    func discard() {
        guard state != .idle, let recorder else { return }
        recorder.stop()
        recorder.deleteRecording()
        finishSession()
        reset()
    }

    private func reset() {
        recorder = nil
        fileName = nil
        startedAt = nil
        elapsed = 0
        level = 0
        levels = Array(repeating: 0, count: levels.count)
        state = .idle
        interrupted = false
        title = ""
    }

    // MARK: Session

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try? session.setPreferredSampleRate(16_000)
        try session.setActive(true)
    }

    private func finishSession() {
        meterTask?.cancel()
        meterTask = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func makeRecorder(url: URL) throws -> AVAudioRecorder {
        func settings(_ rate: Double) -> [String: Any] {
            [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
             AVEncoderBitRateKey: 32_000, AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue]
        }
        for rate in [16_000.0, 48_000.0] {
            if let r = try? AVAudioRecorder(url: url, settings: settings(rate)), r.prepareToRecord() {
                r.isMeteringEnabled = true
                return r
            }
            try? FileManager.default.removeItem(at: url)
        }
        throw RecorderError.unsupportedFormat
    }

    private func startMeter() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(60))
                guard let self, let recorder = self.recorder else { return }
                guard self.state == .recording else {
                    self.level *= 0.6
                    continue
                }
                recorder.updateMeters()
                let db = Double(recorder.averagePower(forChannel: 0))
                let norm = max(0, min(1, (db + 52) / 50))
                self.level = norm
                self.levels.removeFirst()
                self.levels.append(norm)
                self.elapsed = recorder.currentTime
            }
        }
    }

    private func handleInterruption(_ type: AVAudioSession.InterruptionType?, options: AVAudioSession.InterruptionOptions) {
        guard state != .idle else { return }
        switch type {
        case .began:
            if let recorder { elapsed = recorder.currentTime }
            state = .paused
            interrupted = true
        case .ended:
            if options.contains(.shouldResume) { resume() }
        default: break
        }
    }

    private func handleMediaReset() {
        guard state != .idle else { return }
        // The recorder is gone after a media-services reset; save what we have.
        stop()
        errorMessage = "Die Audio-Dienste wurden neu gestartet. Die Aufnahme bis hierhin ist gesichert."
    }
}

nonisolated enum RecorderError: LocalizedError {
    case couldNotStart, unsupportedFormat
    var errorDescription: String? {
        switch self {
        case .couldNotStart: "Das Mikrofon ist gerade nicht verfügbar."
        case .unsupportedFormat: "Das Aufnahmeformat wird nicht unterstützt."
        }
    }
}

/// Same three choices as the Mac recorder.
enum RecordSource: String, CaseIterable, Identifiable {
    case mic, system, both
    var id: String { rawValue }
    var title: String {
        switch self {
        case .mic: "Nur Mikrofon"
        case .system: "Nur Systemton"
        case .both: "Mikrofon + Systemton"
        }
    }
    var symbol: String {
        switch self {
        case .mic: "mic.fill"
        case .system: "speaker.wave.2.fill"
        case .both: "mic.and.signal.meter.fill"
        }
    }
}
