import Darwin
import Foundation

/// The long-running `whisperjet worker` process: jobs go in as JSON lines on stdin,
/// events come back as JSON lines on stdout, the log arrives on stderr. Models stay
/// loaded between files. Cancelling a job stops the process (and its process group,
/// which includes the Nemotron server); the next job starts a fresh one.
@MainActor
final class Worker {
    var onEvent: (EngineEvent) -> Void = { _ in }
    var onLog: (String) -> Void = { _ in }
    /// Called when the process ends; `expected` is true after shutdown() or cancelJob().
    var onExit: (_ status: Int32, _ expected: Bool) -> Void = { _, _ in }

    private var process: Process?
    private var input: FileHandle?
    private var stopping = false

    var isRunning: Bool { process?.isRunning ?? false }

    func start() throws {
        if isRunning { return }
        guard let root = Engine.root else {
            throw Engine.Failure(message: "WhisperJet engine not found. Choose its folder in Settings.")
        }
        let p = Process()
        p.executableURL = Engine.executable(in: root)
        p.arguments = ["worker"]
        p.currentDirectoryURL = root
        p.environment = Engine.environment
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe

        let events = LineSplitter { [weak self] line in
            guard let data = line.data(using: .utf8),
                  let event = try? JSONDecoder().decode(EngineEvent.self, from: data)
            else {
                onMain { self?.onLog(line) }
                return
            }
            onMain { self?.onEvent(event) }
        }
        let logs = LineSplitter { [weak self] line in
            onMain { self?.onLog(line) }
        }
        outPipe.fileHandleForReading.readabilityHandler = { h in events.feed(h.availableData) }
        errPipe.fileHandleForReading.readabilityHandler = { h in logs.feed(h.availableData) }
        p.terminationHandler = { [weak self] proc in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            events.feed(outPipe.fileHandleForReading.readDataToEndOfFile())
            logs.feed(errPipe.fileHandleForReading.readDataToEndOfFile())
            events.flush()
            logs.flush()
            let status = proc.terminationStatus
            onMain {
                guard let self else { return }
                let expected = self.stopping
                if self.process === proc {
                    self.process = nil
                    self.input = nil
                    self.stopping = false
                }
                self.onExit(status, expected)
            }
        }
        try p.run()
        process = p
        input = inPipe.fileHandleForWriting
        stopping = false
    }

    func send(_ job: [String: Any]) throws {
        try start()
        var data = try JSONSerialization.data(withJSONObject: job)
        data.append(0x0A)
        try input?.write(contentsOf: data)
    }

    /// End an idle worker politely: a quit line and end of input, so it exits by itself
    /// (and stops the Nemotron server). Signals only if it doesn't go within 10 s.
    func shutdown() {
        guard let p = process, p.isRunning else { return }
        stopping = true
        if let input {
            try? input.write(contentsOf: Data("{\"type\": \"quit\"}\n".utf8))
            try? input.close()
        }
        escalate(p, after: 10)
    }

    /// Cancel the job in progress: SIGINT to the engine, which reports the job as
    /// cancelled and exits cleanly. The next job starts a fresh engine.
    func cancelJob() {
        guard let p = process, p.isRunning else { return }
        stopping = true
        kill(p.processIdentifier, SIGINT)
        try? input?.close()
        escalate(p, after: 15)
    }

    /// Last resort for an engine that doesn't stop: SIGTERM, then SIGKILL, to its whole
    /// process group (which includes the Nemotron server).
    private func escalate(_ p: Process, after seconds: Double) {
        let pid = p.processIdentifier
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard p.isRunning else { return }
            if kill(-pid, SIGTERM) != 0 { kill(pid, SIGTERM) }
            try? await Task.sleep(for: .seconds(10))
            if p.isRunning || kill(-pid, 0) == 0 {
                kill(-pid, SIGKILL)
                kill(pid, SIGKILL)
            }
        }
    }
}

/// Splits a byte stream into UTF-8 lines. Pipe handlers run on one background queue at a time.
final class LineSplitter: @unchecked Sendable {
    private var buffer = Data()
    private let lock = NSLock()
    private let handler: @Sendable (String) -> Void

    init(_ handler: @escaping @Sendable (String) -> Void) {
        self.handler = handler
    }

    func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        buffer.append(data)
        var lines: [String] = []
        while let nl = buffer.firstIndex(of: 0x0A) {
            lines.append(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        lock.unlock()
        // tqdm-style progress uses carriage returns; keep only the last state of such a line.
        for line in lines {
            let text = line.split(separator: "\r").last.map(String.init) ?? ""
            if !text.trimmingCharacters(in: .whitespaces).isEmpty { handler(text) }
        }
    }

    func flush() {
        lock.lock()
        let rest = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll()
        lock.unlock()
        if !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { handler(rest) }
    }
}

/// Run on the main actor in FIFO order (unlike separate Tasks, which may reorder).
func onMain(_ body: @escaping @MainActor @Sendable () -> Void) {
    DispatchQueue.main.async { MainActor.assumeIsolated(body) }
}
