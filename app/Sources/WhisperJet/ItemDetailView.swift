import SwiftUI

let speakerPalette: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .brown, .indigo, .red, .mint]

struct ItemDetailView: View {
    @Environment(AppModel.self) private var model
    let id: UUID
    @State private var player = Player()
    @State private var editSettings = false

    private var item: JobItem? { model.items.first { $0.id == id } }

    var body: some View {
        if let item {
            VStack(spacing: 0) {
                DetailHeader(item: item)
                Divider()
                switch item.status {
                case .done:
                    if editSettings {
                        settingsPane(item, intro: "Change the settings, then run this file again. Steps whose settings didn't change are reused, so it's quicker.")
                    } else {
                        ResultView(item: item, player: player)
                    }
                case .running:
                    RunningView(item: item)
                default:
                    settingsPane(item, intro: nil)
                }
            }
            .toolbar {
                if item.status == .done {
                    ToolbarItem {
                        Toggle(isOn: $editSettings) {
                            Label("Settings", systemImage: "slider.horizontal.3")
                        }
                        .help("Change settings and run again")
                    }
                }
            }
            .onDisappear { player.stop() }
        }
    }

    @ViewBuilder
    private func settingsPane(_ item: JobItem, intro: String?) -> some View {
        Form {
            if case .failed(let msg) = item.status {
                Section {
                    Label {
                        Text(msg).textSelection(.enabled)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    }
                    HStack {
                        Button("Try Again") { model.runAgain([item.id]) }
                        OpenLogLink()
                    }
                }
            }
            if let intro {
                Section {
                    Text(intro).foregroundStyle(.secondary)
                    HStack {
                        Button("Run Again") {
                            editSettings = false
                            model.runAgain([item.id])
                        }
                        .keyboardShortcut(.defaultAction)
                        Button("Cancel") { editSettings = false }
                    }
                }
            }
            Section {
                Toggle("Use the default settings", isOn: usesDefaults(item))
                if item.settings == nil {
                    LabeledContent("Defaults") {
                        Text(model.defaults.summary).foregroundStyle(.secondary)
                    }
                    Text("Change the defaults in WhisperJet › Settings (⌘,), or turn this off to give this file its own settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if item.settings != nil {
                JobSettingsForm(settings: settingsBinding(item))
            } else {
                // The prompt is per interview, so offer it even with default settings.
                Section {
                    TextField("Names and places", text: promptBinding(item), prompt: Text("Entrevista con Ana Gómez en Mérida, Yucatán."), axis: .vertical)
                        .lineLimit(2...4)
                        .labelsHidden()
                } header: {
                    Text("Names and places")
                } footer: {
                    FormFooter("Helps spell names, places and terms correctly. Typing here gives this file its own settings.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private func usesDefaults(_ item: JobItem) -> Binding<Bool> {
        Binding(
            get: { item.settings == nil },
            set: { on in
                model.update(id) { $0.settings = on ? nil : model.defaults }
                model.saveQueue()
            }
        )
    }

    private func settingsBinding(_ item: JobItem) -> Binding<JobSettings> {
        Binding(
            get: { model.items.first { $0.id == id }?.settings ?? model.defaults },
            set: { s in
                model.update(id) { $0.settings = s }
                model.saveQueue()
            }
        )
    }

    private func promptBinding(_ item: JobItem) -> Binding<String> {
        Binding(
            get: { model.settings(for: item).prompt },
            set: { text in
                model.update(id) {
                    var s = $0.settings ?? model.defaults
                    s.prompt = text
                    $0.settings = s
                }
                model.saveQueue()
            }
        )
    }
}

private struct OpenLogLink: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Show Log") { openWindow(id: "log") }
    }
}

// MARK: - Header

/// Opens the review window: the source played with its subtitles underneath, in sync.
struct ReviewButton: View {
    @Environment(\.openWindow) private var openWindow
    let item: JobItem

    var body: some View {
        Button {
            if let t = item.reviewTarget { openWindow(id: "review", value: t) }
        } label: {
            Label("Review", systemImage: item.isVideo ? "play.rectangle" : "captions.bubble")
        }
        .disabled(item.reviewTarget == nil)
        .help(item.reviewTarget == nil
            ? "Needs SRT or VTT subtitles: turn them on in the settings and run again"
            : "Play the \(item.isVideo ? "video" : "audio") with its subtitles underneath, to check them")
    }
}

private struct DetailHeader: View {
    @Environment(AppModel.self) private var model
    let item: JobItem

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: item.isVideo ? "film" : "waveform")
                .font(.system(size: 22))
                .foregroundStyle(.secondary)
                .frame(width: 40, height: 40)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if item.status == .done {
                ReviewButton(item: item)
                if let txt = item.output("txt") {
                    Button("Open Transcript") { NSWorkspace.shared.open(txt) }
                }
                Menu("Open") {
                    ForEach(["txt", "srt", "vtt", "json", "rttm"], id: \.self) { ext in
                        if let u = item.output(ext) {
                            Button(u.lastPathComponent) { NSWorkspace.shared.open(u) }
                        }
                    }
                }
                .fixedSize()
            }
            if let dir = item.outDir, FileManager.default.fileExists(atPath: dir.path) {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([item.output("txt") ?? dir])
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var subtitle: String {
        var parts: [String] = []
        if let d = item.durationSec { parts.append(formatDuration(d)) }
        if let dir = item.outDir {
            parts.append("→ " + (dir.path as NSString).abbreviatingWithTildeInPath)
        } else if let root = model.outputFolder {
            parts.append("→ " + ((root.appendingPathComponent(item.stem).path) as NSString).abbreviatingWithTildeInPath)
        }
        return parts.joined(separator: "   ")
    }
}

// MARK: - Running

private struct RunningView: View {
    @Environment(AppModel.self) private var model
    let item: JobItem

    private var stages: [String] {
        let detect = model.settings(for: item).language == "auto"
        return ["diarization"] + (detect ? ["language"] : []) + ["asr", "alignment", "second_pass", "writing"]
    }
    private let stageTitles = [
        "diarization": "Find speakers", "language": "Detect the language", "asr": "Transcribe", "alignment": "Time words",
        "second_pass": "Check for skipped speech", "writing": "Write files",
    ]

    var body: some View {
        VStack(spacing: 22) {
            Spacer()
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                VStack(spacing: 10) {
                    Text(item.stageLabel ?? "Starting…")
                        .font(.title2.weight(.semibold))
                    ProgressView(value: item.progress)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: 420)
                    Text(timeLine(now: ctx.date))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(stages, id: \.self) { s in
                    HStack(spacing: 8) {
                        stageIcon(s).frame(width: 16)
                        Text(stageTitles[s] ?? s)
                            .foregroundStyle(state(s) == 0 ? .secondary : .primary)
                        if s == item.stage, item.stageDetail == "cached" {
                            Text("from earlier run").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(16)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            Button("Cancel", role: .cancel) { model.cancel(item.id) }
            Spacer()
        }
        .padding(30)
        .frame(maxWidth: .infinity)
    }

    /// 0 = not reached, 1 = in progress, 2 = done
    private func state(_ s: String) -> Int {
        guard let cur = item.stage, let ci = stages.firstIndex(of: cur) else { return 0 }
        guard let si = stages.firstIndex(of: s) else { return 0 }
        return si < ci ? 2 : (si == ci ? 1 : 0)
    }

    @ViewBuilder
    private func stageIcon(_ s: String) -> some View {
        switch state(s) {
        case 2: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case 1: ProgressView().controlSize(.mini)
        default: Image(systemName: "circle").foregroundStyle(.tertiary)
        }
    }

    private func timeLine(now: Date) -> String {
        var parts: [String] = []
        if let start = item.startedAt { parts.append("Elapsed \(formatDuration(now.timeIntervalSince(start)))") }
        if let r = model.remaining(item, now: now) { parts.append(formatETA(r) + " left") }
        parts.append("\(Int((item.progress * 100).rounded()))%")
        return parts.joined(separator: " · ")
    }
}

// MARK: - Result

private struct ResultView: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    let player: Player
    @State private var transcript: Transcript?
    @State private var loadError: String?
    /// What the player plays: the source, or a preview copy for formats AVFoundation can't open (MKV, WebM, OGG).
    @State private var playable: URL?

    var body: some View {
        let media = playable ?? item.url
        HStack(spacing: 0) {
            SpeakersPanel(item: item, media: media, transcript: transcript, player: player)
                .frame(width: 300)
            Divider()
            TranscriptPane(item: item, media: media, transcript: transcript, loadError: loadError, player: player)
                .frame(minWidth: 320, maxWidth: .infinity)
        }
        .task(id: "\(item.id)-\(item.revision)-\(item.outDir?.path ?? "")") { await load() }
        .task(id: item.url) { playable = (try? await MediaPreview.playable(item.url) { _ in })?.url }
    }

    private func load() async {
        guard let url = item.transcriptJSON else { return }
        do {
            let t = try await Task.detached { try Transcript.load(url) }.value
            transcript = t
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }
}

private func colorIndex(_ speaker: String, in stats: [SpeakerStat]) -> Int {
    stats.firstIndex { $0.speaker == speaker } ?? 0
}

private struct SpeakersPanel: View {
    @Environment(AppModel.self) private var model
    let item: JobItem
    let media: URL
    let transcript: Transcript?
    let player: Player
    @State private var names: [String: String] = [:]
    @State private var saving = false
    @State private var error: String?

    private var stats: [SpeakerStat] { item.result?.speakers ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Speakers")
                .font(.headline)
                .padding([.horizontal, .top], 14)
                .padding(.bottom, 4)
            Text("\(stats.count) found. Listen to each, give them names; giving two the same name merges them.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(Array(stats.enumerated()), id: \.element.speaker) { i, s in
                        speakerRow(i, s)
                    }
                }
                .padding(.horizontal, 12)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(3)
                }
                HStack {
                    Button("Apply Names") { Task { await apply() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!changed || saving)
                    if saving { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Reset") { names = [:] }
                        .disabled(!changed)
                }
                Text("Updates the transcript and subtitles instantly.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
        }
    }

    private func speakerRow(_ i: Int, _ s: SpeakerStat) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle().fill(speakerPalette[i % speakerPalette.count]).frame(width: 10, height: 10)
                TextField(s.speaker, text: binding(s.speaker))
                    .textFieldStyle(.roundedBorder)
                Button {
                    playSample(s.speaker)
                } label: {
                    Image(systemName: "play.circle")
                        .font(.title3)
                }
                .buttonStyle(.borderless)
                .help("Play a sample of \(s.speaker)")
                .disabled(transcript == nil)
            }
            Text("\(formatDuration(s.talkSec)) of speech · \(s.turns) turn\(s.turns == 1 ? "" : "s")")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 18)
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
    }

    private func binding(_ label: String) -> Binding<String> {
        Binding(get: { names[label] ?? label }, set: { names[label] = $0 })
    }

    private var changed: Bool {
        names.contains { label, name in name.trimmingCharacters(in: .whitespaces) != label }
    }

    /// Plays this speaker's longest turn, from its start, for up to 8 seconds.
    private func playSample(_ speaker: String) {
        guard let turns = transcript?.turns.filter({ $0.speaker == speaker }),
              let best = turns.max(by: { ($0.end - $0.start) < ($1.end - $1.start) })
        else { return }
        player.play(media, from: best.start, until: min(best.end, best.start + 8))
    }

    private func apply() async {
        let changes = names.filter { label, name in name.trimmingCharacters(in: .whitespaces) != label }
            .mapValues { $0.trimmingCharacters(in: .whitespaces) }
        saving = true
        defer { saving = false }
        do {
            try await model.renameSpeakers(item.id, names: changes)
            names = [:]
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct TranscriptPane: View {
    let item: JobItem
    let media: URL
    let transcript: Transcript?
    let loadError: String?
    let player: Player
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    player.toggle()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 16)
                }
                .disabled(player.url == nil)
                .help("Play or pause (click a line to play from there)")
                Text(player.url == nil ? "Click a line to listen" : formatDuration(player.time))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .font(.callout)
                Spacer()
                TextField("Search", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
            }
            .padding(10)
            Divider()
            if let loadError {
                ContentUnavailableView("Couldn't read the transcript", systemImage: "doc.questionmark", description: Text(loadError))
            } else if let t = transcript {
                TurnList(turns: filtered(t), stats: item.result?.speakers ?? [], media: media, player: player)
            } else {
                ProgressView().frame(maxHeight: .infinity)
            }
        }
    }

    private func filtered(_ t: Transcript) -> [Transcript.Turn] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return t.turns }
        return t.turns.filter {
            $0.text.localizedCaseInsensitiveContains(q) || $0.speaker.localizedCaseInsensitiveContains(q)
        }
    }
}

private struct TurnList: View {
    let turns: [Transcript.Turn]
    let stats: [SpeakerStat]
    let media: URL
    let player: Player

    var body: some View {
        ScrollViewReader { proxy in
            List(turns) { turn in
                let playing = player.isPlaying && player.url == media
                    && player.time >= turn.start && player.time < turn.end + 0.3
                TurnRow(turn: turn, color: speakerPalette[colorIndex(turn.speaker, in: stats) % speakerPalette.count],
                        playing: playing)
                    .contentShape(Rectangle())
                    .onTapGesture { player.play(media, from: max(0, turn.start - 0.2)) }
                    .listRowSeparator(.hidden)
                    .listRowBackground(playing ? Color.accentColor.opacity(0.1) : Color.clear)
                    .id(turn.id)
            }
            .listStyle(.plain)
            .onChange(of: currentTurn) { _, id in
                if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
            }
        }
    }

    private var currentTurn: Double? {
        guard player.isPlaying, player.url == media else { return nil }
        return turns.last { $0.start <= player.time }?.id
    }
}

private struct TurnRow: View {
    let turn: Transcript.Turn
    let color: Color
    let playing: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(formatDuration(turn.start))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                Text(turn.speaker)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(color)
                Text(turn.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }
}
