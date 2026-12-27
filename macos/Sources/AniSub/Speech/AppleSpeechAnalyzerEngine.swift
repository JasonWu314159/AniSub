import AVFoundation
import Foundation
import os
import Speech

@available(macOS 26.0, *)
public final class AppleSpeechAnalyzerEngine: TranscriptionEngine, @unchecked Sendable {

    private let stateLock = OSAllocatedUnfairLock()
    private var analyzer: SpeechAnalyzer?
    private var targetFormat: AVAudioFormat?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var analyzerTask: Task<Void, Never>?
    private var isRunning = false

    public init() {}

    public func start(
        config: TranscriptionEngineConfig,
        onStatus: @escaping @Sendable (String) -> Void,
        onResult: @escaping @Sendable (TranscriptionResultEvent) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) async throws {
        await stop()

        let requestedLocale = Locale(identifier: "ja-JP")

        if SpeechTranscriber.isAvailable,
           let supportedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) {
            let transcriber = SpeechTranscriber(
                locale: supportedLocale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults],
                attributeOptions: []
            )
            try await startWithModule(module: transcriber, locale: supportedLocale, onStatus: onStatus, onError: onError) {
                for try await result in transcriber.results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    onResult(TranscriptionResultEvent(text: text, isFinal: result.isFinal))
                }
            }
            return
        }

        if let dictLocale = await DictationTranscriber.supportedLocale(equivalentTo: requestedLocale) {
            let transcriber = DictationTranscriber(
                locale: dictLocale,
                contentHints: [],
                transcriptionOptions: [.punctuation],
                reportingOptions: [.volatileResults, .frequentFinalization],
                attributeOptions: []
            )
            try await startWithModule(module: transcriber, locale: dictLocale, onStatus: onStatus, onError: onError) {
                for try await result in transcriber.results {
                    let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    onResult(TranscriptionResultEvent(text: text, isFinal: result.isFinal))
                }
            }
            return
        }

        throw TranscriptionError.unsupportedLocaleFallbackToLegacy("ja-JP")
    }

    private func startWithModule(
        module: any SpeechModule,
        locale: Locale,
        onStatus: @escaping @Sendable (String) -> Void,
        onError: @escaping @Sendable (Error) -> Void,
        consumeResults: @escaping @Sendable () async throws -> Void
    ) async throws {
        let reserved = await AssetInventory.reservedLocales
        if !reserved.contains(where: { $0.identifier == locale.identifier }) {
            _ = try? await AssetInventory.reserve(locale: locale)
        }

        let assetStatus = await AssetInventory.status(forModules: [module])
        if assetStatus == .unsupported {
            throw TranscriptionError.unsupportedLocaleFallbackToLegacy(locale.identifier)
        }
        if assetStatus != .installed {
            onStatus("正在下載 Apple 日文語音模型…")
            if let req = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try await req.downloadAndInstall()
            }
        }

        guard let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw TranscriptionError.engineFailure("無法取得 SpeechAnalyzer 相容音訊格式。")
        }

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let speechAnalyzer = SpeechAnalyzer(modules: [module])
        try await speechAnalyzer.prepareToAnalyze(in: bestFormat)

        stateLock.withLock {
            self.analyzer = speechAnalyzer
            self.targetFormat = bestFormat
            self.inputContinuation = continuation
            self.isRunning = true
        }

        onStatus("Apple SpeechAnalyzer 超前辨識中")

        let resTask = Task.detached(priority: .userInitiated) {
            do { try await consumeResults() }
            catch is CancellationError {}
            catch { onError(error) }
        }
        let runTask = Task.detached(priority: .userInitiated) {
            do { try await speechAnalyzer.start(inputSequence: stream) }
            catch is CancellationError {}
            catch { onError(error) }
        }

        stateLock.withLock {
            self.resultsTask = resTask
            self.analyzerTask = runTask
        }
    }

    public func appendAudio(_ buffer: SendableAudioBuffer) {
        let (continuation, format, running) = stateLock.withLock {
            (self.inputContinuation, self.targetFormat, self.isRunning)
        }
        guard running, let continuation, let format,
              let converted = AudioPCMUtilities.convert(buffer: buffer.buffer, to: format) else { return }
        continuation.yield(AnalyzerInput(buffer: converted))
    }

    public func stop() async {
        let (continuation, currentAnalyzer, resTask, runTask) = stateLock.withLock {
            let vals = (self.inputContinuation, self.analyzer, self.resultsTask, self.analyzerTask)
            self.isRunning = false
            self.inputContinuation = nil
            self.analyzer = nil
            self.targetFormat = nil
            self.resultsTask = nil
            self.analyzerTask = nil
            return vals
        }
        continuation?.finish()
        resTask?.cancel()
        runTask?.cancel()
        if let currentAnalyzer {
            // Never allow Apple SpeechAnalyzer finalization to block UI exit or app quit indefinitely
            Task.detached {
                try? await currentAnalyzer.finalizeAndFinishThroughEndOfInput()
            }
        }
    }
}
