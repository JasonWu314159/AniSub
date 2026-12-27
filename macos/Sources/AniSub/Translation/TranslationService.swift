import Foundation
import NaturalLanguage
@preconcurrency import Translation

/// Provides real-time subtitle translation into Traditional Chinese (zh-Hant)
/// using either Apple's native offline Translation framework or Cloud AI (Gemini / OpenAI).
/// Implemented as an actor so TranslationSession access is serialized and completely off the main thread.
public actor TranslationService {

    public enum AvailabilityInfo: Equatable, Sendable {
        case installed
        case downloadable
        case unsupported
        case sameLanguage
    }

    private final class SessionBox: @unchecked Sendable {
        let session: TranslationSession
        init(_ session: TranslationSession) {
            self.session = session
        }
    }

    private var cachedNativeSession: SessionBox?
    private var cachedSourceCode: String?
    private var swiftUISession: SessionBox?
    private var recentCache: [String: String] = [:]

    // Dedicated offline zh-Hant -> ja session for screen-subtitle-guided clause alignment & fallback!
    private var cachedZhToJaSession: SessionBox?
    private var zhToJaSwiftUISession: SessionBox?
    private var zhToJaCache: [String: String] = [:]

    public init() {}

    /// Prepares a SwiftUI-provided TranslationSession (triggering macOS offline pack download if needed)
    /// and retains it inside this actor for subsequent subtitle translations.
    public func attachAndPrepareSwiftUISession(_ session: sending TranslationSession) async {
        let box = SessionBox(session)
        self.swiftUISession = box
        do {
            try await box.session.prepareTranslation()
        } catch {
            // Availability refresh will reflect the current state
        }
    }

    /// Prepares a SwiftUI-provided zh-Hant -> ja TranslationSession for offline screen-subtitle assistance.
    public func attachAndPrepareZhToJaSwiftUISession(_ session: sending TranslationSession) async {
        let box = SessionBox(session)
        self.zhToJaSwiftUISession = box
        do {
            try await box.session.prepareTranslation()
        } catch {
            // Availability refresh will reflect the current state
        }
    }

    public func clearCache() {
        recentCache.removeAll()
        zhToJaCache.removeAll()
        cachedNativeSession = nil
        cachedSourceCode = nil
        cachedZhToJaSession = nil
    }

    /// Checks whether Apple's offline zh-Hant -> ja translation pack is installed.
    public func checkAppleZhToJaAvailability() async -> AvailabilityInfo {
        let source = Locale.Language(identifier: "zh-Hant")
        let target = Locale.Language(identifier: "ja")
        let status = await LanguageAvailability().status(from: source, to: target)
        switch status {
        case .installed: return .installed
        case .supported: return .downloadable
        case .unsupported: return .unsupported
        @unknown default: return .unsupported
        }
    }

    /// Translates an on-screen Traditional Chinese subtitle into natural Japanese completely offline (~30ms)
    /// using Apple's built-in Translation framework, used for clause selection and missed-line fallback!
    public func translateChineseToJapaneseOffline(_ chinese: String) async -> String? {
        let trimmed = chinese.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let hit = zhToJaCache[trimmed] {
            return hit
        }

        var resultText: String?

        if let box = zhToJaSwiftUISession {
            if let resp = try? await box.session.translate(trimmed) {
                resultText = resp.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        if resultText == nil, #available(macOS 26.0, *) {
            let sourceLang = Locale.Language(identifier: "zh-Hant")
            let targetLang = Locale.Language(identifier: "ja")
            let status = await LanguageAvailability().status(from: sourceLang, to: targetLang)
            if status == .installed {
                let box: SessionBox
                if let cached = cachedZhToJaSession {
                    box = cached
                } else {
                    let created = SessionBox(TranslationSession(installedSource: sourceLang, target: targetLang))
                    cachedZhToJaSession = created
                    box = created
                }
                if let resp = try? await box.session.translate(trimmed) {
                    resultText = resp.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        if let valid = resultText, !valid.isEmpty {
            if zhToJaCache.count > 250 {
                zhToJaCache.removeAll(keepingCapacity: true)
            }
            zhToJaCache[trimmed] = valid
            return valid
        }
        return nil
    }

    /// Checks whether Apple's offline translation pack is installed for a source language -> zh-Hant.
    public func checkAppleAvailability(sourceLanguageCode: String) async -> AvailabilityInfo {
        if isTraditionalChinese(code: sourceLanguageCode) {
            return .sameLanguage
        }
        let source = Locale.Language(identifier: normalizeAppleLanguageID(sourceLanguageCode))
        let target = Locale.Language(identifier: "zh-Hant")
        let status = await LanguageAvailability().status(from: source, to: target)
        switch status {
        case .installed: return .installed
        case .supported: return .downloadable
        case .unsupported: return .unsupported
        @unknown default: return .unsupported
        }
    }

    /// Translates subtitle text into Traditional Chinese (zh-Hant).
    /// Returns `nil` when the input is already Traditional Chinese or empty.
    public func translate(
        text: String,
        sourceHintCode: String?,
        provider: TranslationProviderKind,
        cloudProvider: CloudProviderKind,
        cloudAPIKey: String,
        cloudModel: String,
        cloudBaseURL: String
    ) async throws -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Detect dominant language to skip translating Traditional Chinese into itself
        let resolvedSource = resolveSourceLanguage(text: trimmed, hintCode: sourceHintCode)
        if isTraditionalChinese(code: resolvedSource) {
            return nil
        }

        let cacheKey = "\(provider.rawValue)|\(resolvedSource)|\(trimmed)"
        if let hit = recentCache[cacheKey] {
            return hit
        }

        let translated: String?
        switch provider {
        case .appleNative:
            translated = try await translateWithApple(text: trimmed, sourceCode: resolvedSource)
        case .cloudAI:
            translated = try await translateWithCloudAI(
                text: trimmed,
                cloudProvider: cloudProvider,
                apiKey: cloudAPIKey,
                model: cloudModel,
                baseURL: cloudBaseURL
            )
        }

        if let translated, !translated.isEmpty {
            if recentCache.count > 200 {
                recentCache.removeAll(keepingCapacity: true)
            }
            recentCache[cacheKey] = translated
            return translated
        }
        return nil
    }

    private func translateWithApple(text: String, sourceCode: String) async throws -> String? {
        let sourceLang = Locale.Language(identifier: normalizeAppleLanguageID(sourceCode))
        let targetLang = Locale.Language(identifier: "zh-Hant")

        // Prefer a SwiftUI-attached TranslationSession if available
        if let box = swiftUISession {
            do {
                let response = try await box.session.translate(text)
                return response.targetText
            } catch {
                // Fall through to direct macOS 26+ installed session
            }
        }

        if #available(macOS 26.0, *) {
            let status = await LanguageAvailability().status(from: sourceLang, to: targetLang)
            guard status == .installed else {
                throw TranslationError.notInstalled
            }

            let box: SessionBox
            if let cached = cachedNativeSession, cachedSourceCode == sourceCode {
                box = cached
            } else {
                let created = SessionBox(TranslationSession(installedSource: sourceLang, target: targetLang))
                cachedNativeSession = created
                cachedSourceCode = sourceCode
                box = created
            }

            let response = try await box.session.translate(text)
            return response.targetText
        }

        throw NSError(
            domain: "LiveSub.Translation",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "請在「設定 → 平假名與翻譯」點選下載離線語言包以啟用 Apple 翻譯。"]
        )
    }

    private func translateWithCloudAI(
        text: String,
        cloudProvider: CloudProviderKind,
        apiKey: String,
        model: String,
        baseURL: String
    ) async throws -> String? {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw TranscriptionError.configurationMissing("雲端 AI 翻譯需要 API Key，請先於「設定 → 辨識引擎」填寫。")
        }

        let systemPrompt = "你是專業即時日文雙語字幕翻譯員。請將輸入的日文語句自然流暢地翻譯成台灣繁體中文，只輸出翻譯結果本身，不要加任何解釋、引號或前後綴。"

        switch cloudProvider {
        case .gemini:
            let m = model.isEmpty ? "gemini-2.5-flash" : model
            let root = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "https://generativelanguage.googleapis.com"
                : baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let url = URL(string: "\(root)/v1beta/models/\(m):generateContent?key=\(key)") else { return nil }

            let payload: [String: Any] = [
                "contents": [
                    ["parts": [["text": "\(systemPrompt)\n\n原文：\(text)"]]]
                ],
                "generationConfig": ["temperature": 0.2]
            ]

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 15
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)

            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            struct GeminiOut: Decodable {
                struct Cand: Decodable {
                    struct Content: Decodable {
                        struct Part: Decodable { let text: String? }
                        let parts: [Part]?
                    }
                    let content: Content?
                }
                let candidates: [Cand]?
            }
            let decoded = try JSONDecoder().decode(GeminiOut.self, from: data)
            return decoded.candidates?.first?.content?.parts?.first?.text?
                .trimmingCharacters(in: .whitespacesAndNewlines)

        case .openAI:
            let root = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "https://api.openai.com"
                : baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let url = URL(string: "\(root)/v1/chat/completions") else { return nil }

            let chatModel = (model.contains("whisper") || model.contains("transcribe") || model.isEmpty)
                ? "gpt-4o-mini"
                : model

            let payload: [String: Any] = [
                "model": chatModel,
                "temperature": 0.2,
                "messages": [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": text]
                ]
            ]

            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 15
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)

            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            struct ChatOut: Decodable {
                struct Choice: Decodable {
                    struct Msg: Decodable { let content: String? }
                    let message: Msg?
                }
                let choices: [Choice]?
            }
            let decoded = try JSONDecoder().decode(ChatOut.self, from: data)
            return decoded.choices?.first?.message?.content?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func resolveSourceLanguage(text: String, hintCode: String?) -> String {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        if let dominant = recognizer.dominantLanguage {
            let raw = dominant.rawValue
            if raw == "zh-Hant" || raw == "zh-Hans" {
                return raw
            }
            if raw != "und" {
                return raw
            }
        }
        if let hint = hintCode, !hint.isEmpty, hint != "auto" {
            return hint
        }
        return "ja"
    }

    private func normalizeAppleLanguageID(_ code: String) -> String {
        let lower = code.lowercased()
        if lower.hasPrefix("zh-hant") || lower.hasPrefix("zh-tw") || lower.hasPrefix("zh-hk") {
            return "zh-Hant"
        }
        if lower.hasPrefix("zh-hans") || lower.hasPrefix("zh-cn") || lower == "zh" {
            return "zh-Hans"
        }
        if let base = code.split(separator: "-").first {
            return String(base)
        }
        return code
    }

    private func isTraditionalChinese(code: String) -> Bool {
        let lower = code.lowercased()
        return lower == "zh-hant" || lower == "zh-tw" || lower == "zh-hk"
    }
}
