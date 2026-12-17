import Foundation

public enum WhisperError: Error, LocalizedError {
    case binaryNotFound
    case modelNotFound(String)
    case executionFailed(Int32, String)
    case audioStoreError(String)
    case timedOut
    
    public var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            return "whisper-cli バイナリが見つかりません。Homebrew (brew install whisper-cpp) 等を確認してください。"
        case .modelNotFound(let path):
            return "Whisperモデルが見つかりません: \(path)"
        case .executionFailed(let code, let err):
            return "Whisper実行エラー (code \(code)): \(err)"
        case .audioStoreError(let msg):
            return "音声ファイル保存エラー: \(msg)"
        case .timedOut:
            return "Whisper処理がタイムアウトしました。"
        }
    }
}

public final class WhisperService: @unchecked Sendable {
    public static let shared = WhisperService()
    
    private let binaryPaths: [String] = [
        "/opt/homebrew/bin/whisper-cli",
        "/usr/local/bin/whisper-cli",
        "/opt/homebrew/bin/whisper-cpp",
        "/usr/local/bin/whisper-cpp"
    ]
    private let serverBinaryPaths: [String] = [
        "/opt/homebrew/bin/whisper-server",
        "/usr/local/bin/whisper-server"
    ]
    private let server = WhisperServerManager()
    
    private init() {}
    
    public func findWhisperBinary() -> String? {
        for path in binaryPaths {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }
    
    public func findServerBinary() -> String? {
        for path in serverBinaryPaths {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }
    
    /// Stops the resident whisper-server (if any). Call on app quit.
    public func stopServer() {
        server.stop()
    }
    
    /// Transcribes 16kHz WAV audio samples using whisper-cli.
    public func transcribe(
        samples: [Float],
        modelPath: String,
        initialPrompt: String? = nil,
        language: String = "ja",
        threads: Int = 4
    ) async throws -> (text: String, durationSeconds: Double) {
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw WhisperError.modelNotFound(modelPath)
        }
        
        let tempWavURL = TemporaryAudioStore.shared.createTempAudioFileURL(prefix: "whisper_in")
        defer {
            let deleteAudio = SettingsStore.shared.settings.deleteAudioAfterProcessing
            if deleteAudio {
                TemporaryAudioStore.shared.cleanupFile(at: tempWavURL)
            }
        }
        
        do {
            try TemporaryAudioStore.shared.writeWAVFile(samples: samples, sampleRate: 16000, destinationURL: tempWavURL)
        } catch {
            throw WhisperError.audioStoreError(error.localizedDescription)
        }
        
        if SettingsStore.shared.settings.useWhisperServer ?? true, let serverBinary = findServerBinary() {
            do {
                return try await runServerRequest(
                    serverBinary: serverBinary,
                    wavURL: tempWavURL,
                    modelPath: modelPath,
                    initialPrompt: initialPrompt,
                    language: language,
                    threads: threads
                )
            } catch {
                AppLogger.shared.warn("whisper-server failed, falling back to whisper-cli: \(error.localizedDescription)")
                // A hung or broken server must not be reused; the next call starts a fresh one.
                server.stop()
            }
        } else {
            server.stop()
        }
        
        guard let binary = findWhisperBinary() else {
            throw WhisperError.binaryNotFound
        }
        return try await runWhisperProcess(
            binaryPath: binary,
            modelPath: modelPath,
            wavPath: tempWavURL.path,
            initialPrompt: initialPrompt,
            language: language,
            threads: threads
        )
    }
    
    private func runServerRequest(
        serverBinary: String,
        wavURL: URL,
        modelPath: String,
        initialPrompt: String?,
        language: String,
        threads: Int
    ) async throws -> (text: String, durationSeconds: Double) {
        let port = try await server.ensureStarted(binary: serverBinary, modelPath: modelPath, language: language, threads: threads)
        let started = Date()
        let wavData: Data
        do {
            wavData = try Data(contentsOf: wavURL)
        } catch {
            throw WhisperError.audioStoreError(error.localizedDescription)
        }
        
        let boundary = "LocalVoice-\(UUID().uuidString)"
        var body = Data()
        func append(_ string: String) { body.append(Data(string.utf8)) }
        func field(_ name: String, _ value: String) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
        body.append(wavData)
        append("\r\n")
        if let prompt = initialPrompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            field("prompt", prompt)
        }
        // temperature=0, -bo 5 -bs 5 in the server match whisper-cli's defaults (server defaults differ and change 2/28 outputs)
        field("response_format", "text")
        field("temperature", "0")
        append("--\(boundary)--\r\n")
        
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/inference")!)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        request.timeoutInterval = 120
        
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await WhisperServerManager.session.data(for: request)
        } catch {
            throw WhisperError.executionFailed(-1, error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw WhisperError.executionFailed(Int32(code), String(decoding: data, as: UTF8.self).suffix(400).description)
        }
        return (text: cleanWhisperOutput(String(decoding: data, as: UTF8.self)), durationSeconds: Date().timeIntervalSince(started))
    }
    
    private func runWhisperProcess(
        binaryPath: String,
        modelPath: String,
        wavPath: String,
        initialPrompt: String?,
        language: String,
        threads: Int
    ) async throws -> (text: String, durationSeconds: Double) {
        var args = [
            "-m", modelPath,
            "-f", wavPath,
            "-l", language,
            "-t", "\(threads)",
            "-nt" // no timestamps
        ]
        if let prompt = initialPrompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append(contentsOf: ["--prompt", prompt])
        }

        let output: ProcessOutput
        do {
            output = try await ProcessRunner.run(executable: binaryPath, arguments: args, timeout: 120)
        } catch {
            throw WhisperError.executionFailed(-1, error.localizedDescription)
        }

        if output.timedOut {
            throw WhisperError.timedOut
        }
        guard output.exitCode == 0 else {
            throw WhisperError.executionFailed(output.exitCode, String(output.stderr.suffix(400)))
        }
        return (text: cleanWhisperOutput(output.stdout), durationSeconds: output.durationSeconds)
    }
    
    private func cleanWhisperOutput(_ raw: String) -> String {
        // Strip whisper output brackets like [00:00:00.000 --> 00:00:04.000] if present
        let pattern = "\\[\\d{2}:\\d{2}:\\d{2}\\.\\d{3}\\s*-->\\s*\\d{2}:\\d{2}:\\d{2}\\.\\d{3}\\]"
        let regex = try? NSRegularExpression(pattern: pattern)
        let stripped = regex?.stringByReplacingMatches(in: raw, options: [], range: NSRange(location: 0, length: raw.utf16.count), withTemplate: "") ?? raw
        
        // Remove special whisper tokens like [BLANK_AUDIO], [MUSIC], etc.
        let tokenPattern = "\\[[A-Z0-9_]+\\]"
        let tokenRegex = try? NSRegularExpression(pattern: tokenPattern)
        let tokenStripped = tokenRegex?.stringByReplacingMatches(in: stripped, options: [], range: NSRange(location: 0, length: stripped.utf16.count), withTemplate: "") ?? stripped
        
        return tokenStripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}


/// Keeps one whisper-server process resident and sends transcription requests to it.
private final class WhisperServerManager: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var modelPath: String?
    private var port = 0
    private var failedAt: Date?
    private static let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("localvoice-whisper-server.pid")
    
    init() { Self.killLeftover() }
    
    /// Kills a whisper-server that an earlier LocalVoice left behind (SIGKILL, crash, pkill skip applicationWillTerminate).
    private static func killLeftover() {
        defer { try? FileManager.default.removeItem(at: pidFile) }
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8), let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return }
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0, String(cString: buf).hasSuffix("/whisper-server") else { return }
        kill(pid, SIGTERM)
    }
    
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        // 127.0.0.1 must never go through a system HTTP proxy
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: 0,
            kCFNetworkProxiesHTTPSEnable as String: 0,
            kCFNetworkProxiesSOCKSEnable as String: 0
        ]
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 120
        return URLSession(configuration: config)
    }()
    
    func ensureStarted(binary: String, modelPath: String, language: String, threads: Int) async throws -> Int {
        let (proc, p): (Process, Int) = try {
            lock.lock()
            defer { lock.unlock() }
            if let process, process.isRunning, self.modelPath == modelPath {
                return (process, port)
            }
            // After a startup failure, use whisper-cli for a while instead of retrying on every chunk.
            if let failedAt, Date().timeIntervalSince(failedAt) < 300 {
                throw WhisperError.executionFailed(-1, "whisper-server startup failed recently")
            }
            if let old = process, old.isRunning { old.terminate() }
            
            let newPort = Self.freePort()
            guard newPort > 0 else { throw WhisperError.executionFailed(-1, "no free port for whisper-server") }
            let newProcess = Process()
            newProcess.executableURL = URL(fileURLWithPath: binary)
            newProcess.arguments = [
                "-m", modelPath,
                "--host", "127.0.0.1",
                "--port", "\(newPort)",
                "-l", language,
                "-t", "\(threads)",
                "-nt",
                "-bo", "5",
                "-bs", "5"
            ]
            newProcess.standardInput = FileHandle.nullDevice
            newProcess.standardOutput = FileHandle.nullDevice
            newProcess.standardError = FileHandle.nullDevice
            do {
                try newProcess.run()
            } catch {
                throw WhisperError.executionFailed(-1, "whisper-server launch failed: \(error.localizedDescription)")
            }
            try? "\(newProcess.processIdentifier)".write(to: Self.pidFile, atomically: true, encoding: .utf8)
            process = newProcess
            self.modelPath = modelPath
            port = newPort
            return (newProcess, newPort)
        }()
        
        let deadline = Date().addingTimeInterval(60) // cold model load on a busy 8GB Mac can be slow
        while Date() < deadline {
            if !proc.isRunning {
                markFailed()
                throw WhisperError.executionFailed(proc.terminationStatus, "whisper-server exited during startup")
            }
            if await Self.isHealthy(port: p) { return p }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        markFailed()
        stop()
        throw WhisperError.timedOut
    }
    
    private func markFailed() {
        lock.lock()
        failedAt = Date()
        lock.unlock()
    }
    
    func stop() {
        lock.lock()
        let proc = process
        process = nil
        modelPath = nil
        port = 0
        lock.unlock()
        try? FileManager.default.removeItem(at: Self.pidFile)
        if let proc, proc.isRunning { proc.terminate() }
    }
    
    private static func isHealthy(port: Int) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return http.statusCode == 200
    }
    
    private static func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard bound == 0 else { return 0 }
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard named == 0 else { return 0 }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}
