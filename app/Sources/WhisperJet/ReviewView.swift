import AVKit
import SwiftUI
import UniformTypeIdentifiers

/// A window that plays a video (or audio) file with its subtitles underneath, in sync,
/// to check who-said-what and the timing, cue by cue.
struct ReviewWindow: View {
    @State private var model: ReviewModel

    init(target: ReviewTarget) {
        _model = State(initialValue: ReviewModel(target))
    }

    var body: some View {
        ReviewView(model: model)
            .task { await model.open() }
            .onDisappear { model.close() }
            .navigationTitle(model.media.lastPathComponent)
            .navigationSubtitle(model.subtitlesURL?.lastPathComponent ?? "No subtitles")
            .frame(minWidth: 640, minHeight: 480)
    }
}

struct ReviewView: View {
    let model: ReviewModel
    @AppStorage("reviewTextSize") private var textSize = 22.0
    @AppStorage("reviewShowCues") private var showCues = true
    @State private var dropTargeted = false
    /// The picture holds keyboard focus (not the search field), so space and the arrow keys drive playback.
    @FocusState private var stageFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            ReviewStage(model: model)
                .focusable()
                .focusEffectDisabled()
                .focused($stageFocused)
            SubtitleBand(model: model, textSize: textSize)
            Divider()
            SpeakerTimeline(model: model)
                .frame(height: 30)
                .padding(.horizontal, 14)
                .padding(.top, 10)
            TransportBar(model: model)
        }
        .defaultFocus($stageFocused, true)
        .background(ReviewKeys(model: model))
        .inspector(isPresented: $showCues) {
            CueList(model: model)
                .inspectorColumnWidth(min: 260, ideal: 340, max: 520)
        }
        .toolbar { toolbar }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            loadURLs(providers) { urls in
                if let s = urls.first(where: { Subtitles.extensions.contains($0.pathExtension.lowercased()) }) {
                    model.loadSubtitles(s)
                }
            }
            return true
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 5]))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Menu {
                Button("Choose Subtitles…") { chooseSubtitles() }
                if let url = model.subtitlesURL {
                    Button("Open in Text Editor") { NSWorkspace.shared.open(url) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                Divider()
                Button("Show Video in Finder") { NSWorkspace.shared.activateFileViewerSelecting([model.media]) }
            } label: {
                Label("Subtitles", systemImage: "captions.bubble")
            }
            .help("Choose or open the subtitle file (you can also drop an SRT or VTT file on the window)")
            ControlGroup {
                Button {
                    textSize = max(13, textSize - 2)
                } label: {
                    Label("Smaller Text", systemImage: "textformat.size.smaller")
                }
                .keyboardShortcut("-")
                Button {
                    textSize = min(48, textSize + 2)
                } label: {
                    Label("Bigger Text", systemImage: "textformat.size.larger")
                }
                .keyboardShortcut("+")
            }
            .help("Subtitle text size (⌘- and ⌘+)")
            Button {
                showCues.toggle()
            } label: {
                Label("Subtitle List", systemImage: "sidebar.right")
            }
            .help("Show or hide the list of subtitles")
        }
    }

    private func chooseSubtitles() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Subtitles.extensions.compactMap { UTType(filenameExtension: $0) }
        panel.directoryURL = model.subtitlesURL?.deletingLastPathComponent() ?? model.media.deletingLastPathComponent()
        panel.message = "Choose the SRT or VTT subtitles for \(model.media.lastPathComponent)"
        if panel.runModal() == .OK, let url = panel.url { model.loadSubtitles(url) }
    }
}

// MARK: - Keys

/// Space plays and pauses, ← and → step through the subtitles, ⇧← and ⇧→ skip 5 seconds.
/// Read from the window's key events directly: SwiftUI shortcuts can't tell an arrow from a
/// shift-arrow, and AVPlayerView would take the arrows for its own skipping. Typing in a text
/// field (the search box) is left alone.
private struct ReviewKeys: NSViewRepresentable {
    let model: ReviewModel

    func makeNSView(context: Context) -> KeyView { KeyView(model: model) }
    func updateNSView(_ v: KeyView, context: Context) {}

    final class KeyView: NSView {
        private let model: ReviewModel
        private var monitor: Any?

        init(model: ReviewModel) {
            self.model = model
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                let key = event.keyCode, number = event.windowNumber
                let mods = event.modifierFlags.intersection([.shift, .command, .option, .control])
                let handled = MainActor.assumeIsolated { self.handle(key, mods, window: number) }
                return handled ? nil : event
            }
        }

        private func handle(_ key: UInt16, _ mods: NSEvent.ModifierFlags, window number: Int) -> Bool {
            guard let window, window.windowNumber == number, !(window.firstResponder is NSText) else { return false }
            switch (key, mods) {
            case (49, []): model.togglePlay()  // space
            case (123, []): model.previousCue()
            case (124, []): model.nextCue()
            case (123, .shift): model.skip(-5)
            case (124, .shift): model.skip(5)
            default: return false
            }
            return true
        }
    }
}

// MARK: - Picture

private struct ReviewStage: View {
    let model: ReviewModel

    var body: some View {
        ZStack {
            Color.black
            switch model.phase {
            case .opening:
                ProgressView().controlSize(.large).tint(.white)
            case .converting(let p):
                VStack(spacing: 10) {
                    Text("Making a playable copy…").font(.headline)
                    ProgressView(value: p).frame(width: 260)
                    Text("This format can't be played directly. The copy is kept, so this happens once.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                }
                .foregroundStyle(.white)
            case .failed(let message):
                ContentUnavailableView {
                    Label("Can't play this file", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                }
                .foregroundStyle(.white)
            case .ready:
                if model.hasVideo {
                    VideoSurface(player: model.player)
                } else {
                    AudioStage(model: model)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { model.togglePlay() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.hasVideo ? "Video" : "Audio")
    }
}

/// The video picture, without AVKit's own controls (the transport bar below drives it).
private struct VideoSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let v = PassiveAVPlayerView()
        v.controlsStyle = .none
        v.videoGravity = .resizeAspect
        v.player = player
        return v
    }

    func updateNSView(_ v: AVPlayerView, context: Context) {
        if v.player !== player { v.player = player }
    }
}

/// AVPlayerView takes the keyboard and handles space and the arrow keys itself (arrows skip by
/// its own amount). The review window has its own keys, so this one never becomes first responder.
private final class PassiveAVPlayerView: AVPlayerView {
    override var acceptsFirstResponder: Bool { false }
}

/// For audio files: who is speaking now, large.
private struct AudioStage: View {
    let model: ReviewModel

    var body: some View {
        let cue = model.currentCue
        VStack(spacing: 14) {
            Image(systemName: model.isPlaying ? "waveform" : "waveform.path")
                .font(.system(size: 56, weight: .light))
                .symbolEffect(.variableColor.iterative, isActive: model.isPlaying)
                .foregroundStyle(speakerColor(cue?.speaker).opacity(cue == nil ? 0.35 : 0.9))
            Text(cue?.speaker ?? " ")
                .font(.title.weight(.semibold))
                .foregroundStyle(speakerColor(cue?.speaker))
        }
    }

    private func speakerColor(_ speaker: String?) -> Color {
        model.color(for: speaker).map { speakerPalette[$0 % speakerPalette.count] } ?? .white
    }
}

// MARK: - Subtitles under the picture

private struct SubtitleBand: View {
    let model: ReviewModel
    let textSize: Double

    var body: some View {
        ZStack {
            Color.black
            if let error = model.subtitleError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.white.opacity(0.7))
            } else if model.subtitlesURL == nil {
                Text("No subtitles. Drop an SRT or VTT file here, or use Subtitles › Choose Subtitles….")
                    .foregroundStyle(.white.opacity(0.6))
            } else if let cue = model.currentCue {
                line(cue)
                    .font(.system(size: textSize, weight: .medium))
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, 24)
                    .id(cue.id)
            }
        }
        // Fixed height (three lines), so the picture doesn't jump as cues come and go.
        .frame(height: textSize * 1.25 * 3 + 28)
        .textSelection(.enabled)
    }

    private func line(_ cue: Cue) -> Text {
        let body = Text(cue.text).foregroundStyle(.white)
        guard let speaker = cue.speaker else { return body }
        let color = model.color(for: speaker).map { speakerPalette[$0 % speakerPalette.count] } ?? .white
        return Text(speaker).foregroundStyle(color).fontWeight(.bold) + Text("  ") + body
    }
}

// MARK: - Timeline

/// The whole file at a glance: one colored block per subtitle (by speaker), the playhead,
/// and click or drag to seek.
private struct SpeakerTimeline: View {
    let model: ReviewModel

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let d = max(model.duration, 0.001)
            ZStack(alignment: .leading) {
                Canvas { ctx, size in
                    ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 4), with: .color(.secondary.opacity(0.15)))
                    for cue in model.cues {
                        let x = cue.start / d * size.width
                        let cw = max(1.5, (cue.end - cue.start) / d * size.width)
                        let color = model.color(for: cue.speaker).map { speakerPalette[$0 % speakerPalette.count] } ?? .gray
                        let current = cue.id == model.currentIndex
                        let r = CGRect(x: x, y: current ? 2 : 6, width: cw, height: size.height - (current ? 4 : 12))
                        ctx.fill(Path(roundedRect: r, cornerRadius: 2), with: .color(color.opacity(current ? 1 : 0.7)))
                    }
                }
                Rectangle()
                    .fill(Color.primary)
                    .frame(width: 2, height: h)
                    .offset(x: min(w - 2, max(0, model.time / d * w - 1)))
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in model.seek(to: g.location.x / w * d, precise: false) }
                    .onEnded { g in model.seek(to: g.location.x / w * d) }
            )
            .help("Each block is one subtitle, colored by speaker. Click or drag to jump.")
        }
    }
}

// MARK: - Transport

private struct TransportBar: View {
    let model: ReviewModel
    private let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 4) {
                button("backward.end.fill", "Previous subtitle (←)") { model.previousCue() }
                button("gobackward.5", "Back 5 seconds (⇧←)") { model.skip(-5) }
                button(model.isPlaying ? "pause.fill" : "play.fill", "Play or pause (space)", size: 22) { model.togglePlay() }
                button("goforward.5", "Forward 5 seconds (⇧→)") { model.skip(5) }
                button("forward.end.fill", "Next subtitle (→)") { model.nextCue() }
            }
            .disabled(model.phase != .ready)
            Text("\(formatPrecise(model.time)) / \(formatPrecise(model.duration))")
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            if let i = model.currentIndex {
                let c = model.cues[i]
                Text("Subtitle \(i + 1) of \(model.cues.count) · \(formatPrecise(c.start)) → \(formatPrecise(c.end))")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help("The timing of the subtitle on screen, as written in the file")
            } else if !model.cues.isEmpty {
                Text("\(model.cues.count) subtitles")
                    .foregroundStyle(.tertiary)
            }
            Menu {
                Picker("Speed", selection: Binding(get: { model.rate }, set: { model.rate = $0 })) {
                    ForEach(rates, id: \.self) { r in Text(rateLabel(r)).tag(r) }
                }
                .pickerStyle(.inline)
            } label: {
                Text(rateLabel(model.rate)).monospacedDigit()
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Playback speed")
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func button(_ symbol: String, _ help: String, size: CGFloat = 15, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size))
                .frame(width: 30, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(help)
        .accessibilityLabel(help.replacingOccurrences(of: #" \(.*\)$"#, with: "", options: .regularExpression))
    }

    private func rateLabel(_ r: Float) -> String {
        r == 1 ? "1×" : String(format: "%g×", r)
    }
}

// MARK: - Subtitle list

private struct CueList: View {
    let model: ReviewModel
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search subtitles", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(10)
            ScrollViewReader { proxy in
                List(filtered) { cue in
                    CueRow(cue: cue, colorIndex: model.color(for: cue.speaker), current: cue.id == model.currentIndex)
                        .contentShape(Rectangle())
                        .onTapGesture { model.show(cue) }
                        .listRowSeparator(.hidden)
                        .listRowBackground(cue.id == model.currentIndex ? Color.accentColor.opacity(0.15) : Color.clear)
                        .id(cue.id)
                }
                .listStyle(.plain)
                .onChange(of: model.currentIndex) { _, id in
                    if let id, query.isEmpty { withAnimation { proxy.scrollTo(id, anchor: .center) } }
                }
            }
            .overlay {
                if model.cues.isEmpty {
                    Text(model.subtitlesURL == nil ? "No subtitles" : "No subtitles in this file")
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var filtered: [Cue] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return model.cues }
        return model.cues.filter {
            $0.text.localizedCaseInsensitiveContains(q) || ($0.speaker ?? "").localizedCaseInsensitiveContains(q)
        }
    }
}

private struct CueRow: View {
    let cue: Cue
    let colorIndex: Int?
    let current: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(formatDuration(cue.start))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                if let s = cue.speaker {
                    Text(s)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(colorIndex.map { speakerPalette[$0 % speakerPalette.count] } ?? .secondary)
                }
                Text(cue.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 3)
    }
}
