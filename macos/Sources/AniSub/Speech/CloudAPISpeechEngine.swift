import Foundation
import os

/// Cloud AI Japanese Speech engine (Gemini / OpenAI) preserving exact speech timestamps
/// so look-ahead API responses land at 0 ms delay during delayed anime playback!
public final class CloudAPISpeechEngine: TranscriptionEngine, @unchecked Sendable {

    private struct TimestampedAudioFrame: Sendable {
        let samples: [Float]
        let captureTime: TimeInterval
    }

    private let segmenter = SpeechChunkSegmenter(
        speechThreshold: 0.012,
        minUtteranceSeconds: 0.9,
        maxUtteranceSeconds: 3.8,
        silenceTriggerSeconds: 0.50
    )

    private let stateLock = OSAllocatedUnfairLock()
    private var config: TranscriptionEngineConfig?
    private var onResult: (@Sendable (TranscriptionResultEvent) -> Void)?
    private var onError: (@Sendable (Error) -> Void)?
    private var isRunning = false
    private var continuation: AsyncStream<TimestampedAudioFrame>.Continuation?
    private var workerTask: Task<Void, Never>?

    public init() {}

    public func start(
        config: TranscriptionEngineConfig,
        onStatus: @escaping @Sendable (String) -> Void,
        onResult: @escaping @Sendable (TranscriptionResultEvent) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) async throws {
        await stop()
        guard !config.cloudAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TranscriptionError.configurationMissing("請先在設定中填寫 \(config.cloudProvider.displayName) API Key。")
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

        onStatus("\(config.cloudProvider.displayName) 日文超前辨識中")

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
            switch cfg.cloudProvider {
            case .gemini:
                if let event = try await callGemini(wav: wav, cfg: cfg, chunk: chunk) {
                    resultCb?(event)
                }
            case .openAI:
                let text = try await callOpenAI(wav: wav, cfg: cfg)
                let cleaned = LocalWhisperEngine.sanitize(text)
                if !cleaned.isEmpty {
                    resultCb?(TranscriptionResultEvent(
                        text: cleaned,
                        isFinal: true,
                        speechStartTime: chunk.startTime,
                        speechEndTime: chunk.endTime
                    ))
                }
            }
        } catch is CancellationError {
            return
        } catch {
            errorCb?(error)
        }
    }

    private func callGemini(wav: Data, cfg: TranscriptionEngineConfig, chunk: TimedSpeechChunk) async throws -> TranscriptionResultEvent? {
        let model = cfg.cloudModel.isEmpty ? "gemini-2.5-flash" : cfg.cloudModel
        let root = cfg.cloudBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "https://generativelanguage.googleapis.com"
            : cfg.cloudBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(root)/v1beta/models/\(model):generateContent?key=\(cfg.cloudAPIKey)") else { return nil }

        let wantTrans = cfg.bilingualEnabled && cfg.useSingleShotGeminiBilingual
        let prompt = wantTrans
            ? "Transcribe the Japanese anime dialogue accurately in Japanese (Kanji + Kana). Also translate naturally into Taiwan Traditional Chinese. If only music/SFX/silence, return empty strings. Respond strictly as JSON: {\"original\": \"\", \"translation\": \"\"}."
            : "Transcribe the Japanese anime dialogue accurately in Japanese (Kanji + Kana). If only music/SFX/silence, return empty string. Respond strictly as JSON: {\"original\": \"\"}."

        let payload: [String: Any] = [
            "contents": [[
                "parts": [
                    ["text": prompt],
                    ["inline_data": ["mime_type": "audio/wav", "data": wav.base64EncodedString()]]
                ]
            ]],
            "generationConfig": ["temperature": 0.1, "responseMimeType": "application/json"]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw TranscriptionError.engineFailure("Gemini API 回應錯誤")
        }

        struct GResp: Decodable {
            struct C: Decodable { struct Content: Decodable { struct P: Decodable { let text: String? }; let parts: [P]? }; let content: Content? }
            let candidates: [C]?
        }
        struct Parsed: Decodable { let original: String?; let translation: String? }

        let decoded = try JSONDecoder().decode(GResp.self, from: data)
        guard let jsonStr = decoded.candidates?.first?.content?.parts?.first?.text,
              let jData = jsonStr.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(Parsed.self, from: jData) else { return nil }

        let orig = LocalWhisperEngine.sanitize(parsed.original ?? "")
        guard !orig.isEmpty else { return nil }
        let trans = parsed.translation?.trimmingCharacters(in: .whitespacesAndNewlines)
        return TranscriptionResultEvent(
            text: orig,
            translatedText: (trans?.isEmpty == false) ? trans : nil,
            isFinal: true,
            speechStartTime: chunk.startTime,
            speechEndTime: chunk.endTime
        )
    }

    private func callOpenAI(wav: Data, cfg: TranscriptionEngineConfig) async throws -> String {
        let root = cfg.cloudBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "https://api.openai.com"
            : cfg.cloudBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(root)/v1/audio/transcriptions") else { return "" }

        let model = cfg.cloudModel.isEmpty ? "gpt-4o-mini-transcribe" : cfg.cloudModel
        let boundary = "AniSubOAI-\(UUID().uuidString)"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("Bearer \(cfg.cloudAPIKey)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n\(model)\r\n".data(using: .utf8)!)
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\nja\r\n".data(using: .utf8)!)
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n".data(using: .utf8)!)
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wav)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw TranscriptionError.engineFailure("OpenAI API 回應錯誤")
        }
        struct OResp: Decodable { let text: String? }
        return (try? JSONDecoder().decode(OResp.self, from: data))?.text ?? ""
    }
}
