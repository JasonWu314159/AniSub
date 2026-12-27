import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import QuartzCore
@preconcurrency import Vision

/// Represents a look-ahead on-screen subtitle analysis event detected from the live
/// 巴哈姆特動畫瘋 video frames (~3.5s ahead of delayed display!).
public struct ScreenSubtitleEvent: Sendable {
    public enum ChangeKind: Sendable, Equatable {
        case appeared
        case changed(previousText: String)
        case disappeared(previousText: String)
        case steady
    }

    public let captureTime: TimeInterval
    public let text: String
    public let normalizedBox: CGRect? // Full-image normalized bottom-left [0...1] strictly clamped to bottom subtitle band
    public let changeKind: ChangeKind
}

/// Runs Apple Neural Engine Vision OCR (`VNRecognizeTextRequest`, zh-Hant) at ~7 Hz strictly on
/// the bottom subtitle band of look-ahead video frames to:
/// 1. Detect exact frame timestamps when official subtitles appear, switch, or disappear;
/// 2. Extract the official Traditional Chinese line to cross-check & refine Japanese ASR;
/// 3. Track a strictly bounded, debounced & smoothed bounding box of hardcoded Chinese subtitles
///    so auto-blur NEVER explodes to half the screen and NEVER flickers off mid-line!
public final class ScreenSubtitleAnalyzer: @unchecked Sendable {

    private final class PixelBufferRef: @unchecked Sendable {
        let buffer: CVPixelBuffer
        init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
    }

    private struct TimedBoxEntry {
        var captureTime: TimeInterval
        var normalizedBox: CGRect?
    }

    private let ocrQueue = DispatchQueue(label: "com.jason.AniSub.VisionOCR", qos: .userInitiated)
    private let stateLock = NSLock()

    private var isEnabled: Bool = true
    private var isBusy: Bool = false
    private var lastScanTime: TimeInterval = 0
    private let minScanInterval: TimeInterval = 0.14 // ~7 Hz -> ±70ms precision, tiny ANE load

    // Debounced cue state (accessed exclusively on ocrQueue)
    private var confirmedText: String = ""
    private var confirmedBox: CGRect?
    private var pendingText: String?
    private var pendingBox: CGRect?
    private var pendingStartTime: TimeInterval = 0
    private var pendingHits: Int = 0

    // Delayed debounced bounding-box timeline so the UI queries the exact subtitle box at `displayTime`
    private var boxTimeline: [TimedBoxEntry] = []

    private var eventCallback: (@Sendable (ScreenSubtitleEvent) -> Void)?

    public init() {}

    public func configure(
        enabled: Bool,
        onEvent: @escaping @Sendable (ScreenSubtitleEvent) -> Void
    ) {
        stateLock.withLock {
            self.isEnabled = enabled
            self.eventCallback = onEvent
        }
    }

    public func setEnabled(_ enabled: Bool) {
        stateLock.withLock {
            self.isEnabled = enabled
            if !enabled {
                self.boxTimeline.removeAll()
            }
        }
    }

    public func reset() {
        stateLock.withLock {
            self.lastScanTime = 0
            self.boxTimeline.removeAll(keepingCapacity: true)
        }
        ocrQueue.async { [weak self] in
            guard let self else { return }
            self.confirmedText = ""
            self.confirmedBox = nil
            self.pendingText = nil
            self.pendingBox = nil
            self.pendingHits = 0
            self.pendingStartTime = 0
        }
    }

    public func shiftTimestamps(by delta: TimeInterval) {
        guard abs(delta) > 0.001 else { return }
        stateLock.withLock {
            for i in boxTimeline.indices {
                boxTimeline[i].captureTime += delta
            }
        }
    }

    /// Queries the debounced, smoothed on-screen Chinese subtitle bounding box (full-image bottom-left [0...1])
    /// at `displayTime`, returning nil only when no official subtitle is on screen.
    public func activeNormalizedBox(at displayTime: TimeInterval) -> CGRect? {
        stateLock.withLock {
            var matched: TimedBoxEntry?
            for entry in boxTimeline.reversed() {
                if entry.captureTime <= displayTime {
                    matched = entry
                    break
                }
            }
            guard let entry = matched, (displayTime - entry.captureTime) <= 1.4 else {
                return nil
            }
            return entry.normalizedBox
        }
    }

    /// Non-blocking look-ahead frame submission from `VideoDelayPipeline.captureQueue`.
    /// Drops immediately if throttled or busy so video capture is NEVER stalled!
    public func submitLookAheadFrame(_ pixelBuffer: CVPixelBuffer, captureTime: TimeInterval) {
        let shouldRun = stateLock.withLock { () -> Bool in
            guard isEnabled, !isBusy, (captureTime - lastScanTime) >= minScanInterval else {
                return false
            }
            isBusy = true
            lastScanTime = captureTime
            return true
        }
        guard shouldRun else { return }

        let ref = PixelBufferRef(pixelBuffer)
        ocrQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.withLock { self.isBusy = false }
            }
            self.analyzeFrame(ref.buffer, captureTime: captureTime)
        }
    }

    private func analyzeFrame(_ pixelBuffer: CVPixelBuffer, captureTime: TimeInterval) {
        let imgW = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let imgH = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        guard imgW >= 160, imgH >= 90 else { return }

        // Crop strictly to the bottom 21% centered subtitle strip using Core Image (origin translated to 0,0)
        // so Vision's `obs.boundingBox` is 100% deterministically normalized to `stripNorm` with ZERO ROI ambiguity!
        let stripNorm = CGRect(x: 0.06, y: 0.01, width: 0.88, height: 0.21)
        let cropPx = CGRect(
            x: (stripNorm.minX * imgW).rounded(),
            y: (stripNorm.minY * imgH).rounded(),
            width: (stripNorm.width * imgW).rounded(),
            height: (stripNorm.height * imgH).rounded()
        ).intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
        guard cropPx.width >= 64, cropPx.height >= 24 else { return }

        let actualStripNorm = CGRect(
            x: cropPx.minX / imgW,
            y: cropPx.minY / imgH,
            width: cropPx.width / imgW,
            height: cropPx.height / imgH
        )

        let stripCI = CIImage(cvPixelBuffer: pixelBuffer)
            .cropped(to: cropPx)
            .transformed(by: CGAffineTransform(translationX: -cropPx.minX, y: -cropPx.minY))

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hant", "zh-Hans"]
        request.usesLanguageCorrection = true
        // Full resolution inside this compact 21% strip so short 2-3 char Chinese lines are always caught!
        request.minimumTextHeight = 0.0

        let handler = VNImageRequestHandler(ciImage: stripCI, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return
        }

        let observations = request.results ?? []
        var candidates: [(text: String, box: CGRect, score: CGFloat)] = []

        for obs in observations {
            guard let top = obs.topCandidates(1).first, top.confidence >= 0.25 else { continue }
            let b = obs.boundingBox

            // Exact unconditional linear mapping from cropped strip [0...1] -> full video frame [0...1]
            let fullBox = CGRect(
                x: actualStripNorm.origin.x + b.origin.x * actualStripNorm.size.width,
                y: actualStripNorm.origin.y + b.origin.y * actualStripNorm.size.height,
                width: b.size.width * actualStripNorm.size.width,
                height: b.size.height * actualStripNorm.size.height
            )

            // Strict single-line official-subtitle geometry filter (in full-image normalized coords [0...1]):
            // Real 動畫瘋 subtitles are ~3%-8.5% tall, centered horizontally, and sit strictly in bottom 21%!
            guard fullBox.height >= 0.018,
                  fullBox.height <= 0.100,
                  fullBox.width >= 0.022,
                  fullBox.width <= 0.84,
                  fullBox.minY >= 0.01,
                  fullBox.maxY <= 0.22,
                  abs(fullBox.midX - 0.50) <= 0.22 else { continue }

            let cleaned = Self.cleanOCRText(top.string)
            guard !cleaned.isEmpty else { continue }

            // Score favors lines closest to canonical Bahamut subtitle center (x=0.50, y=0.075)
            let dx = abs(fullBox.midX - 0.50)
            let dy = abs(fullBox.midY - 0.075)
            let score = CGFloat(top.confidence) - dx * 1.5 - dy * 2.0
            candidates.append((cleaned, fullBox, score))
        }

        // Cluster ONLY around the primary official subtitle line (max 2 closely-stacked lines!)
        // so an unrelated stray observation NEVER stretches the union box across half the screen!
        let selected: [(text: String, box: CGRect)]
        if let anchor = candidates.max(by: { $0.score < $1.score }) {
            var cluster: [(text: String, box: CGRect)] = [(anchor.text, anchor.box)]
            for other in candidates where other.box != anchor.box {
                // Only merge a 2nd stacked subtitle line directly adjacent vertically (gap < 3.5% of video height)
                let verticalGap: CGFloat
                if other.box.minY >= anchor.box.maxY {
                    verticalGap = other.box.minY - anchor.box.maxY
                } else if anchor.box.minY >= other.box.maxY {
                    verticalGap = anchor.box.minY - other.box.maxY
                } else {
                    verticalGap = 0
                }
                let candidateUnion = anchor.box.union(other.box)
                if verticalGap <= 0.035 &&
                    abs(other.box.midX - 0.50) <= 0.18 &&
                    candidateUnion.height <= 0.135 &&
                    candidateUnion.width <= 0.82 {
                    cluster.append((other.text, other.box))
                }
            }
            cluster.sort { $0.box.midY > $1.box.midY }
            selected = cluster
        } else {
            selected = []
        }

        let detectedText = selected.map(\.text).joined(separator: " ")
        var unionBox: CGRect? = selected.reduce(nil) { acc, item in
            guard let existing = acc else { return item.box }
            return existing.union(item.box)
        }

        // Absolute hard clamp: blur box can NEVER exceed 13.5% of video height or escape bottom 22%!
        if let b = unionBox {
            let clampedH = min(0.135, max(0.038, b.height))
            let clampedW = min(0.82, max(0.10, b.width))
            let clampedMinY = max(0.015, min(0.22 - clampedH, b.midY - clampedH / 2.0))
            let clampedMinX = max(0.06, min(0.94 - clampedW, b.midX - clampedW / 2.0))
            unionBox = CGRect(x: clampedMinX, y: clampedMinY, width: clampedW, height: clampedH)
        }

        processStateTransition(detectedText: detectedText, box: unionBox, captureTime: captureTime)
    }

    private func recordBoxTimeline(captureTime: TimeInterval, box: CGRect?) {
        stateLock.withLock {
            boxTimeline.append(TimedBoxEntry(captureTime: captureTime, normalizedBox: box))
            if boxTimeline.count > 380 {
                boxTimeline.removeFirst(boxTimeline.count - 300)
            }
        }
    }

    private func processStateTransition(detectedText: String, box: CGRect?, captureTime: TimeInterval) {
        let callback = stateLock.withLock { eventCallback }

        if Self.areSimilar(detectedText, confirmedText) {
            pendingText = nil
            pendingBox = nil
            pendingHits = 0
            if detectedText.count > confirmedText.count && !detectedText.isEmpty {
                confirmedText = detectedText
            }
            if let box {
                if let prev = confirmedBox {
                    // Smooth EMA filtering to stop ±2px OCR jitter while keeping fast response
                    confirmedBox = CGRect(
                        x: prev.origin.x * 0.65 + box.origin.x * 0.35,
                        y: prev.origin.y * 0.65 + box.origin.y * 0.35,
                        width: prev.size.width * 0.65 + box.size.width * 0.35,
                        height: prev.size.height * 0.65 + box.size.height * 0.35
                    )
                } else {
                    confirmedBox = box
                }
            }
            // Record the DEBOUNCED confirmedBox (never raw 1-frame flickers!)
            recordBoxTimeline(captureTime: captureTime, box: confirmedBox)
            if !confirmedText.isEmpty {
                callback?(ScreenSubtitleEvent(
                    captureTime: captureTime,
                    text: confirmedText,
                    normalizedBox: confirmedBox,
                    changeKind: .steady
                ))
            }
            return
        }

        // Potential change detected:
        // - Appearances confirm fast (1 hit if >= 2 CJK chars) so blur engages immediately!
        // - Disappearances require 3 consecutive empty scans (~0.42s) so bright flashes/cuts NEVER drop the blur!
        if let pending = pendingText, Self.areSimilar(detectedText, pending) {
            pendingHits += 1
            if detectedText.count > pending.count {
                pendingText = detectedText
            }
            if let box {
                pendingBox = box
            }
        } else {
            pendingText = detectedText
            pendingBox = box
            pendingStartTime = captureTime
            pendingHits = 1
        }

        let requiredHits: Int
        if detectedText.isEmpty {
            requiredHits = 3
        } else if confirmedText.isEmpty && detectedText.count >= 2 {
            requiredHits = 1
        } else {
            requiredHits = 2
        }

        guard pendingHits >= requiredHits else {
            // While waiting for confirmation, keep emitting the current confirmedBox so blur stays rock-steady!
            recordBoxTimeline(captureTime: captureTime, box: confirmedBox)
            return
        }

        let prev = confirmedText
        let next = pendingText ?? detectedText
        let nextBox = next.isEmpty ? nil : (pendingBox ?? box)
        let exactTransitionTime = pendingStartTime

        confirmedText = next
        confirmedBox = nextBox
        pendingText = nil
        pendingBox = nil
        pendingHits = 0

        recordBoxTimeline(captureTime: captureTime, box: confirmedBox)

        let kind: ScreenSubtitleEvent.ChangeKind
        if prev.isEmpty && !next.isEmpty {
            kind = .appeared
        } else if !prev.isEmpty && next.isEmpty {
            kind = .disappeared(previousText: prev)
        } else {
            kind = .changed(previousText: prev)
        }

        callback?(ScreenSubtitleEvent(
            captureTime: exactTransitionTime,
            text: next,
            normalizedBox: confirmedBox,
            changeKind: kind
        ))
    }

    private static func cleanOCRText(_ raw: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCJKOrKana = trimmed.unicodeScalars.contains { s in
            (0x4E00...0x9FFF).contains(s.value) ||
            (0x3400...0x4DBF).contains(s.value) ||
            (0x3040...0x30FF).contains(s.value)
        }
        return hasCJKOrKana ? trimmed : ""
    }

    private static func areSimilar(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let na = normalizeForComparison(a)
        let nb = normalizeForComparison(b)
        if na == nb { return true }
        if na.isEmpty || nb.isEmpty { return false }
        if na.contains(nb) || nb.contains(na) {
            let ratio = Double(min(na.count, nb.count)) / Double(max(na.count, nb.count))
            return ratio >= 0.60
        }
        let setA = Set(na)
        let setB = Set(nb)
        let common = setA.intersection(setB).count
        let denom = max(setA.count, setB.count)
        return denom > 0 && (Double(common) / Double(denom)) >= 0.58
    }

    private static func normalizeForComparison(_ s: String) -> String {
        String(s.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0) &&
            !CharacterSet.punctuationCharacters.contains($0)
        })
    }
}
