import AVFoundation
import Observation

/// One shared player for the whole app – starting another recording stops the previous one.
@Observable
final class AudioPlayer {
    static let shared = AudioPlayer()

    private(set) var base: String?
    private(set) var isPlaying = false
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    private(set) var hasStarted = false

    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var stopAt: Double?

    private init() {}

    func isCurrent(_ base: String) -> Bool { self.base == base }

    /// Load (without playing) so the detail page can show the duration.
    func prepare(_ base: String) {
        guard self.base != base else { return }
        load(base)
    }

    private func load(_ base: String) {
        stop()
        guard let url = RecordingLibrary.audioURL(base) else { return }
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        self.player = player
        self.base = base
        position = 0
        hasStarted = false
        duration = RecordingLibrary.readMeta(base)?.durationSeconds ?? 0
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 5), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.position = CMTimeGetSeconds(time)
                if let stopAt = self.stopAt, self.position >= stopAt { self.pause(); self.stopAt = nil }
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isPlaying = false
                self?.player?.seek(to: .zero)
            }
        }
        Task {
            if let d = try? await item.asset.load(.duration), CMTimeGetSeconds(d).isFinite, self.base == base {
                duration = CMTimeGetSeconds(d)
            }
        }
    }

    func toggle(_ base: String) {
        if self.base != base { load(base) }
        isPlaying ? pause() : play()
    }

    func play() {
        player?.play()
        isPlaying = player != nil
        hasStarted = hasStarted || isPlaying
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    /// Play `base` from `seconds`; optionally stop at `until` (task excerpts).
    func play(_ base: String, from seconds: Double, until: Double? = nil) {
        if self.base != base { load(base) }
        seek(seconds)
        stopAt = until
        play()
    }

    func seek(_ seconds: Double) {
        let s = max(0, min(seconds, duration > 0 ? duration : seconds))
        player?.seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        position = s
    }

    func skip(_ delta: Double) { seek(position + delta) }

    func stop() {
        player?.pause()
        if let observer { player?.removeTimeObserver(observer) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        observer = nil
        endObserver = nil
        player = nil
        base = nil
        isPlaying = false
        position = 0
        stopAt = nil
    }
}
