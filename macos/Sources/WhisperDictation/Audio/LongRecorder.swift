import AVFoundation
import CoreAudio

// Long-form capture for "Aufnahmen" (GNOME: pw-record/ffmpeg of mic + monitor source).
// Microphone and system sound are captured separately, resampled to 16 kHz mono and mixed into
// one PCM CAF file while recording (crash tolerant). After stop it is compressed to AAC (.m4a).

nonisolated enum CaptureError: LocalizedError {
    case tap(OSStatus)
    case aggregate(OSStatus)
    case ioProc(OSStatus)
    case noOutput
    case file(String)

    var errorDescription: String? {
        switch self {
        case .tap(let s): "Systemton-Abgriff fehlgeschlagen (\(s)). Erlaube „Systemaudioaufnahme“ in den Systemeinstellungen → Datenschutz."
        case .aggregate(let s): "Audio-Gerät für den Systemton ließ sich nicht anlegen (\(s))."
        case .ioProc(let s): "Systemton-Stream startet nicht (\(s))."
        case .noOutput: "Kein Ausgabegerät gefunden."
        case .file(let m): "Aufnahmedatei: \(m)"
        }
    }
}

/// System sound via a Core Audio process tap (macOS 14.2+). Delivers 16 kHz mono floats.
nonisolated final class SystemAudioTap: @unchecked Sendable {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var converter: AVAudioConverter?
    private var format: AVAudioFormat?
    private let queue = DispatchQueue(label: "wd.systemtap", qos: .userInitiated)
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    var onSamples: (@Sendable ([Float]) -> Void)?

    func start() throws {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        description.isPrivate = true
        description.name = "Whisper Dictation"
        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr else { throw CaptureError.tap(status) }

        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr, let tapFormat = AVAudioFormat(streamDescription: &asbd) else { stop(); throw CaptureError.tap(status) }
        format = tapFormat
        converter = AVAudioConverter(from: tapFormat, to: target)

        guard let outputUID = AudioDevices.defaultOutputUID() else { stop(); throw CaptureError.noOutput }
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Whisper Dictation Tap",
            kAudioAggregateDeviceUIDKey: "wd-tap-" + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { stop(); throw CaptureError.aggregate(status) }

        status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, _, _, _ in
            self?.handle(input)
        }
        guard status == noErr else { stop(); throw CaptureError.ioProc(status) }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { stop(); throw CaptureError.ioProc(status) }
    }

    private func handle(_ input: UnsafePointer<AudioBufferList>) {
        guard let format, let converter,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil),
              let chunk = resample(buffer, with: converter, to: target) else { return }
        onSamples?(chunk)
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    deinit { stop() }
}

/// Microphone stream at 16 kHz mono, delivered chunk by chunk (no in-memory accumulation).
nonisolated final class MicStream: @unchecked Sendable {
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    var onSamples: (@Sendable ([Float]) -> Void)?

    func start(deviceUID: String?) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if let deviceUID, !deviceUID.isEmpty, let deviceID = AudioDevices.deviceID(forUID: deviceUID), let unit = input.audioUnit {
            var id = deviceID
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                 &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInput }
        let converter = AVAudioConverter(from: format, to: target)
        self.converter = converter
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self, let converter = self.converter,
                  let chunk = resample(buffer, with: converter, to: self.target) else { return }
            self.onSamples?(chunk)
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
    }

    func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        converter = nil
    }
}

/// Mixes the two 16 kHz streams and writes them to disk. A source that falls more than
/// `maxLag` behind is padded with silence so a stalled stream never blocks the other.
nonisolated final class LongRecorder: @unchecked Sendable {
    static let sampleRate = 16_000.0

    private let lock = NSLock()
    private var micQueue: [Float] = []
    private var sysQueue: [Float] = []
    private var useMic = false
    private var useSystem = false
    private var paused = false
    private var file: AVAudioFile?
    private(set) var framesWritten: Int64 = 0
    private var mic: MicStream?
    private var tap: SystemAudioTap?
    private var timer: DispatchSourceTimer?
    private let writeQueue = DispatchQueue(label: "wd.longrecorder", qos: .userInitiated)
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private let maxLag = 16_000  // 1 s
    private var micLevel: Float = 0
    private var sysLevel: Float = 0

    /// Normalized levels (mic, system), called ~10× per second from a background queue.
    var onLevels: (@Sendable (Float, Float) -> Void)?

    var seconds: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(framesWritten) / Self.sampleRate
    }

    func start(to url: URL, source: RecorderSource, micUID: String?) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        do {
            file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch { throw CaptureError.file(error.localizedDescription) }
        framesWritten = 0
        useMic = source != .system
        useSystem = source != .mic

        if useMic {
            let mic = MicStream()
            mic.onSamples = { [weak self] s in self?.push(s, system: false) }
            try mic.start(deviceUID: micUID)
            self.mic = mic
        }
        if useSystem {
            let tap = SystemAudioTap()
            tap.onSamples = { [weak self] s in self?.push(s, system: true) }
            do { try tap.start() } catch {
                mic?.stop(); mic = nil; file = nil
                throw error
            }
            self.tap = tap
        }
        let timer = DispatchSource.makeTimerSource(queue: writeQueue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.drain(final: false) }
        timer.resume()
        self.timer = timer
    }

    func setPaused(_ on: Bool) {
        lock.lock()
        paused = on
        micQueue.removeAll(); sysQueue.removeAll()
        lock.unlock()
    }

    var isPaused: Bool { lock.lock(); defer { lock.unlock() }; return paused }

    /// Stops capture and closes the file. Returns the recorded length in seconds.
    @discardableResult
    func stop() -> Double {
        mic?.stop(); mic = nil
        tap?.stop(); tap = nil
        timer?.cancel(); timer = nil
        writeQueue.sync { drain(final: true) }
        lock.lock(); defer { lock.unlock() }
        file = nil  // closes and finalizes the CAF
        return Double(framesWritten) / Self.sampleRate
    }

    private func push(_ samples: [Float], system: Bool) {
        let level = levelFromRMS(rmsOf(samples))
        lock.lock()
        if system { sysLevel = max(level, sysLevel * 0.8) } else { micLevel = max(level, micLevel * 0.8) }
        if !paused {
            if system { sysQueue.append(contentsOf: samples) } else { micQueue.append(contentsOf: samples) }
        }
        lock.unlock()
    }

    private func drain(final: Bool) {
        lock.lock()
        var count: Int
        switch (useMic, useSystem) {
        case (true, true):
            count = min(micQueue.count, sysQueue.count)
            let longest = max(micQueue.count, sysQueue.count)
            if longest - count > maxLag || final { count = longest }
        case (true, false): count = micQueue.count
        default: count = sysQueue.count
        }
        var mixed = [Float](repeating: 0, count: count)
        if useMic {
            let n = min(count, micQueue.count)
            for i in 0..<n { mixed[i] += micQueue[i] }
            micQueue.removeFirst(n)
        }
        if useSystem {
            let n = min(count, sysQueue.count)
            for i in 0..<n { mixed[i] += sysQueue[i] }
            sysQueue.removeFirst(n)
        }
        let levels = (micLevel, sysLevel)
        micLevel *= 0.85; sysLevel *= 0.85
        let file = self.file
        lock.unlock()

        onLevels?(useMic ? levels.0 : 0, useSystem ? levels.1 : 0)
        guard count > 0, let file else { return }
        for i in 0..<count { mixed[i] = max(-1, min(1, mixed[i])) }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        mixed.withUnsafeBufferPointer { src in
            buffer.floatChannelData![0].update(from: src.baseAddress!, count: count)
        }
        do {
            try file.write(from: buffer)
            lock.lock(); framesWritten += Int64(count); lock.unlock()
        } catch {
            LogFileWriter.append("[error] Aufnahme schreiben: \(error.localizedDescription)\n")
        }
    }
}

// MARK: - File helpers

nonisolated enum AudioFiles {
    /// Duration of any audio/video file AVFoundation can open.
    static func duration(of url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        guard let time = try? await asset.load(.duration) else { return 0 }
        let s = CMTimeGetSeconds(time)
        return s.isFinite ? s : 0
    }

    /// Compress to AAC (.m4a) – the stored format of a finished recording.
    static func compress(_ source: URL, to destination: URL, bitrateKbps: Int) async throws {
        try? FileManager.default.removeItem(at: destination)
        let input = try AVAudioFile(forReading: source)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: input.processingFormat.sampleRate,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: max(24, bitrateKbps) * 1000,
        ]
        let output = try AVAudioFile(forWriting: destination, settings: settings,
                                     commonFormat: .pcmFormatFloat32, interleaved: false)
        let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: input.processingFormat.sampleRate,
                                 channels: 1, interleaved: false)!
        let converter = AVAudioConverter(from: input.processingFormat, to: mono)
        let frames: AVAudioFrameCount = 65_536
        while input.framePosition < input.length {
            try Task.checkCancellation()
            guard let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: frames) else { break }
            try input.read(into: buffer, frameCount: frames)
            if buffer.frameLength == 0 { break }
            if input.processingFormat.channelCount == 1 {
                try output.write(from: buffer)
            } else if let converter, let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength) {
                try converter.convert(to: out, from: buffer)
                try output.write(from: out)
            }
        }
    }

    /// Decode any audio/video file to 16 kHz mono floats, `from`…`to` seconds (nil = to the end).
    static func samples(of url: URL, from start: Double = 0, to end: Double? = nil) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let reader = try AVAssetReader(asset: asset)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { throw CaptureError.file("Keine Tonspur gefunden") }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        let startTime = CMTime(seconds: max(0, start), preferredTimescale: 16_000)
        if let end {
            reader.timeRange = CMTimeRange(start: startTime, end: CMTime(seconds: end, preferredTimescale: 16_000))
        } else if start > 0 {
            reader.timeRange = CMTimeRange(start: startTime, duration: .positiveInfinity)
        }
        reader.add(output)
        guard reader.startReading() else { throw CaptureError.file(reader.error?.localizedDescription ?? "Lesen fehlgeschlagen") }
        var out: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var chunk = [Float](repeating: 0, count: length / 4)
            chunk.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
            }
            out.append(contentsOf: chunk)
        }
        if reader.status == .failed { throw CaptureError.file(reader.error?.localizedDescription ?? "Lesen fehlgeschlagen") }
        return out
    }
}
