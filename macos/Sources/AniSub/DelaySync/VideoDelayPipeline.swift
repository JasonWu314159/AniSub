import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import os
import QuartzCore
@preconcurrency import ScreenCaptureKit
import VideoToolbox

/// Captures our live background WKWebView window via ScreenCaptureKit and delays video frames cleanly.
/// - `.losslessRaw` (Default): 100% UNCOMPRESSED native 1080p NV12 IOSurface ring queue (~3.1 MB/frame,
///   5x lighter than 2.5K BGRA, ZERO compression loss vs 1080p anime source, ZERO tearing!).
/// - `.highBitrateHEVC`: Hardware HEVC at 30 Mbps (Quality 0.92) for ultra-low RAM on 6-8s delays.
public final class VideoDelayPipeline: NSObject, @unchecked Sendable {

    private struct RawFrame: @unchecked Sendable {
        var captureTime: TimeInterval
        let pixelBuffer: CVPixelBuffer
    }

    private struct EncodedFrame: @unchecked Sendable {
        var captureTime: TimeInterval
        let sampleBuffer: CMSampleBuffer
        let isKeyframe: Bool
    }

    private let captureQueue = DispatchQueue(label: "com.jason.AniSub.VideoCapture", qos: .userInteractive)
    private let decodeQueue = DispatchQueue(label: "com.jason.AniSub.VideoDecode", qos: .userInteractive)

    private let bufferLock = NSLock()
    private let encoderLock = NSLock()
    private let decoderLock = NSLock()
    private let poolLock = NSLock()

    private var stream: SCStream?
    private var activeQualityMode: VideoQualityMode = .losslessRaw
    private var maxDelayCapacitySeconds: Double = 4.5

    // Lossless uncompressed path
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0
    private var poolFormat: OSType = 0
    private var rawFrameQueue: [RawFrame] = []

    // CRITICAL: Keep a strong reference to the CVPixelBuffer currently displayed by CALayer
    // so CVPixelBufferPool NEVER recycles & overwrites the live IOSurface mid-scanout (eliminates tearing!)
    @MainActor private var currentlyDisplayedPixelBuffer: CVPixelBuffer?

    // High-bitrate HEVC path
    private var compressionSession: VTCompressionSession?
    private var decompressionSession: VTDecompressionSession?
    private var decoderFormatDesc: CMFormatDescription?
    private var encodedFrameQueue: [EncodedFrame] = []
    private var needsKeyframeToDecode = true

    private var _capturedFrameCount: Int = 0
    private var _renderedFrameCount: Int = 0
    private var frameIndex: Int64 = 0

    /// Target CALayer whose `.contents` receives GPU IOSurface frames directly.
    @MainActor public weak var displayLayer: CALayer?

    /// Optional synchronized frame callback so `VideoSurfaceView` can update both the crisp
    /// video layer and the seamless GPU Gaussian-blurred subtitle patch in the exact same CATransaction!
    @MainActor public var onPresentFrame: ((_ surface: IOSurface, _ pixelBuffer: CVPixelBuffer) -> Void)?

    /// Optional look-ahead frame hook invoked on `captureQueue` ~D seconds BEFORE display
    /// so `ScreenSubtitleAnalyzer` can OCR on-screen Chinese subtitles ahead of playback!
    public var onLookAheadFrame: (@Sendable (_ pixelBuffer: CVPixelBuffer, _ captureTime: TimeInterval) -> Void)? {
        get { bufferLock.withLock { _onLookAheadFrame } }
        set { bufferLock.withLock { _onLookAheadFrame = newValue } }
    }
    private var _onLookAheadFrame: (@Sendable (_ pixelBuffer: CVPixelBuffer, _ captureTime: TimeInterval) -> Void)?

    public override init() {
        super.init()
    }

    deinit {
        tearDownEncoderSync()
        tearDownDecoderSync()
    }

    public var capturedFrameCount: Int {
        bufferLock.withLock { _capturedFrameCount }
    }

    public var renderedFrameCount: Int {
        bufferLock.withLock { _renderedFrameCount }
    }

    public func bufferedDurationSeconds() -> Double {
        bufferLock.withLock {
            switch activeQualityMode {
            case .losslessRaw:
                guard let first = rawFrameQueue.first, let last = rawFrameQueue.last else { return 0 }
                return max(0, last.captureTime - first.captureTime)
            case .highBitrateHEVC:
                guard let first = encodedFrameQueue.first, let last = encodedFrameQueue.last else { return 0 }
                return max(0, last.captureTime - first.captureTime)
            }
        }
    }

    public func flushBuffer() {
        bufferLock.withLock {
            rawFrameQueue.removeAll(keepingCapacity: true)
            encodedFrameQueue.removeAll(keepingCapacity: true)
            needsKeyframeToDecode = true
        }
    }

    /// Shifts all buffered video frame timestamps forward by `delta` when playback resumes from pause
    /// so delayed video frames stay 100% locked with delayed audio and subtitles.
    public func shiftTimestamps(by delta: TimeInterval) {
        guard abs(delta) > 0.001 else { return }
        bufferLock.withLock {
            for i in rawFrameQueue.indices {
                rawFrameQueue[i].captureTime += delta
            }
            for i in encodedFrameQueue.indices {
                encodedFrameQueue[i].captureTime += delta
            }
        }
    }

    public func start(
        windowID: CGWindowID,
        windowPointSize: CGSize,
        cropRectInWindow: CGRect?,
        qualityMode: VideoQualityMode,
        delaySeconds: Double
    ) async throws {
        await stop()

        let shareable: SCShareableContent
        do {
            shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw DelaySyncError.screenCapturePermissionDenied
        }

        guard let scWindow = shareable.windows.first(where: { $0.windowID == windowID }) else {
            throw DelaySyncError.captureWindowNotFound
        }

        let backingScale = await MainActor.run {
            NSScreen.main?.backingScaleFactor ?? 2.0
        }

        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = SCStreamConfiguration()
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.showsCursor = false
        config.capturesAudio = false
        config.queueDepth = 6
        // Native NV12 matches 1080p H.264/HLS anime streams 1:1 with 5x less VRAM than 2.5K BGRA!
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let winBounds = CGRect(origin: .zero, size: windowPointSize)
        var targetPoints = windowPointSize
        if let crop = cropRectInWindow {
            let clamped = crop.intersection(winBounds)
            if clamped.width >= 240 && clamped.height >= 135 {
                config.sourceRect = clamped
                targetPoints = clamped.size
            }
        }

        // Exact crisp Full HD 1080p for lossless raw (matches 動畫瘋 max source res!), up to 2560x1440 for HEVC
        let maxW: CGFloat = (qualityMode == .losslessRaw) ? 1920 : 2560
        let maxH: CGFloat = (qualityMode == .losslessRaw) ? 1080 : 1440
        var outW = Int(min(maxW, max(640, (targetPoints.width * backingScale).rounded())))
        var outH = Int(min(maxH, max(360, (targetPoints.height * backingScale).rounded())))
        outW = outW & ~1
        outH = outH & ~1

        config.width = outW
        config.height = outH

        if qualityMode == .highBitrateHEVC {
            try setupHardwareHEVCEncoder(width: Int32(outW), height: Int32(outH))
        }

        bufferLock.withLock {
            self.activeQualityMode = qualityMode
            self.maxDelayCapacitySeconds = max(4.0, delaySeconds + 2.0)
            self.rawFrameQueue.removeAll(keepingCapacity: true)
            self.encodedFrameQueue.removeAll(keepingCapacity: true)
            self.needsKeyframeToDecode = true
            self._capturedFrameCount = 0
            self._renderedFrameCount = 0
            self.frameIndex = 0
        }

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await newStream.startCapture()

        bufferLock.withLock {
            self.stream = newStream
        }
    }

    public func stop() async {
        let activeStream = bufferLock.withLock { () -> SCStream? in
            let s = self.stream
            self.stream = nil
            self.rawFrameQueue.removeAll()
            self.encodedFrameQueue.removeAll()
            self.needsKeyframeToDecode = true
            return s
        }
        if let activeStream {
            try? await activeStream.stopCapture()
        }
        tearDownEncoderSync()
        tearDownDecoderSync()
        await MainActor.run {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.displayLayer?.contents = nil
            CATransaction.commit()
            self.currentlyDisplayedPixelBuffer = nil
        }
        poolLock.withLock {
            self.pixelBufferPool = nil
            self.poolWidth = 0
            self.poolHeight = 0
            self.poolFormat = 0
        }
    }

    public func renderFrames(upTo displayTime: TimeInterval) {
        let mode = bufferLock.withLock { activeQualityMode }
        switch mode {
        case .losslessRaw:
            let latestDue = bufferLock.withLock { () -> RawFrame? in
                var latest: RawFrame?
                while let first = rawFrameQueue.first, first.captureTime <= displayTime {
                    latest = rawFrameQueue.removeFirst()
                }
                return latest
            }
            guard let frame = latestDue else { return }
            let pixelBuffer = frame.pixelBuffer
            bufferLock.withLock { _renderedFrameCount += 1 }
            presentPixelBufferOnMain(pixelBuffer)

        case .highBitrateHEVC:
            let dueFrames = bufferLock.withLock { () -> [EncodedFrame] in
                var due: [EncodedFrame] = []
                while let first = encodedFrameQueue.first, first.captureTime <= displayTime {
                    due.append(encodedFrameQueue.removeFirst())
                }
                return due
            }
            guard !dueFrames.isEmpty else { return }
            decodeQueue.async { [weak self] in
                self?.decodeAndPresentHEVC(frames: dueFrames)
            }
        }
    }

    private func presentPixelBufferOnMain(_ pixelBuffer: CVPixelBuffer) {
        guard let surfaceRef = CVPixelBufferGetIOSurface(pixelBuffer) else { return }
        let surface: IOSurface = unsafeBitCast(surfaceRef.takeUnretainedValue(), to: IOSurface.self)
        // Wrap CVPixelBuffer in an @unchecked Sendable box so main actor retains it cleanly
        let holder = PixelBufferBox(pixelBuffer)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let callback = self.onPresentFrame {
                callback(surface, holder.pixelBuffer)
            } else if let layer = self.displayLayer {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.contents = surface
                CATransaction.commit()
            }
            // Retain the pixel buffer until AFTER the next frame replaces it on screen (zero tearing!)
            self.currentlyDisplayedPixelBuffer = holder.pixelBuffer
        }
    }

    private final class PixelBufferBox: @unchecked Sendable {
        let pixelBuffer: CVPixelBuffer
        init(_ pb: CVPixelBuffer) { self.pixelBuffer = pb }
    }

    // MARK: - Lossless Owned IOSurface Copy

    private func ensurePixelBufferPool(width: Int, height: Int, format: OSType) -> CVPixelBufferPool? {
        poolLock.withLock {
            if let existing = pixelBufferPool, poolWidth == width, poolHeight == height, poolFormat == format {
                return existing
            }
            pixelBufferPool = nil

            let poolAttrs: [CFString: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey: 24
            ]
            let pixelAttrs: [CFString: Any] = [
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ]
            var created: CVPixelBufferPool?
            let st = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, pixelAttrs as CFDictionary, &created)
            guard st == kCVReturnSuccess, let pool = created else { return nil }
            pixelBufferPool = pool
            poolWidth = width
            poolHeight = height
            poolFormat = format
            return pool
        }
    }

    private func copyPixelBufferToOwnedIOSurface(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(src)
        let height = CVPixelBufferGetHeight(src)
        let format = CVPixelBufferGetPixelFormatType(src)

        guard let pool = ensurePixelBufferPool(width: width, height: height, format: format) else { return nil }
        var dstOut: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dstOut) == kCVReturnSuccess,
              let dst = dstOut else { return nil }

        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(dst, [])
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
        }

        if CVPixelBufferIsPlanar(src) {
            let planes = CVPixelBufferGetPlaneCount(src)
            for p in 0..<planes {
                guard let sBase = CVPixelBufferGetBaseAddressOfPlane(src, p),
                      let dBase = CVPixelBufferGetBaseAddressOfPlane(dst, p) else { continue }
                let sStride = CVPixelBufferGetBytesPerRowOfPlane(src, p)
                let dStride = CVPixelBufferGetBytesPerRowOfPlane(dst, p)
                let rows = CVPixelBufferGetHeightOfPlane(src, p)
                let copyBytes = min(sStride, dStride)
                if sStride == dStride {
                    memcpy(dBase, sBase, sStride * rows)
                } else {
                    for r in 0..<rows {
                        memcpy(dBase.advanced(by: r * dStride), sBase.advanced(by: r * sStride), copyBytes)
                    }
                }
            }
        } else {
            guard let sBase = CVPixelBufferGetBaseAddress(src),
                  let dBase = CVPixelBufferGetBaseAddress(dst) else { return nil }
            let sStride = CVPixelBufferGetBytesPerRow(src)
            let dStride = CVPixelBufferGetBytesPerRow(dst)
            let rows = CVPixelBufferGetHeight(src)
            let copyBytes = min(sStride, dStride)
            if sStride == dStride {
                memcpy(dBase, sBase, sStride * rows)
            } else {
                for r in 0..<rows {
                    memcpy(dBase.advanced(by: r * dStride), sBase.advanced(by: r * sStride), copyBytes)
                }
            }
        }

        CVBufferPropagateAttachments(src, dst)
        return dst
    }

    // MARK: - High-Bitrate Hardware HEVC Path (30 Mbps, Quality 0.92)

    private func setupHardwareHEVCEncoder(width: Int32, height: Int32) throws {
        tearDownEncoderSync()
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: VideoDelayPipeline.compressionOutputCallback,
            refcon: selfPtr,
            compressionSessionOut: &session
        )
        guard status == noErr, let created = session else {
            throw DelaySyncError.videoEncoderFailed(status)
        }
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_Quality, value: 0.92 as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AverageBitRate, value: 30_000_000 as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 30 as CFNumber)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1.0 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(created)
        encoderLock.withLock { self.compressionSession = created }
    }

    private func decodeAndPresentHEVC(frames: [EncodedFrame]) {
        var slice = frames[...]
        if slice.count > 12, let lastKeyIdx = slice.lastIndex(where: { $0.isKeyframe }) {
            slice = slice[lastKeyIdx...]
        }

        for frame in slice {
            let waitingForKey = bufferLock.withLock { needsKeyframeToDecode }
            if waitingForKey {
                guard frame.isKeyframe else { continue }
                bufferLock.withLock { needsKeyframeToDecode = false }
            }
            guard let formatDesc = CMSampleBufferGetFormatDescription(frame.sampleBuffer),
                  let decomp = ensureDecompressionSession(for: formatDesc) else { continue }

            var infoFlags = VTDecodeInfoFlags()
            let st = VTDecompressionSessionDecodeFrame(decomp, sampleBuffer: frame.sampleBuffer, flags: [], infoFlagsOut: &infoFlags) { [weak self] status, _, imageBuffer, _, _ in
                guard status == noErr, let self, let pb = imageBuffer else { return }
                self.bufferLock.withLock { self._renderedFrameCount += 1 }
                self.presentPixelBufferOnMain(pb)
            }
            if st != noErr {
                bufferLock.withLock { needsKeyframeToDecode = true }
            }
        }
    }

    private func ensureDecompressionSession(for formatDesc: CMFormatDescription) -> VTDecompressionSession? {
        decoderLock.withLock {
            if let existing = decompressionSession, let cur = decoderFormatDesc,
               CMFormatDescriptionEqual(cur, otherFormatDescription: formatDesc) {
                return existing
            }
            if let old = decompressionSession {
                VTDecompressionSessionInvalidate(old)
                decompressionSession = nil
                decoderFormatDesc = nil
            }
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ]
            var created: VTDecompressionSession?
            let st = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: formatDesc,
                decoderSpecification: nil,
                imageBufferAttributes: attrs as CFDictionary,
                outputCallback: nil,
                decompressionSessionOut: &created
            )
            guard st == noErr, let valid = created else { return nil }
            decompressionSession = valid
            decoderFormatDesc = formatDesc
            return valid
        }
    }

    private func tearDownEncoderSync() {
        let session = encoderLock.withLock { () -> VTCompressionSession? in
            let s = self.compressionSession
            self.compressionSession = nil
            return s
        }
        if let session { VTCompressionSessionInvalidate(session) }
    }

    private func tearDownDecoderSync() {
        let session = decoderLock.withLock { () -> VTDecompressionSession? in
            let s = self.decompressionSession
            self.decompressionSession = nil
            self.decoderFormatDesc = nil
            return s
        }
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    private static let compressionOutputCallback: VTCompressionOutputCallback = { refcon, sourceFrameRefCon, status, _, sampleBuffer in
        guard status == noErr, let refcon, let sampleBuffer, CMSampleBufferDataIsReady(sampleBuffer) else {
            if let p = sourceFrameRefCon { p.deallocate() }
            return
        }
        let pipeline = Unmanaged<VideoDelayPipeline>.fromOpaque(refcon).takeUnretainedValue()
        let captureTime: TimeInterval
        if let p = sourceFrameRefCon {
            captureTime = p.assumingMemoryBound(to: TimeInterval.self).pointee
            p.deallocate()
        } else {
            captureTime = CACurrentMediaTime()
        }
        let isKey = VideoDelayPipeline.isSampleBufferKeyframe(sampleBuffer)
        pipeline.appendEncodedFrame(EncodedFrame(captureTime: captureTime, sampleBuffer: sampleBuffer, isKeyframe: isKey))
    }

    private func appendEncodedFrame(_ frame: EncodedFrame) {
        bufferLock.withLock {
            encodedFrameQueue.append(frame)
            _capturedFrameCount += 1
            let maxCount = Int(maxDelayCapacitySeconds * 32)
            if encodedFrameQueue.count > maxCount {
                encodedFrameQueue.removeFirst(encodedFrameQueue.count - maxCount)
                needsKeyframeToDecode = true
            }
        }
    }

    private static func isSampleBufferKeyframe(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else { return true }
        return !((first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
    }
}

// MARK: - SCStreamOutput & SCStreamDelegate

extension VideoDelayPipeline: SCStreamOutput, SCStreamDelegate {
    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              CMSampleBufferIsValid(sampleBuffer),
              let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        let captureTime = CACurrentMediaTime()
        let (mode, lookAheadHook) = bufferLock.withLock { (activeQualityMode, _onLookAheadFrame) }

        switch mode {
        case .losslessRaw:
            guard let ownedCopy = copyPixelBufferToOwnedIOSurface(imageBuffer) else { return }
            lookAheadHook?(ownedCopy, captureTime)
            bufferLock.withLock {
                rawFrameQueue.append(RawFrame(captureTime: captureTime, pixelBuffer: ownedCopy))
                _capturedFrameCount += 1
                let maxRawFrames = min(300, max(90, Int(maxDelayCapacitySeconds * 31)))
                if rawFrameQueue.count > maxRawFrames {
                    rawFrameQueue.removeFirst(rawFrameQueue.count - maxRawFrames)
                }
            }

        case .highBitrateHEVC:
            lookAheadHook?(imageBuffer, captureTime)
            let session = encoderLock.withLock { self.compressionSession }
            guard let session else { return }
            let timeBox = UnsafeMutablePointer<TimeInterval>.allocate(capacity: 1)
            timeBox.initialize(to: captureTime)
            let idx = bufferLock.withLock { () -> Int64 in
                let cur = self.frameIndex
                self.frameIndex += 1
                return cur
            }
            let st = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: imageBuffer,
                presentationTimeStamp: CMTime(value: idx, timescale: 30),
                duration: CMTime(value: 1, timescale: 30),
                frameProperties: nil,
                sourceFrameRefcon: timeBox,
                infoFlagsOut: nil
            )
            if st != noErr { timeBox.deallocate() }
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {}
}
