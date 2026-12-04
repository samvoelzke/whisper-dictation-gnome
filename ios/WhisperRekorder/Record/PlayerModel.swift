import AVFoundation
import Observation

/// Playback of one recording (local file or downloaded from the hub).
@Observable
final class PlayerModel {
    private(set) var isPlaying = false
    private(set) var current: Double = 0
    private(set) var duration: Double = 0
    private(set) var loading = false
    private(set) var ready = false
    private(set) var error: String?
    var rate: Float = 1 {
        didSet { if isPlaying { player?.rate = rate } }
    }

    private var player: AVPlayer?
    private var observer: Any?
    private var endObserver: NSObjectProtocol?
    private var pendingSeek: Double?
    private var pendingPlay = false

    private var resolver: (() async throws -> URL)?

    /// Remembers where the audio comes from; downloads only when needed (or right away with `autoload`).
    func prepare(autoload: Bool, _ resolve: @escaping () async throws -> URL) {
        resolver = resolve
        if autoload { loadIfNeeded() }
    }

    func load(_ resolve: @escaping () async throws -> URL) { prepare(autoload: true, resolve) }

    private func loadIfNeeded() {
        guard player == nil, !loading, let resolver else { return }
        loading = true
        error = nil
        Task {
            do {
                let url = try await resolver()
                self.attach(url)
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                self.pendingPlay = false
            }
            self.loading = false
        }
    }

    private func attach(_ url: URL) {
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        self.player = player
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { time in
            MainActor.assumeIsolated { [weak self] in
                guard let self else { return }
                self.current = CMTimeGetSeconds(time)
                if let d = self.player?.currentItem?.duration, d.isNumeric { self.duration = CMTimeGetSeconds(d) }
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { _ in
            MainActor.assumeIsolated { [weak self] in
                self?.isPlaying = false
                self?.player?.seek(to: .zero)
            }
        }
        Task {
            if let d = try? await item.asset.load(.duration), d.isNumeric { self.duration = CMTimeGetSeconds(d) }
            self.ready = true
            if let s = self.pendingSeek { self.seek(s); self.pendingSeek = nil }
            if self.pendingPlay { self.pendingPlay = false; self.play() }
        }
    }

    func play() {
        guard let player else { pendingPlay = true; loadIfNeeded(); return }
        guard !RecorderModel.shared.isActive else {
            error = "Während einer Aufnahme ist die Wiedergabe aus."
            return
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        player.playImmediately(atRate: rate)
        isPlaying = true
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func toggle() { isPlaying ? pause() : play() }

    func seek(_ seconds: Double) {
        guard let player, ready else { pendingSeek = seconds; loadIfNeeded(); return }
        let t = max(0, duration > 0 ? min(seconds, duration) : seconds)
        current = t
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Tap on a timestamp: jump there and play.
    func play(from seconds: Double) {
        seek(seconds)
        play()
    }

    func skip(_ delta: Double) { seek(current + delta) }

    func stop() {
        pause()
        if let observer { player?.removeTimeObserver(observer) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        observer = nil
        endObserver = nil
        player = nil
        ready = false
    }
}
