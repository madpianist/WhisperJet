import Foundation

/// Where the Python engine lives and how to run it.
///
/// The app drives the `whisperjet` command from the repository's virtual
/// environment. The build script records the repository folder in Info.plist;
/// Settings can point elsewhere.
enum Engine {
    static let rootDefaultsKey = "engineRoot"

    static var root: URL? {
        let candidates = [
            UserDefaults.standard.string(forKey: rootDefaultsKey),
            Bundle.main.object(forInfoDictionaryKey: "WJEngineRoot") as? String,
            NSHomeDirectory() + "/dev/repos/WhisperJet",
        ]
        for case let path? in candidates where !path.isEmpty {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            if isValidRoot(url) { return url }
        }
        return nil
    }

    static func isValidRoot(_ url: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: executable(in: url).path)
    }

    static func executable(in root: URL) -> URL {
        root.appendingPathComponent(".venv/bin/whisperjet")
    }

    /// GUI apps start with a minimal PATH; the engine needs Homebrew's ffmpeg.
    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let current = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        env["PATH"] = (extra + current.filter { !extra.contains($0) }).joined(separator: ":")
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"
        // Keep Hugging Face and tqdm quiet in the log.
        env["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
        env["TQDM_DISABLE"] = "1"
        return env
    }

    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    /// Run `whisperjet <args>` to completion; returns stdout (stderr goes into the error on failure).
    static func run(_ args: [String]) async throws -> Data {
        guard let root else {
            throw Failure(message: "WhisperJet engine not found. Choose its folder in Settings.")
        }
        return try await withCheckedThrowingContinuation { cont in
            let p = Process()
            p.executableURL = executable(in: root)
            p.arguments = args
            p.currentDirectoryURL = root
            p.environment = environment
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            p.standardInput = FileHandle.nullDevice
            let outData = DataBox(), errData = DataBox()
            out.fileHandleForReading.readabilityHandler = { h in outData.append(h.availableData) }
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
                    let last = text.split(separator: "\n").suffix(6).joined(separator: "\n")
                    cont.resume(throwing: Failure(message: last.isEmpty ? "whisperjet exited with \(proc.terminationStatus)" : last))
                }
            }
            do {
                try p.run()
            } catch {
                cont.resume(throwing: error)
            }
        }
    }

    static func doctor() async throws -> SetupReport {
        try JSONDecoder().decode(SetupReport.self, from: try await run(["doctor"]))
    }

    /// Rename or merge speakers of a finished transcript; keys are current labels.
    static func rename(json: URL, names: [String: String]) async throws {
        var args = ["rename", json.path]
        for (label, name) in names.sorted(by: { $0.key < $1.key }) {
            args += ["--name", "\(label)=\(name)"]
        }
        _ = try await run(args)
    }
}

/// Thread-safe byte accumulator for pipe readers.
final class DataBox: @unchecked Sendable {
    private var buffer = Data()
    private let lock = NSLock()

    func append(_ d: Data) {
        guard !d.isEmpty else { return }
        lock.lock()
        buffer.append(d)
        lock.unlock()
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }
}
