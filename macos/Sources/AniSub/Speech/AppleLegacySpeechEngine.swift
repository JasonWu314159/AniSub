import AVFoundation
import Foundation
@preconcurrency import Speech

/// Apple SFSpeechRecognizer tuned for continuous Japanese anime speech with fast silence rotation
/// and automatic 16kHz Mono PCM conversion.
public final class AppleLegacySpeechEngine: TranscriptionEngine, @unchecked Sendable {

    private let stateLock = NSLock()
    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    private var onResultCallback: (@Sendable (TranscriptionResultEvent) -> Void)?
    private var onErrorCallback: (@Sendable (Error) -> Void)?
    private var onStatusCallback: (@Sendable (String) -> Void)?

    private var isRunning = false
    private var preferOnDevice = true
    private var sessionStartTime = Date()
    private var lastNonSilentTime = Date()
    private var latestPartialText = ""
    private var sessionGeneration: Int = 0
    private var restartMonitorTask: Task<Void, Never>?

    public init() {}

    public func start(
        config: TranscriptionEngineConfig,
        onStatus: @escaping @Sendable (String) -> Void,
        onResult: @escaping @Sendable (TranscriptionResultEvent) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) async throws {
        await stop()

        let authStatus = await requestSpeechAuthorization()
        guard authStatus == .authorized else {
            throw TranscriptionError.permissionDenied(
                "需要語音辨識權限：請在「系統設定 → 隱私權與安全性 → 語音辨識」中允許 AniSub。"
            )
        }

        guard let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "ja-JP")),
              speechRecognizer.isAvailable else {
            throw TranscriptionError.engineFailure("Apple 日文語音辨識器目前無法使用。")
        }

        stateLock.withLock {
            self.recognizer = speechRecognizer
            self.onResultCallback = onResult
            self.onErrorCallback = onError
            self.onStatusCallback = onStatus
            self.isRunning = true
            self.preferOnDevice = speechRecognizer.supportsOnDeviceRecognition
            self.latestPartialText = ""
            self.lastNonSilentTime = Date()
        }

        startRecognitionSession()

        let modeNote = speechRecognizer.supportsOnDeviceRecognition ? "離線" : "系統服務"
        onStatus("Apple 日文 \(modeNote)超前辨識中")

        let monitor = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard let self else { break }
                if self.checkShouldRotate() {
                    self.rotateSession()
                }
            }
        }
        stateLock.withLock { self.restartMonitorTask = monitor }
    }

    public func appendAudio(_ buffer: SendableAudioBuffer) {
        let request = stateLock.withLock { () -> SFSpeechAudioBufferRecognitionRequest? in
            guard isRunning else { return nil }
            if buffer.rmsLevel > 0.01 {
                lastNonSilentTime = Date()
            }
            return recognitionRequest
        }
        guard let request else { return }
        if let converted = AudioPCMUtilities.convert(buffer: buffer.buffer, to: AudioPCMUtilities.whisperFormat) {
            request.append(converted)
        } else {
            request.append(buffer.buffer)
        }
    }

    public func stop() async {
        let (task, req, monitor) = stateLock.withLock { () -> (SFSpeechRecognitionTask?, SFSpeechAudioBufferRecognitionRequest?, Task<Void, Never>?) in
            let vals = (recognitionTask, recognitionRequest, restartMonitorTask)
            isRunning = false
            sessionGeneration &+= 1
            recognitionTask = nil
            recognitionRequest = nil
            restartMonitorTask = nil
            latestPartialText = ""
            return vals
        }
        monitor?.cancel()
        req?.endAudio()
        task?.cancel()
    }

    private func checkShouldRotate() -> Bool {
        stateLock.withLock {
            guard isRunning else { return false }
            let sessionAge = Date().timeIntervalSince(sessionStartTime)
            let silenceAge = Date().timeIntervalSince(lastNonSilentTime)
            if sessionAge > 8 && silenceAge > 0.70 && !latestPartialText.isEmpty {
                return true
            }
            if sessionAge > 32 {
                return true
            }
            return false
        }
    }

    private func rotateSession() {
        let (finalText, resultCb) = stateLock.withLock { () -> (String, (@Sendable (TranscriptionResultEvent) -> Void)?) in
            let text = latestPartialText
            latestPartialText = ""
            return (text, onResultCallback)
        }
        if !finalText.isEmpty {
            resultCb?(TranscriptionResultEvent(text: finalText, isFinal: true))
        }
        startRecognitionSession()
    }

    private func startRecognitionSession() {
        let setup = stateLock.withLock { () -> (SFSpeechRecognizer, SFSpeechAudioBufferRecognitionRequest, Int)? in
            guard isRunning, let speechRecognizer = self.recognizer else { return nil }
            self.recognitionRequest?.endAudio()
            self.recognitionTask?.cancel()
            self.sessionGeneration &+= 1
            let gen = self.sessionGeneration
            self.sessionStartTime = Date()
            self.latestPartialText = ""

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            if self.preferOnDevice && speechRecognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }
            self.recognitionRequest = request
            return (speechRecognizer, request, gen)
        }

        guard let (speechRecognizer, request, generation) = setup else { return }

        let task = speechRecognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }

            let (isCurrent, onResult, onError) = self.stateLock.withLock {
                (self.isRunning && self.sessionGeneration == generation, self.onResultCallback, self.onErrorCallback)
            }
            guard isCurrent else { return }

            if let result {
                let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                let isFinal = result.isFinal
                if !text.isEmpty {
                    self.stateLock.withLock { self.latestPartialText = isFinal ? "" : text }
                    onResult?(TranscriptionResultEvent(text: text, isFinal: isFinal))
                }
                if isFinal {
                    self.startRecognitionSession()
                    return
                }
            }

            if let error {
                let nsErr = error as NSError
                let shouldFallback = self.stateLock.withLock { () -> Bool in
                    if self.preferOnDevice && [1101, 1107, 1110, 201, 209].contains(nsErr.code) {
                        self.preferOnDevice = false
                        return true
                    }
                    return false
                }
                if shouldFallback {
                    self.onStatusCallback?("Apple 日文系統超前辨識中")
                    self.startRecognitionSession()
                    return
                }
                if [203, 209, 216, 301, 1110].contains(nsErr.code) {
                    self.rotateSession()
                } else {
                    onError?(error)
                }
            }
        }

        stateLock.withLock {
            if self.sessionGeneration == generation {
                self.recognitionTask = task
            } else {
                task.cancel()
            }
        }
    }

    private func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined { return current }
        return await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
        }
    }
}
