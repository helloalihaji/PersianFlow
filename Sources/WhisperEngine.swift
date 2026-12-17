import Foundation

enum WhisperEngineError: LocalizedError {
    case binaryNotFound
    case modelNotFound(String)
    case serverNotReady
    case serverFailed(String)
    case emptyTranscript
    case ffmpegNotFound

    var errorDescription: String? {
        switch self {
        case .binaryNotFound: "whisper-server not found (install via brew install whisper-cpp)"
        case .modelNotFound(let dir): "persian-v3-turbo model not found in \(dir)"
        case .serverNotReady: "Whisper engine is still warming up…"
        case .serverFailed(let msg): "Whisper error: \(msg)"
        case .emptyTranscript: "No speech detected"
        case .ffmpegNotFound: "ffmpeg not found for audio conversion"
        }
    }
}

private struct WhisperJSONResponse: Decodable {
    let text: String?
    let error: String?
}

@MainActor
final class WhisperEngine {
    var onReadyStateChange: ((Bool, String?) -> Void)?

    private(set) var isReady = false
    private(set) var isStarting = false
    private(set) var lastError: String?
    private(set) var activeModelName: String = "persian-v3-turbo"

    private var serverProcess: Process?
    private let port: Int = 18178
    private var startupTask: Task<Void, Never>?

    private var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    static func resolveServerBinary() -> String? {
        let candidates = [
            "/opt/homebrew/bin/whisper-server",
            "/usr/local/bin/whisper-server",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func resolveFFmpegBinary() -> String? {
        let candidates = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func startIfNeeded() {
        if isReady, let proc = serverProcess, proc.isRunning {
            return
        }
        if isStarting { return }

        guard let binary = Self.resolveServerBinary() else {
            markNotReady(error: WhisperEngineError.binaryNotFound.localizedDescription)
            return
        }
        guard let modelURL = FlowSettings.resolveModelURL() else {
            markNotReady(error: WhisperEngineError.modelNotFound(FlowSettings.modelsDirectoryURL.path).localizedDescription)
            return
        }

        stop()
        cleanupStaleServerOnPort()
        activeModelName = modelURL.lastPathComponent
        isStarting = true
        lastError = nil
        onReadyStateChange?(false, nil)

        FlowLog.write("Starting whisper-server on 127.0.0.1:\(port) with model \(modelURL.lastPathComponent)")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = [
            "-m", modelURL.path,
            "-l", "fa",
            "--host", "127.0.0.1",
            "--port", String(port),
            "-bs", "1",
            "-bo", "1",
            "-t", "6",
            "--suppress-nst",
            "-nth", "0.60",
        ]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        Self.attachPipeLogger(pipe)
        Self.attachTerminationHandler(process) { [weak self] status, proc in
            Task { @MainActor [weak self] in
                guard let self, self.serverProcess === proc else { return }
                FlowLog.write("whisper-server exited with status \(status)")
                self.isReady = false
                self.isStarting = false
                self.serverProcess = nil
                self.onReadyStateChange?(false, "Whisper engine stopped (status \(status))")
            }
        }

        do {
            try process.run()
            serverProcess = process
        } catch {
            markNotReady(error: "Failed to launch whisper-server: \(error.localizedDescription)")
            return
        }

        startupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let healthy = await self.waitForHealthy(timeoutSeconds: 60)
            guard !Task.isCancelled else { return }
            self.isStarting = false
            if healthy {
                self.isReady = true
                self.lastError = nil
                FlowLog.write("whisper-server is READY on port \(self.port)")
                self.onReadyStateChange?(true, nil)
            } else {
                self.markNotReady(error: "Whisper engine timed out while loading model")
            }
        }
    }

    func restart() {
        stop()
        startIfNeeded()
    }

    func stop() {
        startupTask?.cancel()
        startupTask = nil
        if let proc = serverProcess {
            serverProcess = nil
            if proc.isRunning {
                proc.terminate()
            }
        }
        isReady = false
        isStarting = false
    }

    private func cleanupStaleServerOnPort() {
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-f", "whisper-server.*--port \(port)"]
        pkill.standardOutput = FileHandle.nullDevice
        pkill.standardError = FileHandle.nullDevice
        try? pkill.run()
        pkill.waitUntilExit()
    }

    func transcribeWithAutoRetry(wavData: Data, language: String) async throws -> String {
        do {
            return try await transcribe(wavData: wavData, language: language)
        } catch WhisperEngineError.emptyTranscript {
            throw WhisperEngineError.emptyTranscript
        } catch {
            FlowLog.write("Transcribe attempt 1 failed (\(error.localizedDescription)); restarting whisper-server and retrying once…")
            restart()
            let healthy = await waitForHealthy(timeoutSeconds: 30)
            guard healthy else { throw error }
            isReady = true
            isStarting = false
            return try await transcribe(wavData: wavData, language: language)
        }
    }

    func transcribe(wavData: Data, language: String) async throws -> String {
        if !isReady {
            if !isStarting {
                startIfNeeded()
            }
            let healthy = await waitForHealthy(timeoutSeconds: 30)
            guard healthy else {
                throw WhisperEngineError.serverNotReady
            }
            isReady = true
            isStarting = false
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()

        func appendField(_ name: String, _ value: String) {
            body.append(contentsOf: "--\(boundary)\r\n".utf8)
            body.append(contentsOf: "Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8)
            body.append(contentsOf: "\(value)\r\n".utf8)
        }

        body.append(contentsOf: "--\(boundary)\r\n".utf8)
        body.append(contentsOf: "Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".utf8)
        body.append(contentsOf: "Content-Type: audio/wav\r\n\r\n".utf8)
        body.append(wavData)
        body.append(contentsOf: "\r\n".utf8)

        appendField("temperature", "0.0")
        appendField("temperature_inc", "0.2")
        appendField("response_format", "json")
        appendField("language", language)
        body.append(contentsOf: "--\(boundary)--\r\n".utf8)

        var request = URLRequest(url: baseURL.appendingPathComponent("inference"))
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        let startedAt = Date()
        let (data, response) = try await URLSession.shared.data(for: request)
        let elapsed = Date().timeIntervalSince(startedAt)

        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "HTTP error"
            throw WhisperEngineError.serverFailed(msg)
        }

        let decoded = try JSONDecoder().decode(WhisperJSONResponse.self, from: data)
        if let err = decoded.error, !err.isEmpty {
            throw WhisperEngineError.serverFailed(err)
        }

        let cleaned = Self.cleanTranscript(decoded.text ?? "")
        FlowLog.write(String(format: "Transcribed %d chars in %.2fs", cleaned.count, elapsed))
        if cleaned.isEmpty {
            throw WhisperEngineError.emptyTranscript
        }
        return cleaned
    }

    func transcribeMediaFile(url: URL, language: String) async throws -> String {
        guard let ffmpeg = Self.resolveFFmpegBinary() else {
            throw WhisperEngineError.ffmpegNotFound
        }

        let tmpWav = FileManager.default.temporaryDirectory
            .appendingPathComponent("persianflow-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpWav) }

        try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffmpeg)
            proc.arguments = [
                "-y", "-i", url.path,
                "-vn", "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le",
                tmpWav.path,
            ]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                throw WhisperEngineError.serverFailed("ffmpeg failed to decode \(url.lastPathComponent)")
            }
        }.value

        let wavData = try Data(contentsOf: tmpWav)
        return try await transcribe(wavData: wavData, language: language)
    }

    private func waitForHealthy(timeoutSeconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if let proc = serverProcess, !proc.isRunning { return false }

            var req = URLRequest(url: baseURL)
            req.timeoutInterval = 1.5
            if let (_, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200..<500).contains(http.statusCode) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return false
    }

    private func markNotReady(error: String) {
        isReady = false
        isStarting = false
        lastError = error
        FlowLog.write("WhisperEngine error: \(error)")
        onReadyStateChange?(false, error)
    }

    private nonisolated static func attachPipeLogger(_ pipe: Pipe) {
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8) {
                for line in text.split(separator: "\n") where line.contains("error") || line.contains("listening") || line.contains("GPU name") {
                    FlowLog.write("[whisper-server] \(line)")
                }
            }
        }
    }

    private nonisolated static func attachTerminationHandler(
        _ process: Process,
        onExit: @escaping @Sendable (Int32, Process) -> Void
    ) {
        process.terminationHandler = { terminated in
            onExit(terminated.terminationStatus, terminated)
        }
    }

    static func cleanTranscript(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let artifacts = ["[BLANK_AUDIO]", "(موسیقی)", "[موسیقی]", "[MUSIC]", "[SILENCE]"]
        for artifact in artifacts {
            text = text.replacingOccurrences(of: artifact, with: "")
        }
        // Collapse multiline whisper segment linebreaks into single spaces for inline dictation
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
