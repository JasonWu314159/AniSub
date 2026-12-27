import AVFoundation
import Foundation
import QuartzCore

/// Sendable PCM buffer tagged with exact monotonic capture time (CACurrentMediaTime).
public final class SendableAudioBuffer: @unchecked Sendable {
    public let buffer: AVAudioPCMBuffer
    public let sampleRate: Double
    public let rmsLevel: Float
    public let captureTime: TimeInterval

    public init(buffer: AVAudioPCMBuffer, rmsLevel: Float, captureTime: TimeInterval = CACurrentMediaTime()) {
        self.buffer = buffer
        self.sampleRate = buffer.format.sampleRate
        self.rmsLevel = rmsLevel
        self.captureTime = captureTime
    }
}

public struct TimedSpeechChunk: Sendable {
    public let samples: [Float]
    public let startTime: TimeInterval
    public let endTime: TimeInterval
}

public enum AudioPCMUtilities {
    public static let whisperFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    public static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }
        var sumSq: Double = 0
        var total = 0

        if let floatData = buffer.floatChannelData {
            let channels = Int(buffer.format.channelCount)
            if buffer.format.isInterleaved {
                let ptr = floatData[0]
                let count = frameLength * channels
                for i in 0..<count {
                    let s = Double(ptr[i])
                    sumSq += s * s
                }
                total = count
            } else {
                for ch in 0..<channels {
                    let ptr = floatData[ch]
                    for i in 0..<frameLength {
                        let s = Double(ptr[i])
                        sumSq += s * s
                    }
                    total += frameLength
                }
            }
        }
        guard total > 0 else { return 0 }
        return Float(min(1.0, max(0.0, sqrt(sumSq / Double(total)))))
    }

    public static func convert(buffer: AVAudioPCMBuffer, to targetFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        if buffer.format == targetFormat {
            return buffer
        }
        guard let converter = AVAudioConverter(from: buffer.format, to: targetFormat) else { return nil }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outCap = AVAudioFrameCount(max(1, ceil(Double(buffer.frameLength) * ratio) + 64))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return nil }

        var err: NSError?
        var consumed = false
        let status = converter.convert(to: outBuf, error: &err) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, err == nil, outBuf.frameLength > 0 else { return nil }
        return outBuf
    }

    public static func extract16kMonoSamples(from buffer: AVAudioPCMBuffer) -> [Float] {
        guard let converted = convert(buffer: buffer, to: whisperFormat),
              let ptr = converted.floatChannelData?[0] else { return [] }
        let count = Int(converted.frameLength)
        guard count > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: ptr, count: count))
    }

    public static func encodeWAV(samples: [Float], sampleRate: Int = 16_000) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = UInt32(sampleRate) * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(samples.count * 2)
        let chunkSize = 36 + dataSize

        var data = Data(capacity: 44 + Int(dataSize))
        func u32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }

        data.append(contentsOf: "RIFF".utf8); u32(chunkSize)
        data.append(contentsOf: "WAVE".utf8); data.append(contentsOf: "fmt ".utf8)
        u32(16); u16(1); u16(numChannels); u32(UInt32(sampleRate)); u32(byteRate)
        u16(blockAlign); u16(bitsPerSample); data.append(contentsOf: "data".utf8); u32(dataSize)

        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            var i16 = Int16(clamped * Float(Int16.max)).littleEndian
            withUnsafeBytes(of: &i16) { data.append(contentsOf: $0) }
        }
        return data
    }
}

/// Timestamp-preserving VAD speech segmenter so Whisper & Cloud API results
/// map back to the EXACT millisecond the character spoke in the look-ahead stream!
public actor SpeechChunkSegmenter {
    private let sampleRate: Int = 16_000
    private let speechThreshold: Float
    private let minUtteranceSeconds: Double
    private let maxUtteranceSeconds: Double
    private let silenceTriggerSeconds: Double
    private let preRollSamplesCount: Int

    private var preRollBuffer: [Float] = []
    private var activeSamples: [Float] = []
    private var isCollectingSpeech = false
    private var trailingSilenceSamples = 0
    private var utteranceStartTime: TimeInterval = 0

    public init(
        speechThreshold: Float = 0.012,
        minUtteranceSeconds: Double = 0.9,
        maxUtteranceSeconds: Double = 3.8,
        silenceTriggerSeconds: Double = 0.50,
        preRollSeconds: Double = 0.20
    ) {
        self.speechThreshold = speechThreshold
        self.minUtteranceSeconds = minUtteranceSeconds
        self.maxUtteranceSeconds = maxUtteranceSeconds
        self.silenceTriggerSeconds = silenceTriggerSeconds
        self.preRollSamplesCount = Int(preRollSeconds * 16_000)
    }

    public func reset() {
        preRollBuffer.removeAll(keepingCapacity: true)
        activeSamples.removeAll(keepingCapacity: true)
        isCollectingSpeech = false
        trailingSilenceSamples = 0
        utteranceStartTime = 0
    }

    public func append(samples: [Float], captureTime: TimeInterval) -> TimedSpeechChunk? {
        guard !samples.isEmpty else { return nil }

        var sumSq: Double = 0
        for s in samples { sumSq += Double(s) * Double(s) }
        let rms = Float(sqrt(sumSq / Double(samples.count)))
        let isSpeech = rms >= speechThreshold

        if !isCollectingSpeech {
            if isSpeech {
                isCollectingSpeech = true
                trailingSilenceSamples = 0
                let preRollSec = Double(preRollBuffer.count) / Double(sampleRate)
                utteranceStartTime = captureTime - preRollSec
                activeSamples = preRollBuffer
                activeSamples.append(contentsOf: samples)
                preRollBuffer.removeAll(keepingCapacity: true)
            } else {
                preRollBuffer.append(contentsOf: samples)
                if preRollBuffer.count > preRollSamplesCount {
                    preRollBuffer.removeFirst(preRollBuffer.count - preRollSamplesCount)
                }
            }
            return nil
        }

        activeSamples.append(contentsOf: samples)
        if isSpeech {
            trailingSilenceSamples = 0
        } else {
            trailingSilenceSamples += samples.count
        }

        let activeSeconds = Double(activeSamples.count) / Double(sampleRate)
        let silenceSeconds = Double(trailingSilenceSamples) / Double(sampleRate)

        let flushSilence = silenceSeconds >= silenceTriggerSeconds && activeSeconds >= minUtteranceSeconds
        let flushMax = activeSeconds >= maxUtteranceSeconds

        if flushSilence || flushMax {
            let emitted = activeSamples
            let startT = utteranceStartTime
            let endT = captureTime - (flushSilence ? silenceSeconds * 0.5 : 0)

            if flushMax && !flushSilence {
                let overlap = min(Int(0.30 * Double(sampleRate)), activeSamples.count)
                activeSamples = Array(activeSamples.suffix(overlap))
                utteranceStartTime = captureTime - Double(overlap) / Double(sampleRate)
                trailingSilenceSamples = 0
            } else {
                activeSamples.removeAll(keepingCapacity: true)
                isCollectingSpeech = false
                trailingSilenceSamples = 0
            }
            return TimedSpeechChunk(samples: emitted, startTime: startT, endTime: max(startT + 0.5, endT))
        }
        return nil
    }
}
