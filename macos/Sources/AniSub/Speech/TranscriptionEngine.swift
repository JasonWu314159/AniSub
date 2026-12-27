import Foundation

public struct TranscriptionResultEvent: Sendable {
    public let text: String
    public let translatedText: String?
    public let isFinal: Bool
    public let speechStartTime: TimeInterval?
    public let speechEndTime: TimeInterval?

    public init(
        text: String,
        translatedText: String? = nil,
        isFinal: Bool,
        speechStartTime: TimeInterval? = nil,
        speechEndTime: TimeInterval? = nil
    ) {
        self.text = text
        self.translatedText = translatedText
        self.isFinal = isFinal
        self.speechStartTime = speechStartTime
        self.speechEndTime = speechEndTime
    }
}

public struct TranscriptionEngineConfig: Sendable {
    public let bilingualEnabled: Bool
    public let whisperMode: LocalWhisperMode
    public let whisperCLIPath: String
    public let whisperModelPath: String
    public let whisperServerURL: String
    public let cloudProvider: CloudProviderKind
    public let cloudAPIKey: String
    public let cloudModel: String
    public let cloudBaseURL: String
    public let useSingleShotGeminiBilingual: Bool

    public init(
        bilingualEnabled: Bool,
        whisperMode: LocalWhisperMode = .cli,
        whisperCLIPath: String = "",
        whisperModelPath: String = "",
        whisperServerURL: String = "http://127.0.0.1:8080/v1/audio/transcriptions",
        cloudProvider: CloudProviderKind = .gemini,
        cloudAPIKey: String = "",
        cloudModel: String = "gemini-2.5-flash",
        cloudBaseURL: String = "",
        useSingleShotGeminiBilingual: Bool = true
    ) {
        self.bilingualEnabled = bilingualEnabled
        self.whisperMode = whisperMode
        self.whisperCLIPath = whisperCLIPath
        self.whisperModelPath = whisperModelPath
        self.whisperServerURL = whisperServerURL
        self.cloudProvider = cloudProvider
        self.cloudAPIKey = cloudAPIKey
        self.cloudModel = cloudModel
        self.cloudBaseURL = cloudBaseURL
        self.useSingleShotGeminiBilingual = useSingleShotGeminiBilingual
    }
}

public enum TranscriptionError: LocalizedError, Sendable {
    case permissionDenied(String)
    case unsupportedLocaleFallbackToLegacy(String)
    case configurationMissing(String)
    case engineFailure(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let msg): return msg
        case .unsupportedLocaleFallbackToLegacy(let locale):
            return "SpeechAnalyzer 目前不支援 \(locale)，自動切換至 Apple SFSpeech。"
        case .configurationMissing(let msg): return msg
        case .engineFailure(let msg): return msg
        }
    }
}

public protocol TranscriptionEngine: AnyObject, Sendable {
    func start(
        config: TranscriptionEngineConfig,
        onStatus: @escaping @Sendable (String) -> Void,
        onResult: @escaping @Sendable (TranscriptionResultEvent) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) async throws

    func appendAudio(_ buffer: SendableAudioBuffer)
    func stop() async
}
