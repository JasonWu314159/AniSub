import Foundation
import QuartzCore

/// Stores look-ahead recognized Japanese + Hiragana subtitle entries stamped with the exact
/// monotonic capture time when the character spoke, so they appear at 0 ms latency when
/// the delayed video & audio clock reaches that exact moment!
@MainActor
public final class TimedSubtitleQueue {

    public struct Entry: Identifiable, Sendable {
        public let id: UUID
        public var startTime: TimeInterval
        public var endTime: TimeInterval
        public var line: SubtitleLine
    }

    private var entries: [Entry] = []

    public init() {}

    public func clear() {
        entries.removeAll()
    }

    public var pendingCount: Int {
        entries.count
    }

    public func entry(id: UUID) -> Entry? {
        entries.first { $0.id == id }
    }

    /// Inserts or updates a streaming utterance (Apple SpeechAnalyzer / SFSpeechRecognizer).
    /// Enforces TWO stability invariants so subtitles NEVER jump or flip-flop back and forth:
    /// 1. Never spawns a competing duplicate entry when the new text is a substring/superstring of
    ///    a recent entry (within 3.0s) — merges in-place and prefers the fuller, cleaner sentence!
    /// 2. Keeps entries strictly non-overlapping so adjacent timestamps never fight each other!
    @discardableResult
    public func upsertStreaming(
        id: UUID,
        startTime: TimeInterval,
        endTime: TimeInterval,
        line: SubtitleLine
    ) -> UUID {
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].endTime = max(entries[idx].endTime, endTime)
            // Never downgrade a longer sentence into a shorter truncated fragment of itself!
            let existingText = entries[idx].line.originalText
            let isDowngradeSubstring = line.originalText.count < existingText.count &&
                existingText.contains(line.originalText)
            if !isDowngradeSubstring || line.isFinal {
                entries[idx].line = line
            }
            return id
        }

        // Check if a very recent entry (within 3.0s) already contains or is contained by this text
        // -> merge in-place instead of creating overlapping alternating duplicates!
        if let dupIdx = entries.lastIndex(where: { entry in
            !entry.line.isScreenFallback &&
            abs(entry.startTime - startTime) <= 3.0 &&
            Self.isRedundantOverlap(existing: entry.line.originalText, incoming: line.originalText)
        }) {
            entries[dupIdx].endTime = max(entries[dupIdx].endTime, endTime)
            let existingText = entries[dupIdx].line.originalText
            if line.originalText.count >= existingText.count || line.isFinal {
                var merged = line
                // Preserve existing entry's stable ID so downstream refiner & display stay locked
                merged = SubtitleLine(
                    id: entries[dupIdx].id,
                    timestamp: entries[dupIdx].line.timestamp,
                    originalText: line.originalText,
                    rubySegments: line.rubySegments,
                    fullHiragana: line.fullHiragana,
                    fullRomaji: line.fullRomaji,
                    translatedText: line.translatedText ?? entries[dupIdx].line.translatedText,
                    screenChineseHint: line.screenChineseHint ?? entries[dupIdx].line.screenChineseHint,
                    isVisionRefined: entries[dupIdx].line.isVisionRefined,
                    isScreenFallback: false,
                    isFinal: line.isFinal || entries[dupIdx].line.isFinal
                )
                entries[dupIdx].line = merged
            }
            return entries[dupIdx].id
        }

        // Enforce strictly non-overlapping boundaries: seal any previous entry cleanly before `startTime`
        for i in entries.indices where entries[i].startTime < startTime && entries[i].endTime > startTime - 0.02 {
            entries[i].endTime = max(entries[i].startTime + 0.35, startTime - 0.02)
        }

        // Prevent identical `startTime` tie-breaking instability in sort
        var safeStart = startTime
        if let lastStart = entries.last?.startTime, safeStart <= lastStart {
            safeStart = lastStart + 0.02
        }

        entries.append(Entry(
            id: id,
            startTime: safeStart,
            endTime: max(safeStart + 1.8, endTime),
            line: line
        ))
        entries.sort { $0.startTime < $1.startTime }
        pruneOldEntries(before: CACurrentMediaTime() - 30.0)
        return id
    }

    private static func isRedundantOverlap(existing: String, incoming: String) -> Bool {
        if existing == incoming { return true }
        guard existing.count >= 4, incoming.count >= 4 else { return false }
        if existing.contains(incoming) || incoming.contains(existing) { return true }
        // Check heavy trailing/leading suffix overlap (e.g. "もかけていかなければ" vs "何年もかけていかなければ")
        let minLen = min(existing.count, incoming.count)
        let checkLen = min(6, minLen)
        if checkLen >= 4 {
            let tailE = String(existing.suffix(checkLen))
            let tailI = String(incoming.suffix(checkLen))
            if tailE == tailI { return true }
        }
        return false
    }

    /// Inserts a finalized chunk utterance (Local Whisper / Cloud Gemini / OpenAI) at its exact VAD start/end time.
    public func insertFinalChunk(
        startTime: TimeInterval,
        endTime: TimeInterval,
        line: SubtitleLine
    ) {
        let entry = Entry(
            id: line.id,
            startTime: startTime,
            endTime: max(startTime + 1.8, endTime + 0.65),
            line: line
        )
        entries.append(entry)
        entries.sort { $0.startTime < $1.startTime }
        pruneOldEntries(before: CACurrentMediaTime() - 30.0)
    }

    /// Caps the end time of a finished streaming sentence right before the next sentence begins,
    /// always preserving at least `1.0s` of readability so short lines never vanish instantly!
    public func sealEndTime(id: UUID, endTime: TimeInterval) {
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].endTime = min(entries[idx].endTime, max(entries[idx].startTime + 1.0, endTime))
        }
    }

    /// Gently caps previously open entries after a confirmed cue change/disappearance while preserving >= 1.1s display.
    public func sealEntriesStartedBefore(_ cutoff: TimeInterval, capEndTime: TimeInterval) {
        for i in entries.indices where entries[i].startTime < cutoff && entries[i].endTime > capEndTime {
            entries[i].endTime = max(entries[i].startTime + 1.1, capEndTime)
        }
    }

    /// Atomically upgrades an already-queued subtitle with Vision-refined Japanese text & re-analyzed Ruby Furigana
    /// BEFORE the delayed display clock reaches it!
    public func applyVisionRefinement(
        id: UUID,
        refinedText: String,
        rubySegments: [RubySegment],
        fullHiragana: String?,
        fullRomaji: String?,
        screenChineseHint: String?
    ) -> SubtitleLine? {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return nil }
        entries[idx].line.originalText = refinedText
        entries[idx].line.rubySegments = rubySegments
        entries[idx].line.fullHiragana = fullHiragana
        entries[idx].line.fullRomaji = fullRomaji
        if let hint = screenChineseHint, !hint.isEmpty {
            entries[idx].line.screenChineseHint = hint
        }
        entries[idx].line.isVisionRefined = true
        return entries[idx].line
    }

    /// Attaches the matched official on-screen Chinese subtitle text to a queued entry.
    public func attachScreenChineseHint(id: UUID, hint: String) {
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].line.screenChineseHint = hint
        }
    }

    /// Checks whether a real audio-recognized (non-fallback) Japanese entry already covers the given cue window.
    public func hasAudioEntry(overlappingStart start: TimeInterval, end: TimeInterval) -> Bool {
        for entry in entries {
            guard !entry.line.isScreenFallback else { continue }
            if entry.startTime <= end + 0.35 && entry.endTime >= start - 0.35 {
                return true
            }
        }
        return false
    }

    /// Inserts a screen-subtitle-derived Japanese fallback line ONLY when audio ASR missed the cue.
    public func insertScreenFallback(
        startTime: TimeInterval,
        endTime: TimeInterval,
        line: SubtitleLine
    ) {
        let entry = Entry(
            id: line.id,
            startTime: startTime,
            endTime: max(startTime + 1.6, endTime),
            line: line
        )
        entries.append(entry)
        entries.sort { $0.startTime < $1.startTime }
        pruneOldEntries(before: CACurrentMediaTime() - 30.0)
    }

    /// Removes any temporary screen-derived fallback entry overlapped by a real audio ASR line so there are never duplicates.
    public func removeScreenFallback(overlapping time: TimeInterval) {
        entries.removeAll { entry in
            entry.line.isScreenFallback && time >= entry.startTime - 0.45 && time <= entry.endTime + 0.45
        }
    }

    /// Updates the translation on an already-queued subtitle entry (also runs ahead of playback!).
    public func attachTranslation(id: UUID, translatedText: String) {
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].line.translatedText = translatedText
        }
    }

    /// Returns the single subtitle line that should be on screen at `displayTime` (nil during silence).
    public func activeLine(at displayTime: TimeInterval) -> SubtitleLine? {
        // Prefer the most recent entry whose window covers displayTime
        for entry in entries.reversed() {
            if displayTime >= entry.startTime && displayTime <= entry.endTime {
                return entry.line
            }
        }
        return nil
    }

    /// Shifts all future timestamps forward when playback was paused for `pauseDuration` seconds.
    public func shiftTimestamps(by delta: TimeInterval) {
        guard abs(delta) > 0.001 else { return }
        for i in entries.indices {
            entries[i].startTime += delta
            entries[i].endTime += delta
        }
    }

    public func reanalyzeFurigana(annotateKatakana: Bool) {
        for i in entries.indices {
            let res = JapaneseFuriganaService.analyze(entries[i].line.originalText, annotateKatakana: annotateKatakana)
            entries[i].line.rubySegments = res.segments
            entries[i].line.fullHiragana = res.fullHiragana
            entries[i].line.fullRomaji = res.fullRomaji
        }
    }

    private func pruneOldEntries(before cutoff: TimeInterval) {
        if entries.count > 120 {
            entries.removeAll { $0.endTime < cutoff }
        }
    }
}
