import AVFoundation
import Observation

/// Plays the source audio from a given time, so a speaker or a line can be checked by ear.
@MainActor
@Observable
final class Player {
    private(set) var url: URL?
    private(set) var isPlaying = false
    private(set) var time: Double = 0
    private var player: AVPlayer?
    private var observer: Any?
    private var stopAt: Double?

    /// Play `url` from `start`; stops by itself at `end` when given.
    func play(_ url: URL, from start: Double, until end: Double? = nil) {
        if self.url != url || player == nil {
            if let o = observer { player?.removeTimeObserver(o) }
            let p = AVPlayer(url: url)
            observer = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main) {
                [weak self] t in
                MainActor.assumeIsolated { self?.tick(t.seconds) }
            }
            player = p
            self.url = url
        }
        stopAt = end
        player?.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player?.play()
        isPlaying = true
        time = start
    }

    func toggle() {
        guard let p = player else { return }
        if isPlaying { p.pause() } else { stopAt = nil; p.play() }
        isPlaying.toggle()
    }

    func stop() {
        player?.pause()
        isPlaying = false
        stopAt = nil
    }

    private func tick(_ t: Double) {
        guard t.isFinite else { return }
        time = t
        if let end = stopAt, t >= end { stop() }
        if let p = player, p.rate == 0, isPlaying, stopAt == nil,
           let d = p.currentItem?.duration.seconds, d.isFinite, t >= d - 0.3
        {
            isPlaying = false
        }
    }
}
