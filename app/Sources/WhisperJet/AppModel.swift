import AVFoundation
import AppKit
import Observation
import UserNotifications

/// The queue: files in, one subfolder of the output folder per file, processed one at a time.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    var items: [JobItem] = []
    var selection: Set<UUID> = []
    var outputFolder: URL? {
        didSet {
            UserDefaults.standard.set(outputFolder?.path, forKey: "outputFolder")
            if outputFolder != oldValue { refreshEarlierResults() }
        }
    }
    var defaults: JobSettings {
        didSet { Self.store(defaults, key: "defaultSettings") }
    }
    private(set) var queueRunning = false
    private(set) var currentID: UUID?

    var setup: SetupReport?
    var setupError: String?
    var checkingSetup = false
    var showSetup = false
    /// Review windows asked for from outside a view (Open With in Finder); the main window opens them.
    var reviewRequests: [ReviewTarget] = []

    var log: [String] = []
    var notifyWhenDone: Bool {
        didSet { UserDefaults.standard.set(notifyWhenDone, forKey: "notifyWhenDone") }
    }

    var nemotronAvailable: Bool { setup?.engines.contains("nemotron") ?? false }

    private let worker = Worker()
    private var activity: NSObjectProtocol?
    private var cancelling: Set<UUID> = []
    /// Processing time per second of audio, learned from this Mac's runs, per engine.
    private var rates: [String: Double]
    private var logFile: FileHandle?

    private init() {
        defaults = Self.load(JobSettings.self, key: "defaultSettings") ?? JobSettings()
        rates = Self.load([String: Double].self, key: "rates") ?? [:]
        notifyWhenDone = UserDefaults.standard.object(forKey: "notifyWhenDone") as? Bool ?? true
        if let path = UserDefaults.standard.string(forKey: "outputFolder") {
            outputFolder = URL(fileURLWithPath: path)
        } else {
            outputFolder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
                .appendingPathComponent("WhisperJet")
        }
        openLogFile()
        worker.onEvent = { [weak self] in self?.handle($0) }
        worker.onLog = { [weak self] in self?.appendLog($0) }
        worker.onExit = { [weak self] status, expected in self?.workerExited(status: status, expected: expected) }
        restoreQueue()
        Task { await checkSetup() }
    }

    // MARK: - Settings

    func settings(for item: JobItem) -> JobSettings { item.settings ?? defaults }

    func index(of id: UUID) -> Int? { items.firstIndex { $0.id == id } }

    func update(_ id: UUID, _ change: (inout JobItem) -> Void) {
        guard let i = index(of: id) else { return }
        change(&items[i])
    }

    // MARK: - Adding and removing files

    func add(_ urls: [URL]) {
        var known = Set(items.map { $0.url.standardizedFileURL.path })
        var added: [JobItem] = []
        for url in urls.flatMap(Self.mediaFiles(in:)) {
            let path = url.standardizedFileURL.path
            guard known.insert(path).inserted else { continue }
            var item = JobItem(url: url.standardizedFileURL)
            if let dir = earlierResultDir(for: item) { attachEarlierResult(&item, dir: dir) }
            added.append(item)
        }
        guard !added.isEmpty else { return }
        items += added
        if selection.isEmpty, let first = added.first { selection = [first.id] }
        for item in added { loadDuration(item) }
        saveQueue()
        updateBadge()
    }

    static func mediaFiles(in url: URL) -> [URL] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return [] }
        if !isDir.boolValue {
            return mediaExtensions.contains(url.pathExtension.lowercased()) ? [url] : []
        }
        let walker = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )
        var files: [URL] = []
        while let f = walker?.nextObject() as? URL {
            if mediaExtensions.contains(f.pathExtension.lowercased()) { files.append(f) }
        }
        return files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    func remove(_ ids: Set<UUID>) {
        if let cur = currentID, ids.contains(cur) { cancel(cur) }
        items.removeAll { ids.contains($0.id) && $0.id != currentID }
        selection.subtract(ids)
        saveQueue()
        updateBadge()
    }

    func removeFinished() {
        remove(Set(items.filter { $0.status == .done }.map(\.id)))
    }

    func move(from source: IndexSet, to destination: Int) {
        items.move(fromOffsets: source, toOffset: destination)
        saveQueue()
    }

    private func loadDuration(_ item: JobItem) {
        let id = item.id, url = item.url
        Task {
            let asset = AVURLAsset(url: url)
            guard let d = try? await asset.load(.duration), d.isNumeric else { return }
            update(id) { if $0.durationSec == nil { $0.durationSec = d.seconds } }
        }
    }

    // MARK: - Output folders

    private static let markerName = ".whisperjet-source"

    private func candidateDirs(for item: JobItem) -> [URL] {
        guard let root = outputFolder else { return [] }
        return [root.appendingPathComponent(item.stem)]
            + (2...20).map { root.appendingPathComponent("\(item.stem) (\($0))") }
    }

    /// A subfolder holding a finished transcript of this very file, from an earlier run.
    private func earlierResultDir(for item: JobItem) -> URL? {
        for dir in candidateDirs(for: item) {
            let json = dir.appendingPathComponent("\(item.stem).json")
            guard FileManager.default.fileExists(atPath: json.path) else {
                if !FileManager.default.fileExists(atPath: dir.path) { return nil }
                continue
            }
            if let meta = try? Self.readMeta(json), Self.samePath(meta.source, item.url) { return dir }
        }
        return nil
    }

    private func attachEarlierResult(_ item: inout JobItem, dir: URL) {
        let json = dir.appendingPathComponent("\(item.stem).json")
        guard let meta = try? Self.readMeta(json) else { return }
        item.outDir = dir
        item.status = .done
        item.fromEarlierRun = true
        item.progress = 1
        item.durationSec = meta.durationSec
        item.result = JobResult(
            source: meta.source, durationSec: meta.durationSec, speakersDetected: meta.speakers?.count,
            speakers: meta.speakers ?? [], speedXRealtime: meta.speedXRealtime, outDir: dir.path, outputs: nil
        )
    }

    private func refreshEarlierResults() {
        for i in items.indices where items[i].status == .pending || items[i].fromEarlierRun {
            items[i].outDir = nil
            items[i].result = nil
            items[i].fromEarlierRun = false
            items[i].status = .pending
            items[i].progress = 0
            if let dir = earlierResultDir(for: items[i]) { attachEarlierResult(&items[i], dir: dir) }
        }
    }

    /// The subfolder for a file: <output>/<file name>, or "<file name> (2)" when another
    /// file with the same name already uses it.
    private func assignOutDir(for item: JobItem) throws -> URL {
        let fm = FileManager.default
        let taken = Set(items.filter { $0.id != item.id }.compactMap { $0.outDir?.standardizedFileURL.path })
        for dir in candidateDirs(for: item) where !taken.contains(dir.standardizedFileURL.path) {
            let marker = dir.appendingPathComponent(Self.markerName)
            if fm.fileExists(atPath: dir.path) {
                let owner = (try? String(contentsOf: marker, encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let json = dir.appendingPathComponent("\(item.stem).json")
                let jsonOwner = (try? Self.readMeta(json))?.source
                let mine = owner.map { Self.samePath($0, item.url) } ?? jsonOwner.map { Self.samePath($0, item.url) }
                guard mine ?? Self.isEmptyDir(dir) else { continue }
            }
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try item.url.path.write(to: marker, atomically: true, encoding: .utf8)
            return dir
        }
        throw Engine.Failure(message: "Too many output folders named \(item.stem).")
    }

    private static func isEmptyDir(_ url: URL) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).allSatisfy { $0 == ".DS_Store" }
    }

    private static func samePath(_ a: String, _ b: URL) -> Bool {
        URL(fileURLWithPath: a).standardizedFileURL.path == b.standardizedFileURL.path
    }

    nonisolated static func readMeta(_ json: URL) throws -> Transcript.Meta {
        struct OnlyMeta: Decodable { var meta: Transcript.Meta }
        return try JSONDecoder().decode(OnlyMeta.self, from: Data(contentsOf: json)).meta
    }

    // MARK: - Running the queue

    var pendingCount: Int { items.filter { $0.status == .pending }.count }

    func startQueue() {
        guard !queueRunning else { return }
        guard outputFolder != nil else { return }
        if let s = setup, !s.ok {
            showSetup = true
            return
        }
        queueRunning = true
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Transcribing audio"
        )
        if notifyWhenDone {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        runNext()
    }

    /// Stop after cancelling the file in progress.
    func stopQueue() {
        queueRunning = false
        if let cur = currentID { cancel(cur) }
        endActivity()
        updateBadge()
    }

    func cancel(_ id: UUID) {
        guard id == currentID else {
            update(id) { if $0.status == .pending { $0.status = .cancelled } }
            return
        }
        cancelling.insert(id)
        update(id) { $0.stageLabel = "Cancelling…" }
        worker.cancelJob()
    }

    /// Queue a finished, failed or cancelled file again (keeps cached steps whose settings didn't change).
    func runAgain(_ ids: Set<UUID>) {
        for id in ids where id != currentID {
            update(id) {
                $0.status = .pending
                $0.progress = 0
                $0.stage = nil
                $0.stageLabel = nil
                $0.stageDetail = nil
                $0.result = nil
                $0.fromEarlierRun = false
                $0.startedAt = nil
                $0.finishedAt = nil
            }
        }
        saveQueue()
        updateBadge()
        if queueRunning { runNext() } else { startQueue() }
    }

    private func runNext() {
        guard queueRunning, currentID == nil else { return }
        guard let next = items.first(where: { $0.status == .pending }) else {
            finishQueue()
            return
        }
        let id = next.id
        do {
            let dir = try assignOutDir(for: next)
            update(id) {
                $0.outDir = dir
                $0.status = .running
                $0.progress = 0
                $0.stage = nil
                $0.stageLabel = "Starting…"
                $0.startedAt = Date()
                $0.finishedAt = nil
            }
            currentID = id
            appendLog("── \(next.name) → \(dir.path)")
            try worker.send([
                "id": id.uuidString,
                "type": "transcribe",
                "input": next.url.path,
                "out_dir": dir.path,
                "options": settings(for: next).engineOptions(),
            ])
        } catch {
            currentID = nil
            update(id) { $0.status = .failed(error.localizedDescription) }
            appendLog("failed to start \(next.name): \(error.localizedDescription)")
            runNext()
        }
        updateBadge()
    }

    private func handle(_ e: EngineEvent) {
        guard let raw = e.id, let id = UUID(uuidString: raw), id == currentID else { return }
        switch e.event {
        case "audio":
            update(id) { $0.durationSec = e.durationSec ?? $0.durationSec }
        case "progress":
            update(id) {
                $0.stage = e.stage
                if !cancelling.contains(id) { $0.stageLabel = e.label }
                $0.stageDetail = e.detail
                $0.progress = max($0.progress, e.progress ?? 0)
            }
        case "done":
            currentID = nil
            update(id) {
                $0.status = .done
                $0.progress = 1
                $0.result = e.result
                $0.finishedAt = Date()
                $0.stageLabel = nil
            }
            if let item = items.first(where: { $0.id == id }), let d = e.result?.durationSec, d > 30,
               let elapsed = e.elapsedSec
            {
                learnRate(engine: settings(for: item).engine, seconds: elapsed, audio: d)
            }
            saveQueue()
            runNext()
        case "error":
            currentID = nil
            update(id) {
                $0.status = .failed(e.error ?? "Unknown error")
                $0.finishedAt = Date()
            }
            saveQueue()
            runNext()
        default:
            break
        }
        updateBadge()
    }

    private func workerExited(status: Int32, expected: Bool) {
        if !expected || status != 0 {
            appendLog("The engine stopped unexpectedly (exit status \(status)).")
        }
        guard let id = currentID else { return }
        currentID = nil
        if cancelling.remove(id) != nil {
            update(id) {
                $0.status = .cancelled
                $0.stageLabel = nil
                $0.finishedAt = Date()
            }
        } else {
            update(id) {
                $0.status = .failed("The engine stopped unexpectedly (status \(status)). See Window › Log.")
                $0.finishedAt = Date()
            }
        }
        saveQueue()
        runNext()
        updateBadge()
    }

    private func finishQueue() {
        let wasRunning = queueRunning
        queueRunning = false
        endActivity()
        worker.shutdown()  // frees the models' memory (12 GB for Whisper, about 40 GB for Nemotron)
        updateBadge()
        guard wasRunning else { return }
        let done = items.filter { $0.status == .done && !$0.fromEarlierRun && $0.finishedAt != nil }.count
        let failed = items.filter { if case .failed = $0.status { true } else { false } }.count
        if notifyWhenDone { notify(done: done, failed: failed) }
        NSApp.requestUserAttention(.informationalRequest)
    }

    private func endActivity() {
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
        activity = nil
    }

    private func notify(done: Int, failed: Int) {
        let content = UNMutableNotificationContent()
        content.title = failed == 0 ? "Transcription finished" : "Transcription finished with errors"
        content.body = failed == 0
            ? "\(done) file\(done == 1 ? "" : "s") transcribed."
            : "\(done) transcribed, \(failed) failed."
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func updateBadge() {
        let left = items.filter { $0.status == .pending || $0.status == .running }.count
        NSApp?.dockTile.badgeLabel = queueRunning && left > 0 ? "\(left)" : nil
    }

    /// Quit-time cleanup: stop the engine so no model process is left behind.
    func shutdown() {
        queueRunning = false
        if let cur = currentID {
            cancelling.insert(cur)
            worker.cancelJob()
        } else {
            worker.shutdown()
        }
        endActivity()
        saveQueue()
    }

    // MARK: - Time estimates

    private func defaultRate(_ engine: String) -> Double { engine == "nemotron" ? 0.22 : 0.19 }

    private func learnRate(engine: String, seconds: Double, audio: Double) {
        let r = seconds / audio
        rates[engine] = rates[engine].map { 0.6 * $0 + 0.4 * r } ?? r
        Self.store(rates, key: "rates")
    }

    func rate(for item: JobItem) -> Double {
        let engine = settings(for: item).engine
        return rates[engine] ?? defaultRate(engine)
    }

    /// Seconds left for the file in progress.
    func remaining(_ item: JobItem, now: Date = Date()) -> Double? {
        guard item.status == .running, let start = item.startedAt else { return nil }
        let elapsed = now.timeIntervalSince(start)
        if item.progress >= 0.05, elapsed > 10 { return elapsed * (1 - item.progress) / item.progress }
        return item.durationSec.map { $0 * rate(for: item) * (1 - item.progress) }
    }

    /// Seconds left for the whole queue.
    func queueRemaining(now: Date = Date()) -> Double? {
        var total = 0.0
        for item in items {
            if item.status == .running {
                guard let r = remaining(item, now: now) else { return nil }
                total += r
            } else if item.status == .pending {
                guard let d = item.durationSec else { return nil }
                total += d * rate(for: item)
            }
        }
        return total
    }

    // MARK: - Speakers

    /// Rename or merge speakers of a finished file (instant: no model runs).
    func renameSpeakers(_ id: UUID, names: [String: String]) async throws {
        guard let item = items.first(where: { $0.id == id }), let json = item.transcriptJSON else { return }
        try await Engine.rename(json: json, names: names)
        let meta = try Self.readMeta(json)
        update(id) {
            $0.result?.speakers = meta.speakers ?? []
            $0.revision += 1
        }
    }

    // MARK: - Setup check

    func checkSetup() async {
        checkingSetup = true
        defer { checkingSetup = false }
        do {
            setup = try await Engine.doctor()
            setupError = nil
            if setup?.ok == false { showSetup = true }
        } catch {
            setup = nil
            setupError = error.localizedDescription
            showSetup = true
        }
    }

    // MARK: - Log

    func appendLog(_ line: String) {
        log.append(line)
        if log.count > 5000 { log.removeFirst(log.count - 4000) }
        logFile?.write(Data((line + "\n").utf8))
    }

    static var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/WhisperJet/engine.log")
    }

    private func openLogFile() {
        let url = Self.logURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Start fresh when the log grows past 20 MB.
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int, size > 20_000_000 {
            try? FileManager.default.removeItem(at: url)
        }
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        logFile = try? FileHandle(forWritingTo: url)
        _ = try? logFile?.seekToEnd()
        logFile?.write(Data("\n=== WhisperJet started \(Date()) ===\n".utf8))
    }

    // MARK: - Persistence

    private struct SavedItem: Codable {
        var path: String
        var settings: JobSettings?
        var state: String  // pending | done | failed | cancelled
        var error: String?
        var outDir: String?
    }

    private static var queueURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("WhisperJet")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("queue.json")
    }

    func saveQueue() {
        let saved = items.map { item -> SavedItem in
            let (state, error): (String, String?) = switch item.status {
            case .pending, .running: ("pending", nil)
            case .done: ("done", nil)
            case .failed(let msg): ("failed", msg)
            case .cancelled: ("cancelled", nil)
            }
            return SavedItem(
                path: item.url.path, settings: item.settings, state: state, error: error, outDir: item.outDir?.path
            )
        }
        if let data = try? JSONEncoder().encode(saved) { try? data.write(to: Self.queueURL, options: .atomic) }
    }

    private func restoreQueue() {
        guard let data = try? Data(contentsOf: Self.queueURL),
              let saved = try? JSONDecoder().decode([SavedItem].self, from: data)
        else { return }
        for s in saved where FileManager.default.fileExists(atPath: s.path) {
            var item = JobItem(url: URL(fileURLWithPath: s.path), settings: s.settings)
            switch s.state {
            case "done":
                if let dir = s.outDir.map({ URL(fileURLWithPath: $0) }),
                   FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(item.stem).json").path)
                {
                    attachEarlierResult(&item, dir: dir)
                    item.fromEarlierRun = false
                }
            case "failed": item.status = .failed(s.error ?? "Failed")
            case "cancelled": item.status = .cancelled
            default: break
            }
            items.append(item)
            loadDuration(item)
        }
        if let first = items.first(where: { $0.status != .done }) ?? items.first { selection = [first.id] }
    }

    private static func store<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: key) }
    }

    private static func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
