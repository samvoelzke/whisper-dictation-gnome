import AVFoundation
import CoreMedia
import Foundation
import ReplayKit

// Broadcast upload extension for "Nur Systemton" / "Mikrofon + Systemton".
// Takes the app audio (and in mode "both" the microphone), converts every buffer to
// Float32 mono 16 kHz, mixes both sources on one timeline (by presentation timestamp) and
// streams the result as AAC into the App Group (see Shared/BroadcastShared.swift).
// Memory stays tiny: only ~0.5 s of mixed samples are held before they go to the writer.
// No network – the app imports the finished file and uploads it to the home server itself.

nonisolated final class SampleHandler: RPBroadcastSampleHandler {
    private let recorder = BroadcastRecorder()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        if let error = recorder.start() {
            finishBroadcastWithError(error)
        }
    }

    override func broadcastPaused() { recorder.pause() }

    override func broadcastResumed() { recorder.resume() }

    override func broadcastFinished() { recorder.finish() }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .audioApp: recorder.append(sampleBuffer, source: .app)
        case .audioMic: recorder.append(sampleBuffer, source: .mic)
        default: break   // video frames are ignored
        }
    }
}

/// All state lives here and is only touched on `queue` (ReplayKit calls from several threads).
nonisolated final class BroadcastRecorder: @unchecked Sendable {
    enum Source { case app, mic }

    static let rate = 16_000.0
    private static let flushLag = 8_000          // keep 0.5 s for late buffers of the other source
    private static let maxBuffered = 16_000 * 5  // never hold more than 5 s

    private let queue = DispatchQueue(label: "io.whisperdictation.recorder.broadcast.audio")

    private var mode = "system"
    private var title = ""
    private var id = UUID()
    private var started = Date()
    private var partURL: URL?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var outputFormat: CMAudioFormatDescription?
    private let mixFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: BroadcastRecorder.rate,
                                          channels: 1, interleaved: false)!

    // Timeline: sample positions at 16 kHz relative to `basePTS`.
    private var basePTS: Double?
    private var rebase = false
    private var mix: [Float] = []          // samples from `flushedPos` on
    private var flushedPos = 0
    private var newestPos = 0
    private var sources: [Source: SourceState] = [:]
    private var micActive = false
    private var level = 0.0
    private var lastStateWrite = Date.distantPast
    private var failed: String?

    private final class SourceState {
        var converter: AVAudioConverter
        var inputASBD: AudioStreamBasicDescription
        var nextPos: Int?
        init(converter: AVAudioConverter, inputASBD: AudioStreamBasicDescription) {
            self.converter = converter
            self.inputASBD = inputASBD
        }
    }

    // MARK: Lifecycle

    func start() -> NSError? {
        queue.sync { () -> NSError? in
            let defaults = BroadcastShared.defaults
            mode = defaults?.string(forKey: BroadcastShared.modeKey) == "both" ? "both" : "system"
            title = defaults?.string(forKey: BroadcastShared.titleKey) ?? ""
            started = Date()
            id = UUID()
            guard let outbox = BroadcastShared.outbox else {
                return NSError(domain: "io.whisperdictation.recorder.broadcast", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "App-Gruppe nicht verfügbar – die Aufnahme kann nicht gespeichert werden. Bitte Whisper Rekorder neu installieren.",
                ])
            }
            let url = outbox.appending(path: "\(id.uuidString).m4a.part")
            partURL = url
            for rate in [16_000.0, 48_000.0] {
                if setUpWriter(url: url, sampleRate: rate) { break }
            }
            guard writer != nil else {
                return NSError(domain: "io.whisperdictation.recorder.broadcast", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Die Audiodatei konnte nicht angelegt werden.",
                ])
            }
            writeState(force: true)
            return nil
        }
    }

    private func setUpWriter(url: URL, sampleRate: Double) -> Bool {
        try? FileManager.default.removeItem(at: url)
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .m4a) else { return false }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
                                       AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000]
        guard w.canApply(outputSettings: settings, forMediaType: .audio) else { return false }
        let i = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        i.expectsMediaDataInRealTime = true
        guard w.canAdd(i) else { return false }
        w.add(i)
        guard w.startWriting() else {
            try? FileManager.default.removeItem(at: url)
            return false
        }
        w.startSession(atSourceTime: .zero)
        writer = w
        input = i
        return true
    }

    func pause() {
        queue.sync { writeState(force: true) }
    }

    func resume() {
        // Continue the timeline where it stopped instead of inserting the paused time as silence.
        queue.sync {
            rebase = true
            for s in sources.values { s.nextPos = nil }
        }
    }

    func finish() {
        queue.sync {
            flush(all: true)
            let duration = Double(flushedPos) / Self.rate
            if let writer, writer.status == .writing {
                input?.markAsFinished()
                let done = DispatchSemaphore(value: 0)
                writer.finishWriting { done.signal() }
                _ = done.wait(timeout: .now() + 5)
            }
            let ok = writer?.status == .completed
            writer = nil
            input = nil
            if let partURL, let outbox = BroadcastShared.outbox {
                if ok && duration >= 0.5 {
                    let final = outbox.appending(path: "\(id.uuidString).m4a")
                    try? FileManager.default.removeItem(at: final)
                    do {
                        try FileManager.default.moveItem(at: partURL, to: final)
                        let sidecar = BroadcastSidecar(
                            title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? (mode == "both" ? "Mikrofon + Systemton" : "Systemton") : title,
                            created: Self.createdString(started), duration: (duration * 10).rounded() / 10,
                            source: mode, file: final.lastPathComponent)
                        let enc = JSONEncoder()
                        enc.outputFormatting = [.prettyPrinted]
                        if let data = try? enc.encode(sidecar) {
                            try? data.write(to: outbox.appending(path: "\(id.uuidString).json"), options: .atomic)
                        }
                    } catch {
                        failed = "Datei konnte nicht gesichert werden"
                    }
                } else {
                    try? FileManager.default.removeItem(at: partURL)
                }
            }
            BroadcastShared.writeState(BroadcastState(active: false, started: started, elapsed: duration, level: 0,
                                                      mode: mode, micActive: micActive, updated: Date(), error: failed))
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 CFNotificationName(BroadcastShared.finishedNotification as CFString),
                                                 nil, nil, true)
        }
    }

    static func createdString(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.string(from: date)
    }

    // MARK: Samples

    func append(_ sampleBuffer: CMSampleBuffer, source: Source) {
        queue.sync {
            guard writer != nil else { return }
            if source == .mic {
                guard mode == "both" else { return }
                micActive = true
            }
            guard let samples = convert(sampleBuffer, source: source), !samples.isEmpty else { return }
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            guard pts.isFinite else { return }
            if basePTS == nil {
                basePTS = pts
            } else if rebase {
                basePTS = pts - Double(newestPos) / Self.rate
                rebase = false
            }
            guard let state = sources[source], let base = basePTS else { return }
            let expected = Int(((pts - base) * Self.rate).rounded())
            // Stay continuous per source (the resampler adds a little latency); resync on real gaps.
            var pos = expected
            if let next = state.nextPos, abs(expected - next) < 1_600 { pos = next }
            state.nextPos = pos + samples.count
            add(samples, at: pos)
            newestPos = max(newestPos, pos + samples.count)
            updateLevel(samples)
            flush(all: false)
            writeState(force: false)
        }
    }

    /// Any linear PCM buffer → Float32 mono 16 kHz.
    private func convert(_ sampleBuffer: CMSampleBuffer, source: Source) -> [Float]? {
        guard let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { return nil }
        var asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return nil }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return nil }
        let bigEndian = asbd.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        if bigEndian { asbd.mFormatFlags &= ~kAudioFormatFlagIsBigEndian }   // swapped by hand below

        let state: SourceState
        if let s = sources[source], Self.same(s.inputASBD, asbd) {
            state = s
        } else {
            var copy = asbd
            guard let inFormat = AVAudioFormat(streamDescription: &copy),
                  let converter = AVAudioConverter(from: inFormat, to: mixFormat) else { return nil }
            state = SourceState(converter: converter, inputASBD: asbd)
            if let old = sources[source] { state.nextPos = old.nextPos }
            sources[source] = state
        }
        let inFormat = state.converter.inputFormat
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        inBuffer.frameLength = AVAudioFrameCount(frames)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames),
                                                                  into: inBuffer.mutableAudioBufferList)
        guard status == noErr else { return nil }
        if bigEndian { Self.swapBytes(inBuffer, bytesPerSample: Int(asbd.mBitsPerChannel / 8)) }

        let capacity = AVAudioFrameCount(Double(frames) * Self.rate / inFormat.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: mixFormat, frameCapacity: capacity) else { return nil }
        let feed = FeedOnce(inBuffer)
        var error: NSError?
        let result = state.converter.convert(to: out, error: &error) { _, outStatus in
            if let b = feed.take() {
                outStatus.pointee = .haveData
                return b
            }
            outStatus.pointee = .noDataNow
            return nil
        }
        guard result != .error, let channel = out.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
    }

    private static func same(_ a: AudioStreamBasicDescription, _ b: AudioStreamBasicDescription) -> Bool {
        a.mSampleRate == b.mSampleRate && a.mFormatFlags == b.mFormatFlags && a.mBitsPerChannel == b.mBitsPerChannel
            && a.mChannelsPerFrame == b.mChannelsPerFrame && a.mBytesPerFrame == b.mBytesPerFrame
    }

    private static func swapBytes(_ buffer: AVAudioPCMBuffer, bytesPerSample: Int) {
        let list = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        for b in list {
            guard let data = b.mData else { continue }
            let bytes = Int(b.mDataByteSize)
            switch bytesPerSample {
            case 2:
                let p = data.assumingMemoryBound(to: UInt16.self)
                for i in 0..<(bytes / 2) { p[i] = p[i].byteSwapped }
            case 4:
                let p = data.assumingMemoryBound(to: UInt32.self)
                for i in 0..<(bytes / 4) { p[i] = p[i].byteSwapped }
            default: break
            }
        }
    }

    /// Sums samples into the mix buffer at an absolute timeline position.
    private func add(_ samples: [Float], at pos: Int) {
        var start = pos - flushedPos
        var src = samples[...]
        if start < 0 {                                   // too late, already written
            src = src.dropFirst(min(-start, src.count))
            start = 0
        }
        guard !src.isEmpty else { return }
        let end = start + src.count
        if end > mix.count { mix.append(contentsOf: repeatElement(0, count: end - mix.count)) }
        var i = start
        for s in src {
            mix[i] = max(-1, min(1, mix[i] + s))
            i += 1
        }
    }

    private func updateLevel(_ samples: [Float]) {
        var sum: Float = 0
        for s in samples { sum += s * s }
        let rms = sqrt(sum / Float(max(samples.count, 1)))
        let db = 20 * log10(Double(max(rms, 1e-6)))
        let target = max(0, min(1, (db + 50) / 50))
        level = target > level ? target : level * 0.7 + target * 0.3
    }

    /// Writes everything older than the lag (or everything) to the AAC writer.
    private func flush(all: Bool) {
        guard let input else { return }
        let upTo = all ? flushedPos + mix.count : min(flushedPos + mix.count, newestPos - Self.flushLag)
        var count = upTo - flushedPos
        guard count > 0 else { return }
        if !input.isReadyForMoreMediaData && !all {
            // Encoder busy: keep the samples, but never more than a few seconds.
            if mix.count > Self.maxBuffered {
                let drop = mix.count - Self.maxBuffered
                mix.removeFirst(drop)
                flushedPos += drop
            }
            return
        }
        if all {
            // Wait briefly for the encoder at the very end.
            var tries = 0
            while !input.isReadyForMoreMediaData && tries < 50 { Thread.sleep(forTimeInterval: 0.02); tries += 1 }
        }
        count = min(count, mix.count)
        if let buffer = makeSampleBuffer(count: count) {
            if !input.append(buffer) { failed = writer?.error?.localizedDescription ?? "Schreiben fehlgeschlagen" }
        }
        mix.removeFirst(count)
        flushedPos += count
    }

    private func makeSampleBuffer(count: Int) -> CMSampleBuffer? {
        if outputFormat == nil {
            var asbd = AudioStreamBasicDescription(mSampleRate: Self.rate, mFormatID: kAudioFormatLinearPCM,
                                                   mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                                   mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                                   mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
            var fmt: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                           magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt)
            outputFormat = fmt
        }
        guard let format = outputFormat else { return nil }
        let bytes = count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == kCMBlockBufferNoErr, let block else { return nil }
        let copied = mix.withUnsafeBytes { raw -> OSStatus in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var sample: CMSampleBuffer?
        let pts = CMTime(value: CMTimeValue(flushedPos), timescale: CMTimeScale(Self.rate))
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block,
                                                                   formatDescription: format, sampleCount: count,
                                                                   presentationTimeStamp: pts, packetDescriptions: nil,
                                                                   sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    private func writeState(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastStateWrite) >= 0.4 else { return }
        lastStateWrite = now
        BroadcastShared.writeState(BroadcastState(active: true, started: started, elapsed: Double(newestPos) / Self.rate,
                                                  level: level, mode: mode, micActive: micActive, updated: now, error: failed))
    }
}

/// Hands one input buffer to AVAudioConverter exactly once.
nonisolated private final class FeedOnce: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}
