import Foundation
import Observation

/// Zero-latency external Japanese subtitle (.srt / .vtt) parser & real-time sync scheduler
/// with pre-computed Hiragana Furigana (ふりがな) for watching anime without ASR latency.
@MainActor
@Observable
public final class SubtitleSyncPlayer {

    public struct Cue: Identifiable, Sendable {
        public let id: UUID
        public let startSeconds: Double
        public let endSeconds: Double
        public let line: SubtitleLine
    }

    public var isLoaded: Bool { !cues.isEmpty }
    public var fileName: String = ""
    public var isPlaying: Bool = false
    public var currentTimeSeconds: Double = 0
    public var totalDurationSeconds: Double = 0
    public var offsetSeconds: Double = 0
    public var activeCueLine: SubtitleLine?
    public var cueCount: Int { cues.count }

    private var cues: [Cue] = []
    private var tickTask: Task<Void, Never>?
    private var playWallClockAnchor: Date = Date()
    private var playMediaTimeAnchor: Double = 0
    private var lastMatchedCueID: UUID?

    public var onActiveCueChanged: ((SubtitleLine?) -> Void)?

    public init() {}

    public func loadFile(url: URL, annotateKatakana: Bool) throws {
        stop()
        let rawText = try readTextWithEncodingFallback(url: url)
        let parsed = Self.parseSubtitles(text: rawText, annotateKatakana: annotateKatakana)
        guard !parsed.isEmpty else {
            throw NSError(
                domain: "LiveSub.SubtitleSync",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "找不到有效的 .srt / .vtt 字幕時間軸內容。"]
            )
        }
        self.cues = parsed
        self.fileName = url.lastPathComponent
        self.currentTimeSeconds = 0
        self.offsetSeconds = 0
        self.totalDurationSeconds = parsed.last?.endSeconds ?? 0
        self.activeCueLine = nil
        self.lastMatchedCueID = nil
    }

    public func unload() {
        stop()
        cues = []
        fileName = ""
        currentTimeSeconds = 0
        totalDurationSeconds = 0
        offsetSeconds = 0
        activeCueLine = nil
        lastMatchedCueID = nil
        onActiveCueChanged?(nil)
    }

    public func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func play() {
        guard !cues.isEmpty, !isPlaying else { return }
        isPlaying = true
        playWallClockAnchor = Date()
        playMediaTimeAnchor = currentTimeSeconds

        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(60))
                guard let self, self.isPlaying else { break }
                let elapsed = Date().timeIntervalSince(self.playWallClockAnchor)
                self.currentTimeSeconds = self.playMediaTimeAnchor + elapsed
                self.updateActiveCue()
                if self.currentTimeSeconds > self.totalDurationSeconds + 2.0 {
                    self.pause()
                    break
                }
            }
        }
        updateActiveCue()
    }

    public func pause() {
        guard isPlaying else { return }
        let elapsed = Date().timeIntervalSince(playWallClockAnchor)
        currentTimeSeconds = playMediaTimeAnchor + elapsed
        isPlaying = false
        tickTask?.cancel()
        tickTask = nil
    }

    public func stop() {
        isPlaying = false
        tickTask?.cancel()
        tickTask = nil
        currentTimeSeconds = 0
        activeCueLine = nil
        lastMatchedCueID = nil
        onActiveCueChanged?(nil)
    }

    public func seek(to seconds: Double) {
        let clamped = max(0, min(totalDurationSeconds, seconds))
        currentTimeSeconds = clamped
        playMediaTimeAnchor = clamped
        playWallClockAnchor = Date()
        updateActiveCue()
    }

    public func nudgeOffset(by delta: Double) {
        offsetSeconds = ((offsetSeconds + delta) * 10).rounded() / 10.0
        updateActiveCue()
    }

    /// Locks cue lookup directly to an external `<video>.currentTime` clock (0 ms drift!).
    public func syncToExternalClock(seconds: Double, isPlaying externalPlaying: Bool) {
        guard !cues.isEmpty else { return }
        if tickTask != nil {
            tickTask?.cancel()
            tickTask = nil
        }
        isPlaying = externalPlaying
        currentTimeSeconds = seconds
        if externalPlaying {
            updateActiveCue()
        } else if activeCueLine != nil {
            // Keep showing cue cleanly or let caller hide on pause
            updateActiveCue()
        }
    }

    public func reanalyzeFurigana(annotateKatakana: Bool) {
        cues = cues.map { cue in
            let analyzed = JapaneseFuriganaService.analyze(cue.line.originalText, annotateKatakana: annotateKatakana)
            var updated = cue.line
            updated.rubySegments = analyzed.segments
            updated.fullHiragana = analyzed.fullHiragana
            updated.fullRomaji = analyzed.fullRomaji
            return Cue(id: cue.id, startSeconds: cue.startSeconds, endSeconds: cue.endSeconds, line: updated)
        }
        lastMatchedCueID = nil
        updateActiveCue()
    }

    public static func formatClock(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        let s = clamped % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private func updateActiveCue() {
        let effectiveTime = currentTimeSeconds + offsetSeconds
        // Binary search or fast linear scan over sorted cues
        let matched = cues.first { cue in
            effectiveTime >= cue.startSeconds && effectiveTime <= cue.endSeconds
        }

        if matched?.id != lastMatchedCueID {
            lastMatchedCueID = matched?.id
            activeCueLine = matched?.line
            onActiveCueChanged?(matched?.line)
        }
    }

    private func readTextWithEncodingFallback(url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let sjis = String(data: data, encoding: .shiftJIS) {
            return sjis
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        throw NSError(
            domain: "LiveSub.SubtitleSync",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "無法辨識字幕檔案編碼（建議使用 UTF-8 編碼）。"]
        )
    }

    // MARK: - SRT / VTT Parser

    public static func parseSubtitles(text: String, annotateKatakana: Bool) -> [Cue] {
        let normalized = text
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let blocks = normalized.components(separatedBy: "\n\n")
        var result: [Cue] = []

        for block in blocks {
            let lines = block
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
            guard !lines.isEmpty else { continue }

            // Find the timing line containing "-->"
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timingParts = lines[timingIndex].components(separatedBy: "-->")
            guard timingParts.count >= 2,
                  let start = parseTimestamp(timingParts[0]),
                  let end = parseTimestamp(timingParts[1]) else { continue }

            let textLines = lines.dropFirst(timingIndex + 1)
            let cleanedText = textLines
                .joined(separator: " ")
                .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\{\\[^}]+\}"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            guard !cleanedText.isEmpty else { continue }

            let analysis = JapaneseFuriganaService.analyze(cleanedText, annotateKatakana: annotateKatakana)
            let subLine = SubtitleLine(
                originalText: cleanedText,
                rubySegments: analysis.segments,
                fullHiragana: analysis.fullHiragana,
                fullRomaji: analysis.fullRomaji,
                isFinal: true
            )
            result.append(Cue(id: subLine.id, startSeconds: start, endSeconds: max(start + 0.4, end), line: subLine))
        }

        return result.sorted { $0.startSeconds < $1.startSeconds }
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        // Handle "00:01:23,456" (SRT), "01:23.456" (VTT), or extra VTT settings after space
        let token = raw
            .trimmingCharacters(in: .whitespaces)
            .split(separator: " ")
            .first
            .map(String.init)?
            .replacingOccurrences(of: ",", with: ".") ?? ""

        let parts = token.split(separator: ":")
        if parts.count == 3,
           let h = Double(parts[0]),
           let m = Double(parts[1]),
           let s = Double(parts[2]) {
            return h * 3600 + m * 60 + s
        } else if parts.count == 2,
                  let m = Double(parts[0]),
                  let s = Double(parts[1]) {
            return m * 60 + s
        }
        return nil
    }
}
