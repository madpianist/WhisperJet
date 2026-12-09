import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var dropTargeted = false

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            QueueSidebar()
                .navigationSplitViewColumnWidth(min: 280, ideal: 330, max: 460)
        } detail: {
            Group {
                if model.items.isEmpty {
                    DropZone()
                } else if model.selection.count == 1, let id = model.selection.first,
                          model.items.contains(where: { $0.id == id })
                {
                    ItemDetailView(id: id)
                        .id(id)
                } else if model.selection.count > 1 {
                    MultiSelectionView(ids: model.selection)
                } else {
                    ContentUnavailableView(
                        "No File Selected", systemImage: "waveform",
                        description: Text("Select a file to see its settings, progress and transcript.")
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            loadURLs(providers) { model.add($0) }
            return true
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 5]))
                    .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    model.presentAddFiles()
                } label: {
                    Label("Add Files", systemImage: "plus")
                }
                .help("Add audio or video files, or folders (⌘O)")
            }
            ToolbarItem(placement: .primaryAction) {
                StartStopButton()
            }
        }
        .onChange(of: model.reviewRequests, initial: true) { _, requests in
            guard !requests.isEmpty else { return }
            model.reviewRequests = []
            for t in requests { openWindow(id: "review", value: t) }
        }
        .sheet(isPresented: $model.showSetup) {
            SetupView()
        }
        .navigationTitle("WhisperJet")
        .navigationSubtitle(subtitle)
    }

    private var subtitle: String {
        let total = model.items.count
        guard total > 0 else { return "" }
        let done = model.items.filter { $0.status == .done }.count
        return "\(done) of \(total) done"
    }
}

/// Load file URLs from drag-and-drop item providers.
func loadURLs(_ providers: [NSItemProvider], then: @escaping @MainActor ([URL]) -> Void) {
    let box = DataBoxURLs()
    let group = DispatchGroup()
    for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        group.enter()
        _ = p.loadObject(ofClass: URL.self) { url, _ in
            if let url { box.append(url) }
            group.leave()
        }
    }
    group.notify(queue: .main) {
        MainActor.assumeIsolated { then(box.urls) }
    }
}

final class DataBoxURLs: @unchecked Sendable {
    private var list: [URL] = []
    private let lock = NSLock()
    func append(_ u: URL) {
        lock.lock()
        list.append(u)
        lock.unlock()
    }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return list
    }
}

struct StartStopButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.queueRunning {
            Button {
                model.stopQueue()
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .help("Cancel the file in progress and stop the queue (⌘R)")
        } else {
            Button {
                model.startQueue()
            } label: {
                Label("Start", systemImage: "play.fill")
            }
            .help(model.outputFolder == nil ? "Choose an output folder first" : "Transcribe the queued files (⌘R)")
            .disabled(model.pendingCount == 0 || model.outputFolder == nil)
        }
    }
}

struct DropZone: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform.badge.plus")
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(.secondary)
            Text("Drop audio or video files here")
                .font(.title2.weight(.semibold))
            Text("MP3, WAV, M4A, video files, or whole folders.\nEach file gets its own folder of transcripts and subtitles.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("Choose Files…") { model.presentAddFiles() }
                .controlSize(.large)
                .padding(.top, 4)
        }
        .padding(40)
    }
}

// MARK: - Sidebar

struct QueueSidebar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            List(selection: $model.selection) {
                ForEach(model.items) { item in
                    QueueRow(item: item)
                        .tag(item.id)
                        .contextMenu { rowMenu(item) }
                }
                .onMove { model.move(from: $0, to: $1) }
                .onDelete { offsets in model.remove(Set(offsets.map { model.items[$0].id })) }
            }
            .listStyle(.sidebar)
            .onDeleteCommand { model.remove(model.selection) }
            .overlay {
                if model.items.isEmpty {
                    Text("No files yet")
                        .foregroundStyle(.tertiary)
                }
            }
            Divider()
            QueueFooter()
        }
    }

    @ViewBuilder
    private func rowMenu(_ item: JobItem) -> some View {
        let ids = model.selection.contains(item.id) ? model.selection : [item.id]
        if item.status == .running {
            Button("Cancel") { model.cancel(item.id) }
        } else {
            Button(item.status == .pending ? "Run Now" : "Run Again") { model.runAgain(ids) }
        }
        if let target = item.reviewTarget {
            Button("Review") { openWindow(id: "review", value: target) }
        }
        if let dir = item.outDir, FileManager.default.fileExists(atPath: dir.path) {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([dir]) }
        }
        Button("Show Original in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
        Divider()
        Button("Remove from List", role: .destructive) { model.remove(ids) }
    }
}

struct QueueRow: View {
    @Environment(AppModel.self) private var model
    let item: JobItem

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StatusIcon(status: item.status)
                .frame(width: 18, height: 18)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .font(.body.weight(.medium))
                detail
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var detail: some View {
        switch item.status {
        case .running:
            VStack(alignment: .leading, spacing: 3) {
                ProgressView(value: item.progress)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(runningLine(now: ctx.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
        case .failed(let msg):
            Text(msg)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
        default:
            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func runningLine(now: Date) -> String {
        var parts = [item.stageLabel ?? "Working"]
        parts.append("\(Int((item.progress * 100).rounded()))%")
        if let r = model.remaining(item, now: now) { parts.append(formatETA(r) + " left") }
        return parts.joined(separator: " · ")
    }

    private var summary: String {
        let dur = item.durationSec.map(formatDuration)
        switch item.status {
        case .done:
            let speakers = item.result.map { "\($0.speakers.count) speaker\($0.speakers.count == 1 ? "" : "s")" }
            let language = item.result?.language.map(Languages.name)
            let earlier = item.fromEarlierRun ? "done earlier" : nil
            return [dur, language, speakers, earlier].compactMap { $0 }.joined(separator: " · ")
        case .cancelled:
            return [dur, "Cancelled"].compactMap { $0 }.joined(separator: " · ")
        default:
            let s = model.settings(for: item)
            let custom = item.settings != nil ? "custom" : nil
            return [dur, s.speakerSummary, custom].compactMap { $0 }.joined(separator: " · ")
        }
    }
}

struct StatusIcon: View {
    let status: JobStatus

    var body: some View {
        switch status {
        case .pending:
            Image(systemName: "circle.dashed").foregroundStyle(.secondary)
        case .running:
            ProgressView().controlSize(.small)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .cancelled:
            Image(systemName: "xmark.circle").foregroundStyle(.secondary)
        }
    }
}

struct QueueFooter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Output folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(model.outputFolder.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "Not chosen")
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .help(model.outputFolder?.path ?? "")
                }
                Spacer(minLength: 4)
                Button("Change…") { model.presentChooseOutputFolder() }
                    .controlSize(.small)
                if let dir = model.outputFolder {
                    Button {
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(dir)
                    } label: {
                        Image(systemName: "arrow.up.forward.app")
                    }
                    .buttonStyle(.borderless)
                    .help("Open the output folder in Finder")
                }
            }
            if model.queueRunning {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    HStack(spacing: 6) {
                        Image(systemName: "cup.and.saucer")
                            .foregroundStyle(.secondary)
                        Text(queueLine(now: ctx.date))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .help("Your Mac won't go to sleep while files are being transcribed.")
                }
            }
        }
        .padding(10)
    }

    private func queueLine(now: Date) -> String {
        let left = model.items.filter { $0.status == .pending || $0.status == .running }.count
        var s = "\(left) file\(left == 1 ? "" : "s") to go"
        if let r = model.queueRemaining(now: now) { s += " · \(formatETA(r)) left" }
        return s + " · Mac kept awake"
    }
}

struct MultiSelectionView: View {
    @Environment(AppModel.self) private var model
    let ids: Set<UUID>

    var body: some View {
        let items = model.items.filter { ids.contains($0.id) }
        VStack(spacing: 14) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
            Text("\(items.count) files selected").font(.title2.weight(.semibold))
            HStack {
                Button("Use Default Settings") {
                    for id in ids { model.update(id) { if $0.status != .running { $0.settings = nil } } }
                    model.saveQueue()
                }
                Button("Run Again") { model.runAgain(ids) }
                Button("Remove", role: .destructive) { model.remove(ids) }
            }
        }
        .padding(40)
    }
}
