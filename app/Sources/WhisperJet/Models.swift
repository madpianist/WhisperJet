import Foundation

/// Audio and video files the engine can read (decoded by ffmpeg; see whisperjet/media.py).
let audioExtensions: Set<String> = ["mp3", "wav", "m4a", "flac", "ogg", "oga", "aac", "wma", "opus", "aif", "aiff", "caf"]
let videoExtensions: Set<String> = [
    "mp4", "mov", "m4v", "mkv", "webm", "avi", "wmv", "mpg", "mpeg", "ts", "mts", "m2ts", "3gp",
]
let mediaExtensions = audioExtensions.union(videoExtensions)

/// How to process one file. The app keeps one set of defaults; a file can override it.
struct JobSettings: Codable, Equatable, Hashable, Sendable {
    enum SpeakerMode: String, Codable, CaseIterable, Identifiable, Sendable {
        case auto, exact, range
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto: "Detect automatically"
            case .exact: "Exactly"
            case .range: "Between"
            }
        }
    }

    /// A Whisper language code ("en", "es", ...), or "auto" to detect it.
    var language = "auto"
    var speakerMode: SpeakerMode = .auto
    var speakers = 2
    var minSpeakers = 2
    var maxSpeakers = 6
    /// "low" | "normal" | "high": how readily a new speaker is opened when the count is not given.
    var sensitivity = "normal"
    var prompt = ""
    var engine = "whisper"
    var model = "large-v3"
    var formats: [String] = ["txt", "srt", "vtt"]
    var separateVocals = false
    var sileroVAD = false
    var numbersAsWords = false

    static let allFormats = ["txt", "srt", "vtt", "json", "rttm"]

    init() {}

    /// Settings saved by an older version lack newer keys; those keep their defaults
    /// instead of failing the whole decode (which would drop the saved queue).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = JobSettings()
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? d.language
        speakerMode = try c.decodeIfPresent(SpeakerMode.self, forKey: .speakerMode) ?? d.speakerMode
        speakers = try c.decodeIfPresent(Int.self, forKey: .speakers) ?? d.speakers
        minSpeakers = try c.decodeIfPresent(Int.self, forKey: .minSpeakers) ?? d.minSpeakers
        maxSpeakers = try c.decodeIfPresent(Int.self, forKey: .maxSpeakers) ?? d.maxSpeakers
        sensitivity = try c.decodeIfPresent(String.self, forKey: .sensitivity) ?? d.sensitivity
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? d.prompt
        engine = try c.decodeIfPresent(String.self, forKey: .engine) ?? d.engine
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? d.model
        formats = try c.decodeIfPresent([String].self, forKey: .formats) ?? d.formats
        separateVocals = try c.decodeIfPresent(Bool.self, forKey: .separateVocals) ?? d.separateVocals
        sileroVAD = try c.decodeIfPresent(Bool.self, forKey: .sileroVAD) ?? d.sileroVAD
        numbersAsWords = try c.decodeIfPresent(Bool.self, forKey: .numbersAsWords) ?? d.numbersAsWords
    }

    /// The engine's Options fields (see whisperjet/pipeline.py).
    func engineOptions() -> [String: Any] {
        var o: [String: Any] = [
            "language": language,
            "engine": engine,
            "model": model,
            "speaker_sensitivity": sensitivity,
            "formats": Self.allFormats.filter { formats.contains($0) || $0 == "json" },
            "separate_vocals": separateVocals,
            "silero_vad": sileroVAD,
            "numbers_as_words": numbersAsWords,
        ]
        let p = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !p.isEmpty { o["initial_prompt"] = p }
        switch speakerMode {
        case .auto: break
        case .exact: o["num_speakers"] = speakers
        case .range:
            o["min_speakers"] = min(minSpeakers, maxSpeakers)
            o["max_speakers"] = max(minSpeakers, maxSpeakers)
        }
        return o
    }

    /// One line: language · speakers · engine · files.
    var summary: String {
        let engineName = engine == "nemotron" ? "Nemotron" : (model == "large-v3-turbo" ? "Whisper turbo" : "Whisper large-v3")
        let files = Self.allFormats.filter { formats.contains($0) }.joined(separator: ", ")
        let lang = language == "auto" ? "Any language" : Languages.name(language)
        return [lang, speakerSummary, engineName, files].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var speakerSummary: String {
        switch speakerMode {
        case .auto: "Auto speakers"
        case .exact: "\(speakers) speakers"
        case .range: "\(min(minSpeakers, maxSpeakers))–\(max(minSpeakers, maxSpeakers)) speakers"
        }
    }
}

/// The languages Whisper can transcribe, by code (mlx_whisper.tokenizer.LANGUAGES).
enum Languages {
    static let codes = [
        "en", "zh", "de", "es", "ru", "ko", "fr", "ja", "pt", "tr", "pl", "ca", "nl", "ar", "sv", "it", "id", "hi",
        "fi", "vi", "he", "uk", "el", "ms", "cs", "ro", "da", "hu", "ta", "no", "th", "ur", "hr", "bg", "lt", "la",
        "mi", "ml", "cy", "sk", "te", "fa", "lv", "bn", "sr", "az", "sl", "kn", "et", "mk", "br", "eu", "is", "hy",
        "ne", "mn", "bs", "kk", "sq", "sw", "gl", "mr", "pa", "si", "km", "sn", "yo", "so", "af", "oc", "ka", "be",
        "tg", "sd", "gu", "am", "yi", "lo", "uz", "fo", "ht", "ps", "tk", "nn", "mt", "sa", "lb", "my", "bo", "tl",
        "mg", "as", "tt", "haw", "ln", "ha", "ba", "jw", "su", "yue",
    ]

    /// Codes Whisper spells differently from the system's language codes.
    private static let systemCode = ["jw": "jv"]

    /// The language's name in the user's language ("English", "Spanish"), else its code.
    static func name(_ code: String) -> String {
        let name = Locale.current.localizedString(forLanguageCode: systemCode[code] ?? code)
        return name.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? code
    }

    /// All codes, ordered by name.
    static let byName: [String] = codes.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
}

struct SpeakerStat: Codable, Hashable, Sendable {
    var speaker: String
    var speakerId: String?
    var turns: Int
    var talkSec: Double

    enum CodingKeys: String, CodingKey {
        case speaker, turns
        case speakerId = "speaker_id"
        case talkSec = "talk_sec"
    }
}

/// What the engine reports for a finished file (the transcript JSON's "meta", plus where files went).
struct JobResult: Codable, Hashable, Sendable {
    var source: String
    var durationSec: Double
    var speakersDetected: Int?
    /// The transcript's language (detected, or as chosen); missing in transcripts made before detection existed.
    var language: String?
    var speakers: [SpeakerStat]
    var speedXRealtime: Double?
    var outDir: String?
    var outputs: [String]?

    enum CodingKeys: String, CodingKey {
        case source, speakers, outputs, language
        case durationSec = "duration_sec"
        case speakersDetected = "speakers_detected"
        case speedXRealtime = "speed_x_realtime"
        case outDir = "out_dir"
    }
}

/// One JSON line from `whisperjet worker`.
struct EngineEvent: Decodable, Sendable {
    var event: String
    var id: String?
    var stage: String?
    var label: String?
    var stageProgress: Double?
    var progress: Double?
    var detail: String?
    var durationSec: Double?
    var error: String?
    var elapsedSec: Double?
    var result: JobResult?

    enum CodingKeys: String, CodingKey {
        case event, id, stage, label, progress, detail, error, result
        case stageProgress = "stage_progress"
        case durationSec = "duration_sec"
        case elapsedSec = "elapsed_sec"
    }
}

/// `whisperjet doctor` output.
struct SetupReport: Decodable, Sendable {
    struct Check: Decodable, Identifiable, Sendable {
        var id: String
        var title: String
        var ok: Bool
        var detail: String
        var fix: String
        var required: Bool
    }

    var version: String
    var ok: Bool
    var engines: [String]
    var checks: [Check]
}

/// A transcript as written by the engine (only what the app shows).
struct Transcript: Decodable, Sendable {
    struct Turn: Decodable, Identifiable, Sendable {
        var speaker: String
        var speakerId: String?
        var start: Double
        var end: Double
        var text: String
        var id: Double { start }

        enum CodingKeys: String, CodingKey {
            case speaker, start, end, text
            case speakerId = "speaker_id"
        }
    }

    struct Meta: Decodable, Sendable {
        var source: String
        var durationSec: Double
        var speakers: [SpeakerStat]?
        var speedXRealtime: Double?

        enum CodingKeys: String, CodingKey {
            case source, speakers
            case durationSec = "duration_sec"
            case speedXRealtime = "speed_x_realtime"
        }
    }

    var meta: Meta
    var turns: [Turn]

    static func load(_ url: URL) throws -> Transcript {
        try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: url))
    }
}

enum JobStatus: Equatable, Sendable {
    case pending
    case running
    case done
    case failed(String)
    case cancelled

    var isFinished: Bool {
        switch self {
        case .done, .failed, .cancelled: true
        default: false
        }
    }
}

struct JobItem: Identifiable, Equatable, Sendable {
    let id: UUID
    var url: URL
    var settings: JobSettings?
    var status: JobStatus = .pending
    var durationSec: Double?
    var outDir: URL?
    var stage: String?
    var stageLabel: String?
    var stageDetail: String?
    var progress: Double = 0
    var startedAt: Date?
    var finishedAt: Date?
    var result: JobResult?
    /// True when the result was found on disk from an earlier run rather than produced now.
    var fromEarlierRun = false
    /// Bumped when the transcript files change (speakers renamed).
    var revision = 0

    init(url: URL, settings: JobSettings? = nil) {
        id = UUID()
        self.url = url
        self.settings = settings
    }

    var name: String { url.lastPathComponent }
    var isVideo: Bool { videoExtensions.contains(url.pathExtension.lowercased()) }
    var stem: String { url.deletingPathExtension().lastPathComponent }

    var transcriptJSON: URL? {
        guard let dir = outDir else { return nil }
        return dir.appendingPathComponent("\(stem).json")
    }

    /// What to open in the review window: the source and its subtitles (SRT, else WebVTT).
    var reviewTarget: ReviewTarget? {
        guard status == .done, let subs = output("srt") ?? output("vtt") else { return nil }
        return ReviewTarget(media: url, subtitles: subs)
    }

    func output(_ ext: String) -> URL? {
        guard let dir = outDir else { return nil }
        let u = dir.appendingPathComponent("\(stem).\(ext)")
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }
}

func formatDuration(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) }
    return String(format: "%d:%02d", s / 60, s % 60)
}

func formatETA(_ seconds: Double) -> String {
    if seconds < 60 { return "less than a minute" }
    let m = Int((seconds / 60).rounded())
    if m < 60 { return "about \(m) min" }
    return String(format: "about %d h %02d min", m / 60, m % 60)
}
