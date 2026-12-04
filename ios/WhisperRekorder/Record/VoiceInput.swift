import AVFoundation
import Observation
import Speech

/// Dictate a question – German, on-device only (no Apple servers).
@Observable
final class VoiceInput {
    enum State { case idle, listening }
    private(set) var state: State = .idle
    private(set) var partial = ""

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var onText: ((String) -> Void)?
    private var onError: ((String) -> Void)?

    func toggle(onText: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
        if state == .listening { finish(); return }
        self.onText = onText
        self.onError = onError
        Task { await start() }
    }

    private func start() async {
        guard !RecorderModel.shared.isActive else { onError?("Während einer Aufnahme nicht möglich."); return }
        let auth = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard auth == .authorized else { onError?("Spracherkennung ist nicht erlaubt (Einstellungen › Whisper Rekorder)."); return }
        guard await AVAudioApplication.requestRecordPermission() else { onError?("Kein Zugriff aufs Mikrofon."); return }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "de-DE")), recognizer.supportsOnDeviceRecognition else {
            onError?("Diktat auf dem Gerät ist für Deutsch nicht verfügbar – lade die Sprache unter Einstellungen › Allgemein › Tastatur › Diktat.")
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        self.request = request
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
            try session.setActive(true)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            nonisolated(unsafe) let req = request
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in req.append(buffer) }
            engine.prepare()
            try engine.start()
        } catch {
            onError?("Mikrofon nicht verfügbar: \(error.localizedDescription)")
            cleanup()
            return
        }
        partial = ""
        state = .listening
        task = recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal ?? false
            let failed = error != nil
            Task { @MainActor in
                guard let model = VoiceInput.active else { return }
                if let text { model.partial = text }
                if final || (failed && model.state == .listening && text == nil) { model.deliver() }
            }
        }
        VoiceInput.active = self
    }

    static var active: VoiceInput?

    /// Second tap: stop listening and send what was understood.
    func finish() {
        request?.endAudio()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.deliver() }
    }

    func cancel() {
        task?.cancel()
        cleanup()
    }

    private func deliver() {
        guard state == .listening else { return }
        let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        cleanup()
        if text.isEmpty { onError?("Nichts verstanden.") } else { onText?(text) }
    }

    private func cleanup() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        task = nil
        request = nil
        state = .idle
        if VoiceInput.active === self { VoiceInput.active = nil }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
