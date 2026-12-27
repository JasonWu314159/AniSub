import Foundation
import SwiftUI

public struct RubySegment: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let surface: String
    public let hiragana: String?

    public init(id: UUID = UUID(), surface: String, hiragana: String? = nil) {
        self.id = id
        self.surface = surface
        self.hiragana = hiragana
    }
}

public enum FuriganaDisplayMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case rubyAbove = "rubyAbove"
    case fullLine = "fullLine"
    case both = "both"
    case off = "off"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .rubyAbove: return "漢字上方標註（ふりがな）"
        case .fullLine: return "整行平假名拼音"
        case .both: return "上方標註 ＋ 整行平假名"
        case .off: return "關閉平假名標註"
        }
    }

    public var shortName: String {
        switch self {
        case .rubyAbove: return "漢字標註"
        case .fullLine: return "整行假名"
        case .both: return "標註+整行"
        case .off: return "關閉"
        }
    }
}

public struct SubtitleLine: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public var originalText: String
    public var rubySegments: [RubySegment]
    public var fullHiragana: String?
    public var fullRomaji: String?
    public var translatedText: String?
    public var screenChineseHint: String?
    public var isVisionRefined: Bool
    public var isScreenFallback: Bool
    public var isFinal: Bool

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        originalText: String,
        rubySegments: [RubySegment] = [],
        fullHiragana: String? = nil,
        fullRomaji: String? = nil,
        translatedText: String? = nil,
        screenChineseHint: String? = nil,
        isVisionRefined: Bool = false,
        isScreenFallback: Bool = false,
        isFinal: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.originalText = originalText
        self.rubySegments = rubySegments
        self.fullHiragana = fullHiragana
        self.fullRomaji = fullRomaji
        self.translatedText = translatedText
        self.screenChineseHint = screenChineseHint
        self.isVisionRefined = isVisionRefined
        self.isScreenFallback = isScreenFallback
        self.isFinal = isFinal
    }
}

public enum ScreenContentStrategy: String, CaseIterable, Identifiable, Codable, Sendable {
    case smartFusion = "smartFusion"
    case screenGuidedStrict = "screenGuidedStrict"
    case audioOnly = "audioOnly"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .smartFusion: return "智慧融合（推薦：原聲聽寫＋畫面中字精準裁切與聽漏補全）"
        case .screenGuidedStrict: return "嚴格對齊畫面中字（僅顯示有中字的台詞，聽漏自動補日文）"
        case .audioOnly: return "僅語音聽寫（只用中字對齊時間，不以中字補全內容）"
        }
    }

    public var shortName: String {
        switch self {
        case .smartFusion: return "智慧融合"
        case .screenGuidedStrict: return "嚴格對齊中字"
        case .audioOnly: return "僅語音聽寫"
        }
    }
}

public enum SubtitleRefinementMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "auto"
    case appleIntelligence = "appleIntelligence"
    case cloudOrLocalLLM = "cloudOrLocalLLM"
    case timingOnly = "timingOnly"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "自動選擇（有 API/本機模型優先 AI 校對，否則端側／幀對齊）"
        case .appleIntelligence: return "Apple 端側模型離線校對（FoundationModels）"
        case .cloudOrLocalLLM: return "雲端／本機 LLM 精準校對（Gemini／OpenAI／Ollama）"
        case .timingOnly: return "僅視覺幀對齊與自動斷句（完全不改字）"
        }
    }

    public var shortName: String {
        switch self {
        case .auto: return "自動校對"
        case .appleIntelligence: return "Apple 端側"
        case .cloudOrLocalLLM: return "LLM 校對"
        case .timingOnly: return "僅幀對齊"
        }
    }
}

public enum VideoQualityMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case losslessRaw = "losslessRaw"
    case highBitrateHEVC = "highBitrateHEVC"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .losslessRaw: return "原畫無損直通（不壓縮・最高畫質）"
        case .highBitrateHEVC: return "超高畫質 HEVC（30 Mbps・省記憶體）"
        }
    }

    public var shortName: String {
        switch self {
        case .losslessRaw: return "原畫無損"
        case .highBitrateHEVC: return "HEVC 30M"
        }
    }
}

public enum ASREngineKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case appleSpeechAnalyzer = "appleSpeechAnalyzer"
    case appleLegacySpeech = "appleLegacySpeech"
    case localWhisper = "localWhisper"
    case cloudAPI = "cloudAPI"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleSpeechAnalyzer: return "Apple 原生離線 (SpeechAnalyzer)"
        case .appleLegacySpeech: return "Apple 離線相容 (SFSpeech)"
        case .localWhisper: return "本機 Whisper（超前緩衝高精準）"
        case .cloudAPI: return "雲端 AI API (Gemini / OpenAI)"
        }
    }

    public var shortName: String {
        switch self {
        case .appleSpeechAnalyzer: return "Apple 原生"
        case .appleLegacySpeech: return "Apple SFSpeech"
        case .localWhisper: return "本機 Whisper"
        case .cloudAPI: return "雲端 AI"
        }
    }

    public var recommendedDelaySeconds: Double {
        switch self {
        case .appleSpeechAnalyzer, .appleLegacySpeech: return 3.0
        case .localWhisper: return 5.0
        case .cloudAPI: return 5.5
        }
    }
}

public enum LocalWhisperMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case cli = "cli"
    case httpServer = "httpServer"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .cli: return "whisper-cli 指令 (whisper.cpp)"
        case .httpServer: return "本機 HTTP Server (mlx-whisper / whisper.cpp server)"
        }
    }
}

public enum CloudProviderKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case gemini = "gemini"
    case openAI = "openAI"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .gemini: return "Google Gemini API"
        case .openAI: return "OpenAI / 相容 API (Whisper / GPT-4o)"
        }
    }
}

public enum TranslationProviderKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case appleNative = "appleNative"
    case cloudAI = "cloudAI"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .appleNative: return "Apple 原生離線翻譯 (日 → 繁中)"
        case .cloudAI: return "雲端 AI 翻譯 (Gemini / OpenAI)"
        }
    }
}

public enum OverlayTheme: String, CaseIterable, Identifiable, Codable, Sendable {
    case cinemaGold = "cinemaGold"
    case sakuraInk = "sakuraInk"
    case frostWhite = "frostWhite"
    case midnightCyan = "midnightCyan"
    case highContrast = "highContrast"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .cinemaGold: return "電影白金（假名淡藍）"
        case .sakuraInk: return "和風櫻墨（假名粉櫻）"
        case .frostWhite: return "極簡霧白"
        case .midnightCyan: return "深海冰藍"
        case .highContrast: return "高對比字幕"
        }
    }

    public var originalColor: Color {
        switch self {
        case .cinemaGold: return Color.white.opacity(0.96)
        case .sakuraInk: return Color.white.opacity(0.96)
        case .frostWhite: return Color.white.opacity(0.92)
        case .midnightCyan: return Color(red: 0.85, green: 0.95, blue: 1.0)
        case .highContrast: return Color.white
        }
    }

    public var furiganaColor: Color {
        switch self {
        case .cinemaGold: return Color(red: 0.68, green: 0.92, blue: 1.0)
        case .sakuraInk: return Color(red: 1.0, green: 0.76, blue: 0.84)
        case .frostWhite: return Color.white.opacity(0.76)
        case .midnightCyan: return Color(red: 0.48, green: 0.96, blue: 0.90)
        case .highContrast: return Color(red: 0.55, green: 1.0, blue: 0.65)
        }
    }

    public var translatedColor: Color {
        switch self {
        case .cinemaGold: return Color(red: 1.0, green: 0.90, blue: 0.50)
        case .sakuraInk: return Color(red: 1.0, green: 0.93, blue: 0.74)
        case .frostWhite: return Color.white.opacity(0.86)
        case .midnightCyan: return Color(red: 0.45, green: 0.93, blue: 0.98)
        case .highContrast: return Color(red: 1.0, green: 0.96, blue: 0.25)
        }
    }

    public var backgroundTint: Color {
        switch self {
        case .cinemaGold: return Color.black
        case .sakuraInk: return Color(red: 0.09, green: 0.07, blue: 0.11)
        case .frostWhite: return Color(red: 0.10, green: 0.11, blue: 0.14)
        case .midnightCyan: return Color(red: 0.04, green: 0.08, blue: 0.15)
        case .highContrast: return Color.black
        }
    }
}

public struct AnimeEpisodeItem: Identifiable, Equatable, Sendable {
    public let id: String        // sn value or href
    public let label: String     // e.g. "1", "2", "12"
    public let urlString: String // full absolute URL
    public let isCurrent: Bool

    public init(id: String, label: String, urlString: String, isCurrent: Bool) {
        self.id = id
        self.label = label
        self.urlString = urlString
        self.isCurrent = isCurrent
    }
}

public struct AnimePageMetadata: Equatable, Sendable {
    public var title: String
    public var subtitleInfo: String
    public var episodes: [AnimeEpisodeItem]
    public var danmakuEnabled: Bool

    public static let empty = AnimePageMetadata(title: "", subtitleInfo: "", episodes: [], danmakuEnabled: true)
}

public struct WebVideoTelemetry: Equatable, Sendable {
    public var hasVideo: Bool
    public var isPlaying: Bool
    public var currentTime: Double
    public var duration: Double
    public var bufferedAhead: Double
    public var playbackRate: Double
    public var videoRect: CGRect // Viewport bounding rect inside WKWebView (top-left origin, points)

    public static let none = WebVideoTelemetry(
        hasVideo: false,
        isPlaying: false,
        currentTime: 0,
        duration: 0,
        bufferedAhead: 0,
        playbackRate: 1.0,
        videoRect: .zero
    )
}

public enum SubtitleExporter {
    public static func toSRT(lines: [SubtitleLine], includeHiragana: Bool, includeTranslation: Bool) -> String {
        guard let baseTime = lines.first?.timestamp else { return "" }
        var output: [String] = []
        for (index, line) in lines.enumerated() {
            let startOffset = max(0, line.timestamp.timeIntervalSince(baseTime))
            let nextOffset = (index + 1 < lines.count)
                ? max(startOffset + 1.0, lines[index + 1].timestamp.timeIntervalSince(baseTime))
                : startOffset + 3.2
            let endOffset = min(startOffset + 7.5, nextOffset)
            var blockLines = [line.originalText]
            if includeHiragana, let hira = line.fullHiragana, !hira.isEmpty, hira != line.originalText {
                blockLines.append(hira)
            }
            if includeTranslation, let trans = line.translatedText, !trans.isEmpty {
                blockLines.append(trans)
            }
            output.append("\(index + 1)\n\(formatSRTTime(startOffset)) --> \(formatSRTTime(endOffset))\n\(blockLines.joined(separator: "\n"))")
        }
        return output.joined(separator: "\n\n") + "\n"
    }

    private static func formatSRTTime(_ seconds: Double) -> String {
        let msTotal = Int((seconds * 1000).rounded())
        let ms = msTotal % 1000
        let secTotal = msTotal / 1000
        return String(format: "%02d:%02d:%02d,%03d", secTotal / 3600, (secTotal / 60) % 60, secTotal % 60, ms)
    }
}
