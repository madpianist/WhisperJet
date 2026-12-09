import Foundation

/// One subtitle cue, read from an SRT or WebVTT file.
struct Cue: Identifiable, Hashable, Sendable {
    var id: Int
    var start: Double
    var end: Double
    /// From WhisperJet's "[Speaker] text" lines, or a WebVTT voice tag (<v Speaker>).
    var speaker: String?
    var text: String
}

enum Subtitles {
    static let extensions: Set<String> = ["srt", "vtt"]

    struct ParseError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    static func load(_ url: URL) throws -> [Cue] {
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw ParseError(message: "\(url.lastPathComponent) is not a text file.")
        }
        let cues = parse(text)
        if cues.isEmpty, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ParseError(message: "\(url.lastPathComponent) has no subtitles in SRT or WebVTT format.")
        }
        return cues
    }

    /// Parses SRT and WebVTT. Blocks without a "-->" timing line (the WEBVTT header, NOTE,
    /// STYLE) are skipped, as are cues whose times can't be read.
    static func parse(_ text: String) -> [Cue] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        var cues: [Cue] = []
        for block in normalized.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let t = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            if lines[0].hasPrefix("NOTE") { continue }
            let parts = lines[t].components(separatedBy: "-->")
            guard parts.count == 2, let start = time(parts[0]),
                  let end = time(parts[1].split(separator: " ", omittingEmptySubsequences: true).first.map(String.init) ?? "")
            else { continue }
            let body = lines[(t + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            let (speaker, rest) = splitSpeaker(body)
            cues.append(Cue(id: 0, start: start, end: max(end, start), speaker: speaker, text: clean(rest)))
        }
        cues.sort { ($0.start, $0.end) < ($1.start, $1.end) }
        for i in cues.indices { cues[i].id = i }
        return cues
    }

    /// "01:02:03,456", "01:02:03.456", "02:03.456" (WebVTT without hours) -> seconds.
    static func time(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let fields = s.split(separator: ":")
        guard (2...3).contains(fields.count) else { return nil }
        var total = 0.0
        for f in fields {
            guard let v = Double(f), v >= 0 else { return nil }
            total = total * 60 + v
        }
        return total
    }

    private static func splitSpeaker(_ text: String) -> (String?, String) {
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            let name = text[text.index(after: text.startIndex)..<close].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !name.contains("\n") {
                return (name, String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces))
            }
        }
        if text.hasPrefix("<v"), let close = text.firstIndex(of: ">") {
            var name = String(text[text.index(text.startIndex, offsetBy: 2)..<close])
            if name.hasPrefix(".") { name = String(name.drop { $0 != " " }) }  // <v.loud Ana>
            name = name.trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { return (name, String(text[text.index(after: close)...])) }
        }
        return (nil, text)
    }

    /// Drops markup a plain view can't show: HTML-style tags (<i>, </v>) and ASS overrides ({\an8}).
    private static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: #"<[^>\n]*>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\{\\[^}\n]*\}"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The cue showing at `time`, if any (cues are sorted by start; the latest starting one wins).
    static func index(at time: Double, in cues: [Cue]) -> Int? {
        var lo = 0, hi = cues.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if cues[mid].start <= time { lo = mid + 1 } else { hi = mid }
        }
        var i = lo - 1
        while i >= 0 {
            if cues[i].end > time { return i }
            // An earlier, longer cue may still be showing; look back a little.
            if lo - i > 8 { break }
            i -= 1
        }
        return nil
    }

    /// Speakers in order of first appearance.
    static func speakers(in cues: [Cue]) -> [String] {
        var seen = Set<String>()
        return cues.compactMap(\.speaker).filter { seen.insert($0).inserted }
    }
}

/// Format seconds as 0:01:02.345, for checking subtitle timing.
func formatPrecise(_ seconds: Double) -> String {
    let ms = Int((max(0, seconds) * 1000).rounded())
    return String(format: "%d:%02d:%02d.%03d", ms / 3_600_000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
}
