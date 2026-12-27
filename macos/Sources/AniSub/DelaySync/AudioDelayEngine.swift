import AVFoundation
import CoreAudio
import Foundation
import os
import QuartzCore

public enum DelaySyncError: LocalizedError, Sendable {
    case tapCreationFailed(Int32)
    case aggregateCreationFailed(Int32)
    case ioStartFailed(Int32)
    case webKitAudioNotFound
    case screenCapturePermissionDenied
    case captureWindowNotFound
    case videoEncoderFailed(Int32)
    case general(String)

    public var errorDescription: String? {
        switch self {
        case .tapCreationFailed(let status):
            return "建立內建瀏覽器音訊 Tap 失敗 (OSStatus: \(status))。請在「系統設定 → 隱私權與安全性 → 螢幕與系統音訊錄製」授權 AniSub。"
        case .aggregateCreationFailed(let status):
            return "建立虛擬音訊裝置失敗 (OSStatus: \(status))。"
        case .ioStartFailed(let status):
            return "啟動音訊緩衝管線失敗 (OSStatus: \(status))。"
        case .webKitAudioNotFound:
            return "尚未偵測到動畫瘋播放器的聲音行程，請先點擊播放影片讓聲音出現後再啟動超前同步模式。"
        case .screenCapturePermissionDenied:
            return "需要「螢幕與系統音訊錄製」權限才能將動畫瘋背景畫面同步至延遲緩衝播放器。請在系統設定授權 AniSub 後重新啟動 App。"
        case .captureWindowNotFound:
            return "找不到背景動畫瘋視窗，請確認動畫瘋分頁已載入並正在播放。"
        case .videoEncoderFailed(let status):
            return "建立硬體 H.264 影像緩衝編碼器失敗 (OSStatus: \(status))。"
        case .general(let msg):
            return msg
        }
    }
}

/// Captures our embedded WKWebView's live audio (`com.apple.WebKit.GPU` / `WebContent`),
/// mutes its direct speaker output via `CATapMuted`, sends live PCM immediately to ASR
/// (with exact speech-onset timestamps), AND delays the audio by `delaySeconds` through a
/// drift-compensated stereo Float32 ring buffer played out via AVAudioEngine + AVAudioSourceNode.
///
/// NOTE: Explicitly excludes our own main process (`com.jason.AniSub`) so our delayed
/// AVAudioEngine playback is NEVER muted or looped back!
public final class AudioDelayEngine: @unchecked Sendable {

    private final class StereoRingBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private let capacityFrames: Int
        private var left: [Float]
        private var right: [Float]
        private var writePos: Int = 0
        private var readPos: Int = 0
        private var availableFrames: Int = 0
        private var targetDelayFrames: Int
        private var hasReachedTargetDelay: Bool = false
        private var isPaused: Bool = false
        private var gain: Float = 1.0
        private var fadeInRemaining: Int = 0
        private let fadeInTotal: Int = 1024

        let sampleRate: Double

        init(sampleRate: Double, maxSeconds: Double = 15.0, delaySeconds: Double) {
            self.sampleRate = sampleRate
            self.capacityFrames = max(48_000, Int(sampleRate * maxSeconds))
            self.left = [Float](repeating: 0, count: self.capacityFrames)
            self.right = [Float](repeating: 0, count: self.capacityFrames)
            self.targetDelayFrames = max(0, min(self.capacityFrames - 4096, Int(delaySeconds * sampleRate)))
        }

        func setDelaySeconds(_ seconds: Double) {
            lock.withLock {
                targetDelayFrames = max(0, min(capacityFrames - 4096, Int(seconds * sampleRate)))
            }
        }

        func setPaused(_ paused: Bool) {
            lock.withLock {
                if isPaused && !paused {
                    fadeInRemaining = fadeInTotal
                }
                isPaused = paused
            }
        }

        func setVolume(_ volume: Float) {
            lock.withLock {
                gain = max(0.0, min(1.0, volume))
            }
        }

        func flush() {
            lock.withLock {
                writePos = 0
                readPos = 0
                availableFrames = 0
                hasReachedTargetDelay = false
                fadeInRemaining = fadeInTotal
            }
        }

        func bufferedSeconds() -> Double {
            lock.withLock { Double(availableFrames) / sampleRate }
        }

        func isReady() -> Bool {
            lock.withLock { hasReachedTargetDelay }
        }

        func write(leftSrc: UnsafePointer<Float>, rightSrc: UnsafePointer<Float>, frameCount: Int) {
            guard frameCount > 0 else { return }
            lock.withLock {
                // If overflow is imminent, drop oldest frames cleanly
                let overflow = (availableFrames + frameCount) - capacityFrames
                if overflow > 0 {
                    readPos = (readPos + overflow) % capacityFrames
                    availableFrames = max(0, availableFrames - overflow)
                }

                for i in 0..<frameCount {
                    left[writePos] = leftSrc[i]
                    right[writePos] = rightSrc[i]
                    writePos += 1
                    if writePos == capacityFrames { writePos = 0 }
                }
                availableFrames += frameCount

                if !hasReachedTargetDelay && availableFrames >= targetDelayFrames {
                    hasReachedTargetDelay = true
                    fadeInRemaining = fadeInTotal
                }
            }
        }

        func read(leftDst: UnsafeMutablePointer<Float>, rightDst: UnsafeMutablePointer<Float>, frameCount: Int) {
            lock.withLock {
                guard hasReachedTargetDelay, !isPaused, availableFrames > 0 else {
                    memset(leftDst, 0, frameCount * MemoryLayout<Float>.size)
                    memset(rightDst, 0, frameCount * MemoryLayout<Float>.size)
                    return
                }

                // Gentle clock-drift correction when buffered lead drifts > 120ms from targetDelayFrames
                let drift = availableFrames - targetDelayFrames
                let driftThreshold = Int(sampleRate * 0.12)
                if drift > driftThreshold {
                    let drop = min(drift - Int(sampleRate * 0.04), min(availableFrames / 4, 256))
                    readPos = (readPos + drop) % capacityFrames
                    availableFrames -= drop
                }

                let readable = min(frameCount, availableFrames)
                let currentGain = gain

                for i in 0..<readable {
                    var env: Float = 1.0
                    if fadeInRemaining > 0 {
                        env = Float(fadeInTotal - fadeInRemaining) / Float(fadeInTotal)
                        fadeInRemaining -= 1
                    }
                    let scale = currentGain * env
                    leftDst[i] = left[readPos] * scale
                    rightDst[i] = right[readPos] * scale
                    readPos += 1
                    if readPos == capacityFrames { readPos = 0 }
                }
                availableFrames -= readable

                if readable < frameCount {
                    let rem = frameCount - readable
                    memset(leftDst.advanced(by: readable), 0, rem * MemoryLayout<Float>.size)
                    memset(rightDst.advanced(by: readable), 0, rem * MemoryLayout<Float>.size)
                    if availableFrames == 0 {
                        // Brief underrun -> re-arm gentle fade-in
                        fadeInRemaining = fadeInTotal / 2
                    }
                }
            }
        }
    }

    private let ioQueue = DispatchQueue(label: "com.jason.AniSub.AudioDelayIO", qos: .userInteractive)
    private let stateLock = OSAllocatedUnfairLock()
    private let vadLock = OSAllocatedUnfairLock()

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var outputEngine: AVAudioEngine?
    private var ringBuffer: StereoRingBuffer?
    private var isRunning = false

    // Speech onset tracker for exact Apple streaming subtitle timestamp alignment
    private var inSpeech = false
    private var lastVoiceTime: TimeInterval = 0
    private var currentSpeechOnsetTime: TimeInterval = 0

    public init() {}

    deinit {
        stopSync()
    }

    /// Returns the most recent speech onset timestamp (in CACurrentMediaTime).
    public var recentSpeechOnsetTime: TimeInterval {
        vadLock.withLock {
            let now = CACurrentMediaTime()
            if currentSpeechOnsetTime > 0 && (now - currentSpeechOnsetTime) < 12.0 {
                return currentSpeechOnsetTime
            }
            return now - 0.35
        }
    }

    public func currentBufferedSeconds() -> Double {
        let rb = stateLock.withLock { ringBuffer }
        return rb?.bufferedSeconds() ?? 0
    }

    public func isDelayBufferReady() -> Bool {
        let rb = stateLock.withLock { ringBuffer }
        return rb?.isReady() ?? false
    }

    public func setDelaySeconds(_ seconds: Double) {
        let rb = stateLock.withLock { ringBuffer }
        rb?.setDelaySeconds(seconds)
    }

    public func setPaused(_ paused: Bool) {
        let rb = stateLock.withLock { ringBuffer }
        rb?.setPaused(paused)
    }

    public func setVolume(_ volume: Float) {
        let rb = stateLock.withLock { ringBuffer }
        rb?.setVolume(volume)
    }

    public func flushDelayBuffer() {
        let rb = stateLock.withLock { ringBuffer }
        rb?.flush()
    }

    /// Starts capturing WKWebView audio.
    /// - Parameters:
    ///   - delaySeconds: When > 0 and `muteSourceForDelay == true`, mutes live WKWebView output
    ///     via `CATapMuted` and plays it out cleanly `delaySeconds` later via AVAudioEngine.
    ///   - onLiveAudioForASR: Called immediately with live PCM audio for look-ahead speech recognition!
    public func start(
        delaySeconds: Double,
        muteSourceForDelay: Bool,
        initialVolume: Float = 1.0,
        onLiveAudioForASR: @escaping @Sendable (SendableAudioBuffer) -> Void
    ) async throws {
        stopSync()

        try stateLock.withLock {
            // 1. Resolve ONLY WebKit GPU / WebContent audio process IDs (NEVER our main AniSub PID!)
            let webKitPIDs = Self.resolveWebKitAudioObjectIDs()
            let tapDescription: CATapDescription

            if #available(macOS 26.0, *) {
                tapDescription = CATapDescription(stereoMixdownOfProcesses: webKitPIDs)
                tapDescription.bundleIDs = ["com.apple.WebKit.GPU", "com.apple.WebKit.WebContent"]
                tapDescription.isProcessRestoreEnabled = true
                tapDescription.name = "AniSub WebKit Look-Ahead Tap"
            } else {
                guard !webKitPIDs.isEmpty else {
                    throw DelaySyncError.webKitAudioNotFound
                }
                tapDescription = CATapDescription(stereoMixdownOfProcesses: webKitPIDs)
                tapDescription.name = "AniSub WebKit Look-Ahead Tap"
            }

            // Mute live WebKit output ONLY in delayed sync mode so user hears solely the delayed synced audio!
            tapDescription.muteBehavior = muteSourceForDelay ? .muted : .unmuted
            tapDescription.isPrivate = true

            var createdTapID: AudioObjectID = kAudioObjectUnknown
            let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &createdTapID)
            guard tapStatus == noErr, createdTapID != kAudioObjectUnknown else {
                throw DelaySyncError.tapCreationFailed(tapStatus)
            }
            self.tapID = createdTapID

            do {
                let tapUID = try Self.readTapUID(tapID: createdTapID)
                var tapASBD = try Self.readTapFormat(tapID: createdTapID)
                guard let tapFormat = AVAudioFormat(streamDescription: &tapASBD) else {
                    throw DelaySyncError.general("無法解析 WebKit Tap 音訊格式。")
                }

                // 2. Setup delayed AVAudioEngine output (only when delayed playback is active)
                var playbackRing: StereoRingBuffer?
                var playbackFormat: AVAudioFormat?

                if muteSourceForDelay && delaySeconds > 0 {
                    let engine = AVAudioEngine()
                    let hwFormat = engine.outputNode.outputFormat(forBus: 0)
                    let outSampleRate = hwFormat.sampleRate > 0 ? hwFormat.sampleRate : 48_000
                    let stereoOutFormat = AVAudioFormat(
                        commonFormat: .pcmFormatFloat32,
                        sampleRate: outSampleRate,
                        channels: 2,
                        interleaved: false
                    )!

                    let ring = StereoRingBuffer(
                        sampleRate: outSampleRate,
                        maxSeconds: 15.0,
                        delaySeconds: delaySeconds
                    )
                    ring.setVolume(initialVolume)

                    let sourceNode = AVAudioSourceNode(format: stereoOutFormat) { _, _, frameCount, audioBufferList -> OSStatus in
                        let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
                        guard abl.count >= 2,
                              let lPtr = abl[0].mData?.assumingMemoryBound(to: Float.self),
                              let rPtr = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                            return noErr
                        }
                        ring.read(leftDst: lPtr, rightDst: rPtr, frameCount: Int(frameCount))
                        return noErr
                    }

                    engine.attach(sourceNode)
                    engine.connect(sourceNode, to: engine.mainMixerNode, format: stereoOutFormat)
                    engine.prepare()
                    try engine.start()

                    self.outputEngine = engine
                    self.ringBuffer = ring
                    playbackRing = ring
                    playbackFormat = stereoOutFormat
                }

                // 3. Create tap-only private Aggregate Device with system output clock reference
                let aggUID = "com.jason.AniSub.TapAgg.\(UUID().uuidString)"
                var aggDesc: [String: Any] = [
                    kAudioAggregateDeviceNameKey: "AniSub Tap Device",
                    kAudioAggregateDeviceUIDKey: aggUID,
                    kAudioAggregateDeviceIsPrivateKey: true,
                    kAudioAggregateDeviceIsStackedKey: false,
                    kAudioAggregateDeviceTapAutoStartKey: true,
                    kAudioAggregateDeviceTapListKey: [
                        [
                            kAudioSubTapDriftCompensationKey: true,
                            kAudioSubTapUIDKey: tapUID
                        ]
                    ]
                ]
                if let defaultOutUID = Self.readDefaultOutputDeviceUID() {
                    aggDesc[kAudioAggregateDeviceClockDeviceKey] = defaultOutUID
                }

                var createdAggID: AudioObjectID = kAudioObjectUnknown
                let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAggID)
                guard aggStatus == noErr, createdAggID != kAudioObjectUnknown else {
                    throw DelaySyncError.aggregateCreationFailed(aggStatus)
                }
                self.aggregateDeviceID = createdAggID

                // 4. Register IO Proc callback
                let capturedASBD = tapASBD
                let capturedTapFormat = tapFormat
                let capturedRing = playbackRing
                let capturedPlaybackFormat = playbackFormat

                var createdIOProc: AudioDeviceIOProcID?
                let ioStatus = AudioDeviceCreateIOProcIDWithBlock(
                    &createdIOProc,
                    createdAggID,
                    ioQueue
                ) { [weak self] _, inInputData, _, _, _ in
                    let now = CACurrentMediaTime()
                    guard let pcm = Self.copyPCMBuffer(
                        inputData: inInputData,
                        asbd: capturedASBD,
                        format: capturedTapFormat
                    ) else { return }

                    let rms = AudioPCMUtilities.computeRMS(buffer: pcm)
                    self?.updateSpeechOnsetTracker(rms: rms, now: now)

                    // Branch 1: Push into delayed audio playback ring buffer
                    if let ring = capturedRing, let targetFmt = capturedPlaybackFormat {
                        if let converted = AudioPCMUtilities.convert(buffer: pcm, to: targetFmt),
                           let channels = converted.floatChannelData,
                           converted.format.channelCount >= 2 {
                            ring.write(
                                leftSrc: channels[0],
                                rightSrc: channels[1],
                                frameCount: Int(converted.frameLength)
                            )
                        }
                    }

                    // Branch 2: Dispatch live audio IMMEDIATELY to ASR engine!
                    onLiveAudioForASR(SendableAudioBuffer(buffer: pcm, rmsLevel: rms, captureTime: now))
                }

                guard ioStatus == noErr, let validProc = createdIOProc else {
                    throw DelaySyncError.ioStartFailed(ioStatus)
                }
                self.ioProcID = validProc

                let startStatus = AudioDeviceStart(createdAggID, validProc)
                guard startStatus == noErr else {
                    throw DelaySyncError.ioStartFailed(startStatus)
                }

                self.isRunning = true
            } catch {
                cleanupUnlocked()
                throw error
            }
        }
    }

    public func stop() async {
        stopSync()
    }

    public func stopImmediately() {
        stopSync()
    }

    private func stopSync() {
        stateLock.withLock {
            cleanupUnlocked()
        }
    }

    private func cleanupUnlocked() {
        if aggregateDeviceID != kAudioObjectUnknown, let proc = ioProcID {
            AudioDeviceStop(aggregateDeviceID, proc)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, proc)
            ioProcID = nil
        }
        if aggregateDeviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
        outputEngine?.stop()
        outputEngine = nil
        ringBuffer = nil
        isRunning = false
    }

    private func updateSpeechOnsetTracker(rms: Float, now: TimeInterval) {
        vadLock.withLock {
            if rms >= 0.015 {
                if !inSpeech && (now - lastVoiceTime) > 0.35 {
                    currentSpeechOnsetTime = now
                }
                inSpeech = true
                lastVoiceTime = now
            } else if inSpeech && (now - lastVoiceTime) > 0.45 {
                inSpeech = false
            }
        }
    }

    // MARK: - Core Audio Helpers

    private static func copyPCMBuffer(
        inputData: UnsafePointer<AudioBufferList>,
        asbd: AudioStreamBasicDescription,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let srcList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard let first = srcList.first, first.mDataByteSize > 0 else { return nil }
        let bpf = max(Int(asbd.mBytesPerFrame), 1)
        let frames = AVAudioFrameCount(Int(first.mDataByteSize) / bpf)
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        pcm.frameLength = frames

        let dstList = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        for i in 0..<min(srcList.count, dstList.count) {
            if let s = srcList[i].mData, let d = dstList[i].mData {
                let bytes = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
                if bytes > 0 { memcpy(d, s, bytes) }
            }
        }
        return pcm
    }

    private static func resolveWebKitAudioObjectIDs() -> [AudioObjectID] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize
        ) == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &ids
        ) == noErr else { return [] }

        let targetBundles: Set<String> = ["com.apple.WebKit.GPU", "com.apple.WebKit.WebContent"]
        var activeMatches: [AudioObjectID] = []
        var allMatches: [AudioObjectID] = []

        for objID in ids where objID != kAudioObjectUnknown {
            // Never tap our own main process (which plays the delayed AVAudioEngine output!)
            if readPID(for: objID) == ownPID { continue }
            guard let bundle = readBundleID(for: objID), targetBundles.contains(bundle) else { continue }
            allMatches.append(objID)
            if readIsRunningOutput(for: objID) {
                activeMatches.append(objID)
            }
        }
        return activeMatches.isEmpty ? allMatches : activeMatches
    }

    private static func readPID(for objID: AudioObjectID) -> pid_t? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(objID, &addr, 0, nil, &size, &pid) == noErr else { return nil }
        return pid
    }

    private static func readBundleID(for objID: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(objID, &addr, 0, nil, &size, &cfStr) == noErr,
              let val = cfStr?.takeRetainedValue() else { return nil }
        return val as String
    }

    private static func readIsRunningOutput(for objID: AudioObjectID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objID, &addr, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }

    private static func readTapUID(tapID: AudioObjectID) throws -> String {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let val = cfStr?.takeRetainedValue() else {
            throw DelaySyncError.tapCreationFailed(status)
        }
        return val as String
    }

    private static func readTapFormat(tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd)
        guard status == noErr else {
            throw DelaySyncError.tapCreationFailed(status)
        }
        return asbd
    }

    private static func readDefaultOutputDeviceUID() -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioObjectID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else { return nil }

        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &uidAddr, 0, nil, &uidSize, &cfUID) == noErr,
              let uid = cfUID?.takeRetainedValue() else { return nil }
        return uid as String
    }
}
