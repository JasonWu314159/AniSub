import Foundation

/// Native offline Japanese Kanji -> Hiragana (ふりがな) & Romaji analyzer powered by macOS CFStringTokenizer.
/// Automatically strips matching leading/trailing okurigana (e.g. 食べる -> 食[た] + べる)
/// so Ruby annotations sit cleanly above Kanji only.
public enum JapaneseFuriganaService {

    public struct AnalysisResult: Sendable, Equatable {
        public let segments: [RubySegment]
        public let fullHiragana: String
        public let fullRomaji: String
    }

    /// Analyzes Japanese text into Ruby segments with Hiragana furigana, full Hiragana line, and Romaji.
    public static func analyze(
        _ text: String,
        annotateKatakana: Bool = false
    ) -> AnalysisResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return AnalysisResult(segments: [], fullHiragana: "", fullRomaji: "")
        }

        let cfString = trimmed as CFString
        let nsString = trimmed as NSString
        let locale = Locale(identifier: "ja-JP") as CFLocale
        let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            cfString,
            CFRange(location: 0, length: CFStringGetLength(cfString)),
            kCFStringTokenizerUnitWord,
            locale
        )

        var segments: [RubySegment] = []
        var hiraganaParts: [String] = []
        var romajiParts: [String] = []
        var currentUTF16 = 0

        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard range.location != kCFNotFound, range.length > 0 else { continue }

            // Preserve gaps (punctuation, spaces, symbols)
            if range.location > currentUTF16 {
                let gapRange = NSRange(location: currentUTF16, length: range.location - currentUTF16)
                let gap = nsString.substring(with: gapRange)
                segments.append(RubySegment(surface: gap, hiragana: nil))
                hiraganaParts.append(gap)
                romajiParts.append(gap)
            }

            let tokenRange = NSRange(location: range.location, length: range.length)
            let surface = nsString.substring(with: tokenRange)

            let hasKanji = containsKanji(surface)
            let isKatakanaWord = !hasKanji && containsKatakana(surface)

            if let latinCF = CFStringTokenizerCopyCurrentTokenAttribute(
                tokenizer,
                kCFStringTokenizerAttributeLatinTranscription
            ) as? String, !latinCF.isEmpty {
                let hiragana = latinToHiragana(latinCF)
                hiraganaParts.append(hiragana)
                romajiParts.append(latinCF)

                if hasKanji {
                    let splitSegments = splitOkurigana(surface: surface, reading: hiragana)
                    segments.append(contentsOf: splitSegments)
                } else if annotateKatakana && isKatakanaWord {
                    let converted = katakanaToHiragana(surface)
                    segments.append(RubySegment(surface: surface, hiragana: converted != surface ? converted : nil))
                } else {
                    segments.append(RubySegment(surface: surface, hiragana: nil))
                }
            } else {
                let fallbackHiragana = isKatakanaWord ? katakanaToHiragana(surface) : surface
                hiraganaParts.append(fallbackHiragana)
                romajiParts.append(surface)
                if annotateKatakana && isKatakanaWord && fallbackHiragana != surface {
                    segments.append(RubySegment(surface: surface, hiragana: fallbackHiragana))
                } else {
                    segments.append(RubySegment(surface: surface, hiragana: nil))
                }
            }

            currentUTF16 = range.location + range.length
        }

        if currentUTF16 < nsString.length {
            let tail = nsString.substring(from: currentUTF16)
            segments.append(RubySegment(surface: tail, hiragana: nil))
            hiraganaParts.append(tail)
            romajiParts.append(tail)
        }

        let fullHiragana = hiraganaParts.joined()
        let fullRomaji = romajiParts
            .joined(separator: " ")
            .replacingOccurrences(of: #" +([、。！？,.!?])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return AnalysisResult(
            segments: segments,
            fullHiragana: fullHiragana,
            fullRomaji: fullRomaji
        )
    }

    // MARK: - Helpers

    /// Splits leading & trailing matching Hiragana okurigana out of a Kanji+Kana token.
    /// Example: ("食べる", "たべる") -> [RubySegment("食", "た"), RubySegment("べる", nil)]
    /// Example: ("お帰り", "おかえり") -> [RubySegment("お", nil), RubySegment("帰", "かえ"), RubySegment("り", nil)]
    private static func splitOkurigana(surface: String, reading: String) -> [RubySegment] {
        var surfaceChars = Array(surface)
        var readingChars = Array(reading)

        var prefix: [Character] = []
        while let sFirst = surfaceChars.first,
              let rFirst = readingChars.first,
              isHiraganaOrProlonged(sFirst),
              sFirst == rFirst,
              surfaceChars.count > 1,
              readingChars.count > 1 {
            prefix.append(sFirst)
            surfaceChars.removeFirst()
            readingChars.removeFirst()
        }

        var suffix: [Character] = []
        while let sLast = surfaceChars.last,
              let rLast = readingChars.last,
              isHiraganaOrProlonged(sLast),
              sLast == rLast,
              surfaceChars.count > 1,
              readingChars.count > 1 {
            suffix.insert(sLast, at: 0)
            surfaceChars.removeLast()
            readingChars.removeLast()
        }

        var output: [RubySegment] = []
        if !prefix.isEmpty {
            output.append(RubySegment(surface: String(prefix), hiragana: nil))
        }

        let coreSurface = String(surfaceChars)
        let coreReading = String(readingChars)
        if !coreSurface.isEmpty {
            let showRuby = containsKanji(coreSurface) && coreReading != coreSurface
            output.append(RubySegment(surface: coreSurface, hiragana: showRuby ? coreReading : nil))
        }

        if !suffix.isEmpty {
            output.append(RubySegment(surface: String(suffix), hiragana: nil))
        }

        return output
    }

    private static func latinToHiragana(_ latin: String) -> String {
        let mutable = NSMutableString(string: latin)
        CFStringTransform(mutable, nil, kCFStringTransformLatinHiragana, false)
        return mutable as String
    }

    private static func katakanaToHiragana(_ text: String) -> String {
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, kCFStringTransformHiraganaKatakana, true)
        return mutable as String
    }

    public static func containsKanji(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x4E00...0x9FFF).contains(v) ||
                   (0x3400...0x4DBF).contains(v) ||
                   (0xF900...0xFAFF).contains(v) ||
                   v == 0x3005 // 々
        }
    }

    public static func containsKatakana(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x30A0...0x30FF).contains(scalar.value)
        }
    }

    private static func isHiraganaOrProlonged(_ char: Character) -> Bool {
        guard let scalar = char.unicodeScalars.first, char.unicodeScalars.count == 1 else {
            return false
        }
        let v = scalar.value
        return (0x3040...0x309F).contains(v) || v == 0x30FC
    }
}
