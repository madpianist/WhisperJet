import AVFoundation
import CryptoKit
import Foundation

/// Makes any file the engine can read playable in the app.
///
/// AVFoundation plays MP4, MOV, M4V, MP3, WAV, M4A and friends directly. Others (MKV,
/// WebM, AVI, OGG, Opus, WMA) get a preview copy made with ffmpeg: rewrapped as MP4
/// when the codecs allow it (seconds), otherwise converted (H.264 with the Mac's video
/// encoder, AAC audio). Copies are kept in ~/Library/Caches/WhisperJet/Previews.
enum MediaPreview {
    struct Info: Sendable {
        var url: URL
        var hasVideo: Bool
    }

    /// The URL to play for `source` (itself, or a preview copy made now or earlier).
    static func playable(_ source: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> Info {
        if let info = await nativeInfo(source) { return info }
        let cached = cacheURL(for: source)
        for ext in ["mp4", "m4a"] {
            let u = cached.appendingPathExtension(ext)
            if FileManager.default.fileExists(atPath: u.path), let info = await nativeInfo(u) { return info }
        }
        return try await convert(source, to: cached, progress: progress)
    }

    /// Only a preview copy that already exists (for quick playback where converting isn't wanted).
    static func existingPlayable(_ source: URL) -> URL? {
        let cached = cacheURL(for: source)
        return ["mp4", "m4a"].map { cached.appendingPathExtension($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Info for a file AVFoundation can play as is, or nil.
    static func nativeInfo(_ url: URL) async -> Info? {
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true,
              let tracks = try? await asset.load(.tracks)
        else { return nil }
        var hasAudio = false, hasVideo = false
        for t in tracks where (try? await t.load(.isPlayable)) == true {
            if t.mediaType == .audio { hasAudio = true }
            if t.mediaType == .video { hasVideo = true }
        }
        return hasAudio || hasVideo ? Info(url: url, hasVideo: hasVideo) : nil
    }

    static var cacheDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhisperJet/Previews")
    }

    /// Keyed by path, size and modification date, so an edited file gets a new copy.
    private static func cacheURL(for source: URL) -> URL {
        let attrs = try? FileManager.default.attributesOfItem(atPath: source.path)
        let size = (attrs?[.size] as? Int) ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(source.standardizedFileURL.path)|\(size)|\(mtime)"
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent("\(source.deletingPathExtension().lastPathComponent)-\(hash)")
    }

    // MARK: - ffmpeg

    private struct Probe: Decodable {
        struct Stream: Decodable {
            var codecType: String?
            var codecName: String?
            enum CodingKeys: String, CodingKey {
                case codecType = "codec_type"
                case codecName = "codec_name"
            }
        }

        struct Format: Decodable { var duration: String? }
        var streams: [Stream]
        var format: Format?
    }

    private static func convert(_ source: URL, to base: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> Info {
        let probeData = try await run(tool: "ffprobe", [
            "-v", "error", "-show_entries", "stream=codec_type,codec_name:format=duration", "-of", "json", source.path,
        ])
        guard let probe = try? JSONDecoder().decode(Probe.self, from: probeData) else {
            throw Engine.Failure(message: "Can't read \(source.lastPathComponent).")
        }
        // Attached cover art shows up as a video stream (mjpeg/png); it isn't a picture to watch.
        let videoIndex = probe.streams.firstIndex {
            $0.codecType == "video" && !["mjpeg", "png", "bmp"].contains($0.codecName ?? "")
        }
        let video = videoIndex.map { probe.streams[$0] }
        let audio = probe.streams.first { $0.codecType == "audio" }
        guard video != nil || audio != nil else {
            throw Engine.Failure(message: "\(source.lastPathComponent) has no audio or video to play.")
        }
        let duration = Double(probe.format?.duration ?? "") ?? 0
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let target = base.appendingPathExtension(video != nil ? "mp4" : "m4a")
        let partial = cacheDir.appendingPathComponent(".partial-\(UUID().uuidString).\(target.pathExtension)")
        defer { try? FileManager.default.removeItem(at: partial) }

        var args = ["-nostdin", "-y", "-v", "error", "-progress", "pipe:1", "-nostats", "-i", source.path]
        args += ["-map", "0:a:0?"]
        if let v = video, let vi = videoIndex {
            args += ["-map", "0:\(vi)"]
            switch v.codecName {
            case "h264": args += ["-c:v", "copy"]
            case "hevc": args += ["-c:v", "copy", "-tag:v", "hvc1"]
            default: args += ["-c:v", "h264_videotoolbox", "-b:v", "4M", "-pix_fmt", "yuv420p"]
            }
        }
        if let a = audio {
            args += ["aac", "mp3", "alac"].contains(a.codecName ?? "") ? ["-c:a", "copy"] : ["-c:a", "aac", "-b:a", "192k"]
        }
        args += ["-sn", "-dn", "-movflags", "+faststart", partial.path]
        do {
            try await runFFmpeg(args, duration: duration, progress: progress)
        } catch {
            // Copying a stream can fail on odd files; convert everything instead.
            var full = ["-nostdin", "-y", "-v", "error", "-progress", "pipe:1", "-nostats", "-i", source.path]
            full += videoIndex.map { ["-map", "0:\($0)", "-c:v", "h264_videotoolbox", "-b:v", "4M", "-pix_fmt", "yuv420p"] } ?? ["-vn"]
            full += ["-map", "0:a:0?", "-c:a", "aac", "-b:a", "192k", "-sn", "-dn", "-movflags", "+faststart", partial.path]
            try await runFFmpeg(full, duration: duration, progress: progress)
        }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: partial, to: target)
        guard let info = await nativeInfo(target) else {
            try? FileManager.default.removeItem(at: target)
            throw Engine.Failure(message: "Couldn't make a playable copy of \(source.lastPathComponent).")
        }
        return info
    }

    private static func runFFmpeg(_ args: [String], duration: Double, progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await run(tool: "ffmpeg", args) { line in
            // -progress lines: out_time_us=12345678
            guard duration > 0, line.hasPrefix("out_time_us="), let us = Double(line.dropFirst(12)) else { return }
            progress(min(1, max(0, us / 1_000_000 / duration)))
        }
    }

    static func toolURL(_ name: String) -> URL? {
        let path = Engine.environment["PATH"] ?? ""
        return path.split(separator: ":").map { URL(fileURLWithPath: String($0)).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Run a tool to completion; returns stdout. `onLine` sees stdout lines as they arrive.
    private static func run(tool: String, _ args: [String], onLine: (@Sendable (String) -> Void)? = nil) async throws -> Data {
        guard let exe = toolURL(tool) else {
            throw Engine.Failure(message: "\(tool) not found. Install it with Homebrew: brew install ffmpeg")
        }
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        p.environment = Engine.environment
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        let outData = DataBox(), errData = DataBox()
        let lines = onLine.map { cb in LineSplitter { cb($0) } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                out.fileHandleForReading.readabilityHandler = { h in
                    let d = h.availableData
                    outData.append(d)
                    lines?.feed(d)
                }
                err.fileHandleForReading.readabilityHandler = { h in errData.append(h.availableData) }
                p.terminationHandler = { proc in
                    out.fileHandleForReading.readabilityHandler = nil
                    err.fileHandleForReading.readabilityHandler = nil
                    outData.append(out.fileHandleForReading.readDataToEndOfFile())
                    errData.append(err.fileHandleForReading.readDataToEndOfFile())
                    if proc.terminationStatus == 0 {
                        cont.resume(returning: outData.data)
                    } else {
                        let text = String(decoding: errData.data, as: UTF8.self)
                        let last = text.split(separator: "\n").suffix(3).joined(separator: "\n")
                        cont.resume(throwing: Engine.Failure(message: last.isEmpty ? "\(tool) failed" : last))
                    }
                }
                do { try p.run() } catch { cont.resume(throwing: error) }
            }
        } onCancel: {
            p.terminate()
        }
    }
}
