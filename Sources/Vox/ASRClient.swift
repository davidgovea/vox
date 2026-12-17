import Foundation

public struct ASRTranscriptionResult: Sendable {
    public let text: String
    public let elapsedMs: Int
    public let loadMs: Int
    public let chunks: Int

    public init(text: String, elapsedMs: Int, loadMs: Int, chunks: Int = 1) {
        self.text = text
        self.elapsedMs = elapsedMs
        self.loadMs = loadMs
        self.chunks = chunks
    }
}

public enum ASRClientError: Error, LocalizedError {
    case workerNotFound(String)
    case uvNotFound
    case processStartFailed(String)
    case invalidResponse(String)
    case workerError(String)

    public var errorDescription: String? {
        switch self {
        case .workerNotFound(let p): return "ASR worker not found at \(p)"
        case .uvNotFound: return "uv binary not found (~/.local/bin/uv or /opt/homebrew/bin/uv)"
        case .processStartFailed(let m): return "Failed to start ASR worker: \(m)"
        case .invalidResponse(let m): return "Invalid ASR worker response: \(m)"
        case .workerError(let m): return "ASR error: \(m)"
        }
    }
}

public final class ASRClient: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.vox.asr-client")
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var lineBuffer = Data()
    private var config: VoxConfig.ASRConfig

    public init(config: VoxConfig.ASRConfig) {
        self.config = config
    }

    public func updateConfig(_ config: VoxConfig.ASRConfig) {
        queue.async {
            self.config = config
        }
    }

    public func prewarm() {
        queue.async {
            guard self.config.prewarmOnKeyDown else { return }
            let payload: [String: Any] = [
                "cmd": "warmup",
                "model": self.config.model,
                "idle_unload_seconds": self.config.idleUnloadSeconds,
            ]
            _ = try? self.sendRequestSync(payload)
        }
    }

    public func unload() {
        queue.async {
            guard self.process?.isRunning == true else { return }
            _ = try? self.sendRequestSync(["cmd": "unload"])
        }
    }

    public func transcribe(audioURL: URL, modelOverride: String? = nil) async throws -> ASRTranscriptionResult {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let targetModel = modelOverride ?? self.config.model
                    let payload: [String: Any] = [
                        "cmd": "transcribe",
                        "path": audioURL.path,
                        "model": targetModel,
                        "idle_unload_seconds": self.config.idleUnloadSeconds,
                    ]
                    let response = try self.sendRequestSync(payload)
                    let ok = response["ok"] as? Bool ?? false
                    if !ok {
                        let msg = response["error"] as? String ?? "Unknown worker error"
                        throw ASRClientError.workerError(msg)
                    }
                    let text = (response["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let elapsedMs = response["elapsed_ms"] as? Int ?? 0
                    let loadMs = response["load_ms"] as? Int ?? 0
                    let chunks = response["chunks"] as? Int ?? 1
                    continuation.resume(returning: ASRTranscriptionResult(text: text, elapsedMs: elapsedMs, loadMs: loadMs, chunks: chunks))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func shutdown() {
        queue.sync {
            if let proc = self.process, proc.isRunning {
                proc.terminate()
            }
            self.process = nil
            self.stdinHandle = nil
            self.stdoutHandle = nil
            self.lineBuffer.removeAll()
        }
    }

    private func ensureRunning() throws {
        if let proc = process, proc.isRunning {
            return
        }
        process = nil
        stdinHandle = nil
        stdoutHandle = nil
        lineBuffer.removeAll()

        let workerDir = resolveWorkerDir()
        let serverScript = workerDir.appendingPathComponent("server.py")
        guard FileManager.default.fileExists(atPath: serverScript.path) else {
            throw ASRClientError.workerNotFound(serverScript.path)
        }

        guard let uvPath = resolveUVExecutable() else {
            throw ASRClientError.uvNotFound
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: uvPath)
        proc.arguments = ["run", "--project", workerDir.path, "python", serverScript.path]
        proc.currentDirectoryURL = workerDir

        var env = ProcessInfo.processInfo.environment
        let extraPath = "/opt/homebrew/bin:/usr/local/bin:\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin"
        env["PATH"] = extraPath + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        env["PYTHONUNBUFFERED"] = "1"
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty, let msg = String(data: data, encoding: .utf8) {
                for rawLine in msg.components(separatedBy: .newlines) {
                    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Skip empty lines and carriage-return progress bars from HuggingFace downloads
                    guard !line.isEmpty, !line.contains("\r") else { continue }
                    VoxLog.info("[vox-worker] \(line)")
                }
            }
        }

        do {
            try proc.run()
        } catch {
            throw ASRClientError.processStartFailed(error.localizedDescription)
        }

        self.process = proc
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stdoutHandle = stdoutPipe.fileHandleForReading
    }

    private func resetProcessState() {
        if let proc = self.process, proc.isRunning {
            proc.terminate()
        }
        self.process = nil
        self.stdinHandle = nil
        self.stdoutHandle = nil
        self.lineBuffer.removeAll()
    }

    private func sendRequestSync(_ payload: [String: Any], allowRetry: Bool = true) throws -> [String: Any] {
        do {
            try ensureRunning()
            guard let stdinHandle, let stdoutHandle else {
                throw ASRClientError.processStartFailed("Worker pipes unavailable")
            }

            var data = try JSONSerialization.data(withJSONObject: payload)
            data.append(0x0A) // newline
            try stdinHandle.write(contentsOf: data)

            let lineData = try readLineSync(from: stdoutHandle)
            guard
                let obj = try JSONSerialization.jsonObject(with: lineData) as? [String: Any]
            else {
                let raw = String(data: lineData, encoding: .utf8) ?? "<binary>"
                throw ASRClientError.invalidResponse(raw)
            }
            return obj
        } catch {
            if allowRetry {
                VoxLog.info("ASR worker request failed (\(error.localizedDescription)); restarting worker and retrying once")
                resetProcessState()
                return try sendRequestSync(payload, allowRetry: false)
            }
            throw error
        }
    }

    private func readLineSync(from handle: FileHandle) throws -> Data {
        while true {
            if let nlIndex = lineBuffer.firstIndex(of: 0x0A) {
                let line = lineBuffer.subdata(in: 0..<nlIndex)
                lineBuffer.removeSubrange(0...nlIndex)
                return line
            }
            let chunk = handle.availableData
            if chunk.isEmpty {
                throw ASRClientError.invalidResponse("Worker exited unexpectedly")
            }
            lineBuffer.append(chunk)
        }
    }

    private func resolveWorkerDir() -> URL {
        if let configured = config.workerDir, !configured.isEmpty {
            return URL(fileURLWithPath: VoxConfig.expandTilde(configured), isDirectory: true)
        }
        // Check inside .app bundle Resources/worker first
        if let resourceURL = Bundle.main.resourceURL?.appendingPathComponent("worker", isDirectory: true),
           FileManager.default.fileExists(atPath: resourceURL.appendingPathComponent("server.py").path) {
            return resourceURL
        }
        // Fallback to ~/Developer/vox/worker
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Developer/vox/worker", isDirectory: true)
    }

    private func resolveUVExecutable() -> String? {
        if let configured = config.uvPath, !configured.isEmpty {
            let expanded = VoxConfig.expandTilde(configured)
            if FileManager.default.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }
        let candidates = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/uv").path,
            "/opt/homebrew/bin/uv",
            "/usr/local/bin/uv",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }
}
