import AVFoundation
import Foundation
import Observation

/// What a review window shows: a video or audio file and the subtitles to check against it.
struct ReviewTarget: Codable, Hashable, Sendable {
    var media: URL
    var subtitles: URL?

    /// Make a target from files the user picked or dropped: a media file, a subtitle file, or both.
    /// The missing half is looked for next to the other one (same name), in WhisperJet's output
    /// folder, or, for WhisperJet subtitles, in the transcript's record of its source.
    @MainActor
    static func from(_ urls: [URL]) -> ReviewTarget? {
        let media = urls.first { mediaExtensions.contains($0.pathExtension.lowercased()) }
        let subs = urls.first { Subtitles.extensions.contains($0.pathExtension.lowercased()) }
        if let media { return ReviewTarget(media: media, subtitles: subs ?? subtitles(for: media)) }
        if let subs, let media = self.media(for: subs) { return ReviewTarget(media: media, subtitles: subs) }
        return nil
    }

    @MainActor
    static func subtitles(for media: URL) -> URL? {
        let fm = FileManager.default
        let stem = media.deletingPathExtension().lastPathComponent
        let dir = media.deletingLastPathComponent()
        var dirs = [dir, dir.appendingPathComponent(stem)]
        if let out = AppModel.shared.outputFolder { dirs.append(out.appendingPathComponent(stem)) }
        for d in dirs {
            for ext in ["srt", "vtt"] {
                let u = d.appendingPathComponent("\(stem).\(ext)")
                if fm.fileExists(atPath: u.path) { return u }
            }
        }
        // "clip.en.srt" and similar, next to the media.
        let siblings = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return siblings.sorted { $0.lastPathComponent < $1.lastPathComponent }.first {
            Subtitles.extensions.contains($0.pathExtension.lowercased()) && $0.lastPathComponent.hasPrefix(stem + ".")
        }
    }

    static func media(for subtitles: URL) -> URL? {
        let fm = FileManager.default
        let stem = subtitles.deletingPathExtension().lastPathComponent
        let dir = subtitles.deletingLastPathComponent()
        // WhisperJet output: <stem>.json beside the subtitles records the source file.
        let json = dir.appendingPathComponent("\(stem).json")
        if let meta = try? AppModel.readMeta(json), fm.fileExists(atPath: meta.source) {
            return URL(fileURLWithPath: meta.source)
        }
        let siblings = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let bases = [stem, (stem as NSString).deletingPathExtension]  // clip.en.srt -> clip
        return siblings.sorted { $0.lastPathComponent < $1.lastPathComponent }.first {
            mediaExtensions.contains($0.pathExtension.lowercased())
                && bases.contains($0.deletingPathExtension().lastPathComponent)
        }
    }
}

/// Plays one file and keeps its subtitles in step with it.
@MainActor
@Observable
final class ReviewModel {
    enum Phase: Equatable {
        case opening
        case converting(Double)
        case ready
        case failed(String)
    }

    let media: URL
    private(set) var subtitlesURL: URL?
    private(set) var phase: Phase = .opening
    private(set) var hasVideo = false
    private(set) var cues: [Cue] = []
    /// Speaker order for colors: the transcript's order when there is one, else first appearance.
    private(set) var speakers: [String] = []
    private(set) var subtitleError: String?
    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    private(set) var isPlaying = false
    /// The cue on screen now (stored, so views that only show it don't redraw 30 times a second).
    private(set) var currentIndex: Int?
    var rate: Float = 1 {
        didSet {
            player.defaultRate = rate
            if isPlaying { player.rate = rate }
        }
    }

    let player = AVPlayer()
    private var observer: Any?
    private var watcher: Task<Void, Never>?
    private var subtitlesStamp: Date?

    init(_ target: ReviewTarget) {
        media = target.media
        subtitlesURL = target.subtitles
        player.actionAtItemEnd = .pause
    }

    var currentCue: Cue? { currentIndex.map { cues[$0] } }

    func color(for speaker: String?) -> Int? {
        speaker.flatMap { speakers.firstIndex(of: $0) }
    }

    // MARK: - Opening

    func open() async {
        if let url = subtitlesURL { loadSubtitles(url) }
        watchSubtitles()
        do {
            let info = try await MediaPreview.playable(media) { [weak self] p in
                onMain { self?.phase = .converting(p) }
            }
            if Task.isCancelled { return }
            hasVideo = info.hasVideo
            let item = AVPlayerItem(url: info.url)
            player.replaceCurrentItem(with: item)
            if let d = try? await item.asset.load(.duration), d.isNumeric { duration = d.seconds }
            if duration <= 0, let last = cues.last { duration = last.end }
            observer = player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 30), queue: .main
            ) { [weak self] t in
                MainActor.assumeIsolated { self?.tick(t.seconds) }
            }
            phase = .ready
        } catch is CancellationError {
            return
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func close() {
        player.pause()
        if let o = observer { player.removeTimeObserver(o) }
        observer = nil
        watcher?.cancel()
        watcher = nil
    }

    // MARK: - Subtitles

    func loadSubtitles(_ url: URL) {
        subtitlesURL = url
        subtitlesStamp = Self.stamp(url)
        do {
            cues = try Subtitles.load(url)
            subtitleError = nil
        } catch {
            cues = []
            subtitleError = error.localizedDescription
        }
        speakers = speakerOrder(for: url)
        if duration <= 0, let last = cues.last { duration = last.end }
        updateCurrent()
    }

    private func speakerOrder(for url: URL) -> [String] {
        let json = url.deletingPathExtension().appendingPathExtension("json")
        var order = ((try? AppModel.readMeta(json))?.speakers ?? []).map(\.speaker)
        for s in Subtitles.speakers(in: cues) where !order.contains(s) { order.append(s) }
        return order
    }

    /// Reload the subtitles when the file changes (speakers renamed, or edited in a text editor).
    private func watchSubtitles() {
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let url = self.subtitlesURL else { continue }
                let s = Self.stamp(url)
                if s != self.subtitlesStamp { self.loadSubtitles(url) }
            }
        }
    }

    private static func stamp(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    // MARK: - Playback

    private func tick(_ t: Double) {
        guard t.isFinite else { return }
        time = t
        isPlaying = player.rate != 0
        updateCurrent()
    }

    private func updateCurrent() {
        let i = Subtitles.index(at: time, in: cues)
        if i != currentIndex { currentIndex = i }
    }

    func togglePlay() {
        guard phase == .ready else { return }
        if isPlaying {
            player.pause()
        } else {
            if duration > 0, time >= duration - 0.05 { seek(to: 0) }
            player.playImmediately(atRate: rate)
        }
        isPlaying.toggle()
    }

    /// Seek exactly (precise) or to the nearest quick point (while scrubbing).
    func seek(to t: Double, precise: Bool = true) {
        let target = min(max(0, t), duration > 0 ? duration : t)
        time = target
        updateCurrent()
        let tolerance = precise ? CMTime.zero : CMTime(seconds: 0.25, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 90_000), toleranceBefore: tolerance, toleranceAfter: tolerance)
    }

    func skip(_ seconds: Double) { seek(to: time + seconds) }

    /// Jump to the start of a cue and show it (a millisecond in, so rounding can't land just before it).
    func show(_ cue: Cue) { seek(to: min(cue.start + 0.001, cue.end)) }

    func previousCue() {
        // Within the first moment of a cue, go to the one before it; otherwise to this cue's start.
        if let c = cues.last(where: { $0.start < time - 0.4 }) { show(c) } else { seek(to: 0) }
    }

    func nextCue() {
        if let c = cues.first(where: { $0.start > time + 0.01 }) { show(c) }
    }
}
