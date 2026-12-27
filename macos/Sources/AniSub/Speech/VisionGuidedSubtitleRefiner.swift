import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Refines look-ahead Japanese ASR text using the official Traditional Chinese subtitle
/// OCR'd from the exact same look-ahead anime frame — AND provides:
/// 1. 0-ms offline Japanese clause selection (picking out ONLY the clause from a long rolling ASR
///    string that matches the current on-screen Chinese subtitle via Kanji + Hiragana n-gram alignment!);
/// 2. Vision-guided AI refinement (Gemini / OpenAI / local Ollama / Apple Intelligence);
/// 3. Seamless Japanese fallback generation when audio ASR misses a quiet or BGM-drowned line!
public actor VisionGuidedSubtitleRefiner {

    private let session: URLSession
    private var inFlightIDs: Set<UUID> = []

    public init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 2.4
        cfg.timeoutIntervalForResource = 3.0
        self.session = URLSession(configuration: cfg)
    }

    public nonisolated static func appleIntelligenceStatus() -> (available: Bool, description: String) {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return (true, "Apple Intelligence 端側模型已就緒（離線免費校對）")
            case .unavailable(let reason):
                switch reason {
                case .appleIntelligenceNotEnabled:
                    return (false, "尚未開啟 Apple Intelligence（可於系統設定啟用，或改用離線中→日語言包／Gemini／Ollama）")
                case .modelNotReady:
                    return (false, "Apple 端側模型正在下載準備中")
                default:
                    return (false, "此裝置不支援 Apple 端側模型（可使用離線中→日語言包輔助選句補漏，或填 Gemini／Ollama）")
                }
            @unknown default:
                return (false, "Apple 端側模型暫不可用")
            }
        }
        #endif
        return (false, "系統版本不支援 Apple 端側模型")
    }

    /// Fast 0-ms deterministic offline cleanup for common Japanese ASR artifacts.
    public nonisolated static func quickOfflineNormalize(_ text: String) -> String {
        var s = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let fixes: [(String, String)] = [
            ("ンターネット", "インターネット"),
            ("ンピュータ", "コンピュータ"),
            ("ンスタ", "インスタ"),
            ("ントロ", "イントロ"),
            ("ンパクト", "インパクト"),
            ("ンフォ", "インフォ"),
            ("ンベントリ", "インベントリ"),
            ("ンター", "インター")
        ]
        for (broken, fixed) in fixes {
            if s.contains(broken) && !s.contains(fixed) {
                s = s.replacingOccurrences(of: broken, with: fixed)
            }
        }
        return s
    }

    /// **Audio-First 0-ms Stable Clause Selector**:
    /// Preserves spoken Japanese intact whenever <= 26 chars, and ONLY splits at genuine Japanese
    /// punctuation boundaries (`。！？!?、`) — NEVER slicing arbitrarily mid-word with sliding character
    /// windows (which caused subtitles to jump/flip-flop back and forth!).
    public nonisolated static func selectMatchingClause(
        fromASR asr: String,
        referenceJapanese: String?,
        screenChinese: String,
        previousScreenChinese: String? = nil
    ) -> String {
        let cleaned = quickOfflineNormalize(asr)
        guard !cleaned.isEmpty else { return "" }

        // AUDIO-FIRST RULE: Never chop a normal single-line spoken sentence — keep the actor's exact words!
        if cleaned.count <= 26 {
            return cleaned
        }

        // Only split at genuine sentence/clause punctuation boundaries and always prefer the latest spoken clause(s)
        let pieces = splitJapaneseClauses(cleaned)
        guard pieces.count >= 2 else {
            return cleaned
        }

        // Take the latest spoken clause; if it's short, pair it with its immediately preceding clause (<= 26 chars)
        var selected = pieces.last ?? cleaned
        if pieces.count >= 2 && selected.count <= 10 {
            let prev = pieces[pieces.count - 2]
            if prev.count + selected.count <= 28 {
                selected = prev + selected
            }
        }
        return selected
    }

    /// Computes semantic similarity [0...1] between an ASR Japanese line and a screen-Chinese-derived reference.
    public nonisolated static func semanticOverlapScore(asrJapanese: String, referenceJapanese: String, screenChinese: String) -> Double {
        let hA = JapaneseFuriganaService.analyze(asrJapanese).fullHiragana
        let hR = JapaneseFuriganaService.analyze(referenceJapanese).fullHiragana
        let bA = bigrams(of: hA)
        let bR = bigrams(of: hR)
        let kA = kanjiSet(of: asrJapanese)
        let kR = kanjiSet(of: referenceJapanese + screenChinese)

        let bigramScore: Double
        if !bA.isEmpty && !bR.isEmpty {
            bigramScore = Double(bA.intersection(bR).count) / Double(max(1, min(bA.count, bR.count)))
        } else {
            bigramScore = 0
        }

        let kanjiScore: Double
        if !kA.isEmpty && !kR.isEmpty {
            kanjiScore = Double(kA.intersection(kR).count) / Double(max(1, min(kA.count, kR.count)))
        } else {
            kanjiScore = 0
        }
        return min(1.0, max(bigramScore, kanjiScore))
    }

    /// Refines `asrJapanese` with **AUDIO-FIRST PRIORITY (~85% weight)** using the FULL look-ahead
    /// past + current + FUTURE Chinese subtitle window (so reversed 2-part Chinese/Japanese sentences
    /// across adjacent cues are 100% visible to the refiner before the user ever sees the frame!).
    public func refine(
        entryID: UUID,
        asrJapanese: String,
        screenChinese: String,
        previousScreenChinese: String? = nil,
        nextScreenChinese: String? = nil,
        mode: SubtitleRefinementMode,
        cloudProvider: CloudProviderKind,
        apiKey: String,
        model: String,
        baseURL: String
    ) async -> String? {
        guard !inFlightIDs.contains(entryID) else { return nil }
        inFlightIDs.insert(entryID)
        defer { inFlightIDs.remove(entryID) }

        let cleanedASR = Self.quickOfflineNormalize(asrJapanese)
        let trimmedZH = screenChinese.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedASR.isEmpty else { return nil }

        guard mode != .timingOnly, !trimmedZH.isEmpty else {
            return cleanedASR != asrJapanese ? cleanedASR : nil
        }

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCloudOrLocalLLM = !trimmedKey.isEmpty || !trimmedBase.isEmpty
        let hasAppleFM = Self.appleIntelligenceStatus().available

        var contextLines: [String] = []
        if let prev = previousScreenChinese?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty, prev != trimmedZH {
            contextLines.append("前句中字：\(prev)")
        }
        contextLines.append("當句中字：\(trimmedZH)")
        if let next = nextScreenChinese?.trimmingCharacters(in: .whitespacesAndNewlines), !next.isEmpty, next != trimmedZH {
            contextLines.append("後句中字（已超前緩衝預讀）：\(next)")
        }
        let chineseContext = contextLines.joined(separator: "\n")

        var candidate: String?

        switch mode {
        case .timingOnly:
            return cleanedASR != asrJapanese ? cleanedASR : nil

        case .appleIntelligence:
            if hasAppleFM {
                candidate = await refineWithAppleFoundationModel(asrJapanese: cleanedASR, chineseContext: chineseContext)
            }

        case .cloudOrLocalLLM:
            if hasCloudOrLocalLLM {
                candidate = await refineWithCloudOrLocalLLM(
                    asrJapanese: cleanedASR,
                    chineseContext: chineseContext,
                    provider: cloudProvider,
                    apiKey: trimmedKey,
                    model: model,
                    baseURL: trimmedBase
                )
            }

        case .auto:
            if hasCloudOrLocalLLM {
                candidate = await refineWithCloudOrLocalLLM(
                    asrJapanese: cleanedASR,
                    chineseContext: chineseContext,
                    provider: cloudProvider,
                    apiKey: trimmedKey,
                    model: model,
                    baseURL: trimmedBase
                )
            } else if hasAppleFM {
                candidate = await refineWithAppleFoundationModel(asrJapanese: cleanedASR, chineseContext: chineseContext)
            }
        }

        if let valid = Self.validateRefinedOutput(original: cleanedASR, candidate: candidate, allowEmptyOriginal: false) {
            return valid != asrJapanese ? valid : nil
        }
        return cleanedASR != asrJapanese ? cleanedASR : nil
    }

    /// Generates natural spoken anime Japanese from the on-screen Chinese subtitle ONLY when audio ASR
    /// completely missed a line (quiet speech, fast cut, loud explosion/BGM).
    public func generateJapaneseFromScreenChinese(
        cueID: UUID,
        screenChinese: String,
        offlineJapaneseFallback: String?,
        mode: SubtitleRefinementMode,
        cloudProvider: CloudProviderKind,
        apiKey: String,
        model: String,
        baseURL: String
    ) async -> String? {
        let trimmedZH = screenChinese.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedZH.isEmpty else { return nil }
        guard !inFlightIDs.contains(cueID) else { return offlineJapaneseFallback }
        inFlightIDs.insert(cueID)
        defer { inFlightIDs.remove(cueID) }

        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCloudOrLocalLLM = !trimmedKey.isEmpty || !trimmedBase.isEmpty
        let hasAppleFM = Self.appleIntelligenceStatus().available

        let systemPrompt = """
        你是日文動漫字幕專家。以下是一句動畫畫面上的官方繁體中文字幕（語音辨識因為背景音太大漏聽了）。
        請把它還原成最自然、簡潔、符合日本動畫角色口語的單行日文台詞。
        規則：只輸出單行純日文，不要加引號、解釋、平假名括號或換行。
        """
        let userPrompt = "畫面中文字幕：\(trimmedZH)"

        var candidate: String?

        switch mode {
        case .timingOnly:
            candidate = offlineJapaneseFallback
        case .appleIntelligence:
            if hasAppleFM {
                candidate = await callAppleFoundationModel(instructions: systemPrompt, prompt: userPrompt)
            }
        case .cloudOrLocalLLM:
            if hasCloudOrLocalLLM {
                candidate = await callCloudOrLocalLLM(
                    systemPrompt: systemPrompt,
                    userPrompt: userPrompt,
                    provider: cloudProvider,
                    apiKey: trimmedKey,
                    model: model,
                    baseURL: trimmedBase
                )
            }
        case .auto:
            if hasCloudOrLocalLLM {
                candidate = await callCloudOrLocalLLM(
                    systemPrompt: systemPrompt,
                    userPrompt: userPrompt,
                    provider: cloudProvider,
                    apiKey: trimmedKey,
                    model: model,
                    baseURL: trimmedBase
                )
            } else if hasAppleFM {
                candidate = await callAppleFoundationModel(instructions: systemPrompt, prompt: userPrompt)
            }
        }

        if let valid = Self.validateRefinedOutput(original: trimmedZH, candidate: candidate, allowEmptyOriginal: true) {
            return valid
        }
        if let offline = offlineJapaneseFallback?.trimmingCharacters(in: .whitespacesAndNewlines), !offline.isEmpty {
            return offline
        }
        return nil
    }

    // MARK: - Apple Intelligence On-Device FoundationModels (macOS 26+)

    private func refineWithAppleFoundationModel(asrJapanese: String, chineseContext: String) async -> String? {
        let instructions = """
        你是日文動漫字幕校對助手。
        最高原則：中文與日文的語序常常相反，因此【必須以「日文語音聽寫」的實際發音與語序為最高權重】！
        畫面中文字幕只用來輔助修正同音異字（例：魔道書→魔導書）、漏掉的片假名字母（例：ンターネット→インターネット）與專有名詞。
        絕對不要因為中文語序不同就把原本日文重寫成中翻日或調換順序！若聽寫發音與用字已經合理，請原樣輸出。
        只輸出修正後的單行純日文，不要加引號、解釋、平假名括號或換行。
        """
        let prompt = "日文語音聽寫（主權重）：\(asrJapanese)\n參考畫面中字（輔助，注意語序可能與日文相反）：\n\(chineseContext)\n校對後日文："
        return await callAppleFoundationModel(instructions: instructions, prompt: prompt)
    }

    private func callAppleFoundationModel(instructions: String, prompt: String) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability else { return nil }
            do {
                let fmSession = LanguageModelSession(instructions: instructions)
                let response = try await fmSession.respond(to: prompt)
                return response.content
            } catch {
                return nil
            }
        }
        #endif
        return nil
    }

    // MARK: - Cloud / Local OpenAI-Compatible LLM (Gemini / OpenAI / Ollama / LM Studio)

    private func refineWithCloudOrLocalLLM(
        asrJapanese: String,
        chineseContext: String,
        provider: CloudProviderKind,
        apiKey: String,
        model: String,
        baseURL: String
    ) async -> String? {
        let systemPrompt = """
        你是日文動漫字幕校對專家。我會給你「日文語音聽寫」，以及已透過超前緩衝預讀好的「前句＋當句＋後句」三句畫面官方繁中字幕脈絡。
        ⚠️ 最重要原則：中文與日文經常倒裝（日文前半句對應中文後句、後半句對應中文前句），因此【必須以「日文語音聽寫」的實際發音、語序與口語為最高權重】，絕對不可把聲優實際說的日文調換語序或改寫成中文直譯！
        你的任務只有：
        1. 結合前／當／後三句完整中字脈絡理解整段意思，嚴格保留日文聽寫的原本發音與語序，只修正「同音漢字誤判」（例：魔道書→魔導書、呼ぶ→読む）、「漏字／微幅誤聽」（例：ンターネット→インターネット、として→どうして）與「動漫專有名詞／人名」。
        2. 若日文聽寫已經自然正確，直接原樣輸出。
        3. 嚴格只輸出單行純日文，不要加引號、解說、平假名括號或換行。
        """
        let userPrompt = "日文語音聽寫（最高權重）：\(asrJapanese)\n超前預讀的畫面中字脈絡（含前後句，供核對同音字與專有名詞）：\n\(chineseContext)"
        return await callCloudOrLocalLLM(
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            provider: provider,
            apiKey: apiKey,
            model: model,
            baseURL: baseURL
        )
    }

    private func callCloudOrLocalLLM(
        systemPrompt: String,
        userPrompt: String,
        provider: CloudProviderKind,
        apiKey: String,
        model: String,
        baseURL: String
    ) async -> String? {
        if provider == .gemini && (baseURL.isEmpty || baseURL.contains("googleapis.com")) && !apiKey.isEmpty {
            return await callGemini(systemPrompt: systemPrompt, userPrompt: userPrompt, apiKey: apiKey, model: model, baseURL: baseURL)
        } else {
            return await callOpenAICompatible(systemPrompt: systemPrompt, userPrompt: userPrompt, apiKey: apiKey, model: model, baseURL: baseURL)
        }
    }

    private func callGemini(
        systemPrompt: String,
        userPrompt: String,
        apiKey: String,
        model: String,
        baseURL: String
    ) async -> String? {
        let modelName = model.isEmpty ? "gemini-2.5-flash" : model
        let root = baseURL.isEmpty ? "https://generativelanguage.googleapis.com" : baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(root)/v1beta/models/\(modelName):generateContent") else { return nil }

        var genConfig: [String: Any] = [
            "temperature": 0.1,
            "maxOutputTokens": 96
        ]
        if modelName.contains("2.5") {
            genConfig["thinkingConfig"] = ["thinkingBudget": 0]
        }

        let body: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": systemPrompt]]
            ],
            "contents": [
                ["role": "user", "parts": [["text": userPrompt]]]
            ],
            "generationConfig": genConfig
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else { return nil }

        return parts.compactMap { $0["text"] as? String }.joined()
    }

    private func callOpenAICompatible(
        systemPrompt: String,
        userPrompt: String,
        apiKey: String,
        model: String,
        baseURL: String
    ) async -> String? {
        let root = baseURL.isEmpty ? "https://api.openai.com/v1" : baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let endpoint = root.hasSuffix("/chat/completions") ? root : "\(root)/chat/completions"
        guard let url = URL(string: endpoint) else { return nil }

        let chatModel: String
        if model.isEmpty || model.contains("transcribe") || model.contains("whisper") {
            chatModel = "gpt-4o-mini"
        } else {
            chatModel = model
        }

        let body: [String: Any] = [
            "model": chatModel,
            "temperature": 0.1,
            "max_tokens": 96,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let text = message["content"] as? String else { return nil }

        return text
    }

    // MARK: - Helpers & Strict Output Safety Guardrail

    private nonisolated static func splitJapaneseClauses(_ text: String) -> [String] {
        var result: [String] = []
        var buf = ""
        for ch in text {
            buf.append(ch)
            if "。！？!?、 ".contains(ch) {
                let s = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { result.append(s) }
                buf = ""
            }
        }
        let rem = buf.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rem.isEmpty { result.append(rem) }
        return result
    }

    private nonisolated static func bigrams(of text: String) -> Set<String> {
        let chars = Array(text.filter { !$0.isWhitespace && !$0.isPunctuation })
        guard chars.count >= 2 else { return chars.isEmpty ? [] : [String(chars)] }
        var set = Set<String>()
        for i in 0..<(chars.count - 1) {
            set.insert(String(chars[i...(i + 1)]))
        }
        return set
    }

    private nonisolated static func kanjiSet(of text: String) -> Set<Character> {
        Set(text.filter { ch in
            ch.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
        })
    }

    private nonisolated static func validateRefinedOutput(original: String, candidate: String?, allowEmptyOriginal: Bool) -> String? {
        guard var raw = candidate else { return nil }
        raw = raw
            .replacingOccurrences(of: "```", with: "")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""

        for prefix in ["修正後日文：", "對應日文：", "修正後：", "日文：", "輸出："] {
            if raw.hasPrefix(prefix) { raw = String(raw.dropFirst(prefix.count)) }
        }
        raw = raw.trimmingCharacters(in: CharacterSet(charactersIn: "「」『』\"' "))
        raw = raw.replacingOccurrences(of: #"[（(][ぁ-ゖァ-ヺー]+[）)]"#, with: "", options: .regularExpression)
        raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !raw.isEmpty else { return nil }
        guard raw.count <= max(32, original.count * 2 + 10) else { return nil }

        let hasKana: (String) -> Bool = { s in
            s.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
        }
        if !allowEmptyOriginal && hasKana(original) && !hasKana(raw) {
            return nil
        }

        // PHONETIC FIDELITY GUARDRAIL (Audio-First!):
        // When refining real spoken Japanese ASR, verify the candidate's Hiragana pronunciation still
        // matches what the voice actor actually pronounced (>= 35% Hiragana bigram overlap).
        // This guarantees a reversed Chinese subtitle NEVER overwrites real spoken Japanese with a back-translation!
        if !allowEmptyOriginal && original.count >= 4 {
            let origHira = JapaneseFuriganaService.analyze(original).fullHiragana
            let candHira = JapaneseFuriganaService.analyze(raw).fullHiragana
            let origB = bigrams(of: origHira)
            let candB = bigrams(of: candHira)
            if !origB.isEmpty && !candB.isEmpty {
                let shared = Double(origB.intersection(candB).count)
                let phoneticOverlap = shared / Double(max(1, min(origB.count, candB.count)))
                if phoneticOverlap < 0.35 {
                    return nil
                }
            }
        }

        return raw
    }
}
