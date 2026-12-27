import Foundation
import os

/// Local Whisper engine with exact monotonic chunk timestamps (`speechStartTime`, `speechEndTime`)
/// so look-ahead transcriptions appear in perfect sync with delayed anime video & audio!
public final class LocalWhisperEngine: TranscriptionEngine, @unchecked Sendable {

    private struct TimestampedAudioFrame: Sendable {
        let samples: [Float]
        let captureTime: TimeInterval
    }

    private let segmenter = SpeechChunkSegmenter(
        speechThreshold: 0.012,
        minUtteranceSeconds: 0.9,
        maxUtteranceSeconds: 3.6,
        silenceTriggerSeconds: 0.48
    )

    private let stateLock = OSAllocatedUnfairLock()
    private var config: TranscriptionEngineConfig?
    private var onResult: (@Sendable (TranscriptionResultEvent) -> Void)?
    private var onError: (@Sendable (Error) -> Void)?
    private var isRunning = false
    private var continuation: AsyncStream<TimestampedAudioFrame>.Continuation?
    private var workerTask: Task<Void, Never>?

    public init() {}

    public static func detectWhisperCLIPath() -> String? {
        ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli", "/opt/homebrew/bin/whisper-cpp"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    public static func detectWhisperModels() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let dirs = ["\(home)/.cache/whisper", "\(home)/Models/whisper", "\(home)/whisper.cpp/models", "/opt/homebrew/share/whisper-cpp", "\(home)/Downloads"]
        var found: [String] = []
        for dir in dirs {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasPrefix("ggml-") && item.hasSuffix(".bin") {
                found.append("\(dir)/\(item)")
            }
        }
        return found.sorted()
    }

    public func start(
        config: TranscriptionEngineConfig,
        onStatus: @escaping @Sendable (String) -> Void,
        onResult: @escaping @Sendable (TranscriptionResultEvent) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) async throws {
        await stop()

        switch config.whisperMode {
        case .cli:
            let cli = config.whisperCLIPath.isEmpty ? (Self.detectWhisperCLIPath() ?? "") : config.whisperCLIPath
            guard !cli.isEmpty, FileManager.default.isExecutableFile(atPath: cli) else {
                throw TranscriptionError.configurationMissing("找不到 whisper-cli，可透過 `brew install whisper-cpp` 安裝或改用本機 Server。")
            }
            let model = config.whisperModelPath.isEmpty ? (Self.detectWhisperModels().first ?? "") : config.whisperModelPath
            guard !model.isEmpty, FileManager.default.fileExists(atPath: model) else {
                throw TranscriptionError.configurationMissing("找不到 Whisper ggml 模型檔，請於設定中指定模型路徑。")
            }
            onStatus("本機 whisper-cli 超前辨識中")
        case .httpServer:
            guard URL(string: config.whisperServerURL) != nil else {
                throw TranscriptionError.configurationMissing("無效的本機 Whisper Server URL。")
            }
            onStatus("本機 Whisper Server 超前辨識中")
        }

        await segmenter.reset()
        let (stream, cont) = AsyncStream<TimestampedAudioFrame>.makeStream(bufferingPolicy: .bufferingNewest(120))
        stateLock.withLock {
            self.config = config
            self.onResult = onResult
            self.onError = onError
            self.continuation = cont
            self.isRunning = true
        }

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            for await frame in stream {
                if Task.isCancelled { break }
                if let chunk = await self.segmenter.append(samples: frame.samples, captureTime: frame.captureTime) {
                    await self.transcribe(chunk: chunk)
                }
            }
        }
        stateLock.withLock { self.workerTask = task }
    }

    public func appendAudio(_ buffer: SendableAudioBuffer) {
        let (cont, running) = stateLock.withLock { (continuation, isRunning) }
        guard running, let cont else { return }
        let samples = AudioPCMUtilities.extract16kMonoSamples(from: buffer.buffer)
        if !samples.isEmpty {
            cont.yield(TimestampedAudioFrame(samples: samples, captureTime: buffer.captureTime))
        }
    }

    public func stop() async {
        let (cont, task) = stateLock.withLock {
            let v = (continuation, workerTask)
            isRunning = false
            continuation = nil
            workerTask = nil
            return v
        }
        cont?.finish()
        task?.cancel()
        await segmenter.reset()
    }

    private func transcribe(chunk: TimedSpeechChunk) async {
        let (cfg, resultCb, errorCb) = stateLock.withLock { (config, onResult, onError) }
        guard let cfg else { return }
        let wav = AudioPCMUtilities.encodeWAV(samples: chunk.samples, sampleRate: 16_000)

        do {
            let raw: String
            switch cfg.whisperMode {
            case .cli:
                let cli = cfg.whisperCLIPath.isEmpty ? (Self.detectWhisperCLIPath() ?? "") : cfg.whisperCLIPath
                let model = cfg.whisperModelPath.isEmpty ? (Self.detectWhisperModels().first ?? "") : cfg.whisperModelPath
                raw = try await runCLI(wav: wav, cli: cli, model: model)
            case .httpServer:
                raw = try await callServer(wav: wav, endpoint: cfg.whisperServerURL)
            }

            let cleaned = Self.sanitize(raw)
            guard !cleaned.isEmpty else { return }
            resultCb?(TranscriptionResultEvent(
                text: cleaned,
                isFinal: true,
                speechStartTime: chunk.startTime,
                speechEndTime: chunk.endTime
            ))
        } catch is CancellationError {
            return
        } catch {
            errorCb?(error)
        }
    }

    private func runCLI(wav: Data, cli: String, model: String) async throws -> String {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("anisub_\(UUID().uuidString).wav")
        try wav.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        return try await withCheckedThrowingContinuation { cont in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: cli)
            proc.arguments = ["-m", model, "-f", tmp.path, "-l", "ja", "--no-timestamps", "-np"]
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            proc.terminationHandler = { p in
                let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                if p.terminationStatus == 0 {
                    cont.resume(returning: out)
                } else {
                    let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    cont.resume(throwing: TranscriptionError.engineFailure("whisper-cli 錯誤：\(err.prefix(160))"))
                }
            }
            do { try proc.run() } catch { cont.resume(throwing: error) }
        }
    }

    private func callServer(wav: Data, endpoint: String) async throws -> String {
        guard let url = URL(string: endpoint) else {
            throw TranscriptionError.configurationMissing("無效的 Whisper Server URL")
        }
        let boundary = "AniSub-\(UUID().uuidString)"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 18
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wav)
        body.append("\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\nja\r\n".data(using: .utf8)!)
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw TranscriptionError.engineFailure("Whisper Server HTTP 錯誤")
        }
        struct Out: Decodable { let text: String? }
        return (try? JSONDecoder().decode(Out.self, from: data))?.text ?? (String(data: data, encoding: .utf8) ?? "")
    }

    public static func sanitize(_ raw: String) -> String {
        let s = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let ignored: Set<String> = ["[BLANK_AUDIO]", "(silence)", "[SILENCE]", "[MUSIC]", "[音樂]", "♪", "ご視聴ありがとうございました。", "Thank you."]
        if ignored.contains(s) { return "" }
        if s.hasPrefix("[") && s.hasSuffix("]") && s.count < 24 { return "" }
        return s
    }
}
