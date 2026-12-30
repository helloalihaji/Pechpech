import Foundation

enum AudioLeveler {
    static let targetRMS: Float = 0.025       // ~ -32 dBFS
    static let minBatchSpeechRMS: Float = 0.0005 // ~ -66 dBFS (pure silence stays untouched)
    static let maxBatchGain: Float = 24.0     // up to +27.6 dB
    static let maxPeak: Float = 0.90
    private static let hopSamples = 800       // 50 ms at 16 kHz
    private static let blockSamples = 160_000 // 10 s at 16 kHz

    /// Raises very quiet recordings toward `-32 dBFS` so Silero VAD does not drop distant or
    /// whispered speech. Normal-volume recordings (`level >= targetRMS`) and dead silence pass
    /// through untouched sample-for-sample.
    static func levelBatch(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return samples }

        var output = samples
        var runningLevel: Float = 0
        var prevGain: Float?

        var start = 0
        while start < output.count {
            let end = min(start + blockSamples, output.count)
            let p90 = percentile90HopRMS(output, range: start..<end)
            runningLevel = max(p90, runningLevel * 0.7)

            let blkPeak = peakMagnitude(output, range: start..<end)
            let gain: Float
            if runningLevel < minBatchSpeechRMS || blkPeak < 1e-6 {
                gain = 1.0
            } else {
                let raw = min(targetRMS / max(runningLevel, 1e-9), maxBatchGain, maxPeak / max(blkPeak, 1e-9))
                gain = max(1.0, raw)
            }

            let fromGain = prevGain ?? gain
            if fromGain != 1.0 || gain != 1.0 {
                let rampLen = min(hopSamples, end - start)
                for idx in start..<end {
                    let local = idx - start
                    let g = local < rampLen
                        ? fromGain + (gain - fromGain) * Float(local) / Float(rampLen)
                        : gain
                    output[idx] = max(-1.0, min(1.0, output[idx] * g))
                }
            }

            prevGain = gain
            start = end
        }

        return output
    }

    private static func percentile90HopRMS(_ samples: [Float], range: Range<Int>) -> Float {
        var hopEnergies: [Float] = []
        let count = range.count
        hopEnergies.reserveCapacity((count + hopSamples - 1) / hopSamples)

        var pos = range.lowerBound
        while pos < range.upperBound {
            let end = min(pos + hopSamples, range.upperBound)
            hopEnergies.append(rms(samples, range: pos..<end))
            pos = end
        }
        guard !hopEnergies.isEmpty else { return 0 }
        hopEnergies.sort()
        let idx = min((hopEnergies.count * 9) / 10, hopEnergies.count - 1)
        return hopEnergies[idx]
    }

    static func rms(_ samples: [Float], range: Range<Int>? = nil) -> Float {
        let r = range ?? (0..<samples.count)
        guard !r.isEmpty else { return 0 }
        var sumSq: Double = 0
        for i in r {
            let v = Double(samples[i])
            sumSq += v * v
        }
        return Float(sqrt(sumSq / Double(r.count)))
    }

    static func peakMagnitude(_ samples: [Float], range: Range<Int>? = nil) -> Float {
        let r = range ?? (0..<samples.count)
        var maxVal: Float = 0
        for i in r {
            let a = abs(samples[i])
            if a > maxVal { maxVal = a }
        }
        return maxVal
    }
}

/// Real-time adaptive auto-leveler for 80 ms live streaming chunks.
/// Tracks the room's steady noise floor so fan/AC hum is never amplified, while quiet/distant
/// speech rising above the room floor is smoothly lifted toward `-32 dBFS` before Silero VAD.
/// Unlike fast compressors, it calibrates quickly on speech onset and then tracks slowly so
/// natural syllable envelopes stay intact and inter-word pauses never pump room noise.
struct StreamingAudioLeveler: Sendable {
    static let targetRMS: Float = 0.025
    static let minSpeechRMS: Float = 0.0010 // ~ -60 dBFS
    static let maxLiveGain: Float = 16.0    // up to +24 dB
    static let maxPeak: Float = 0.88
    static let maxBoostedNoiseRMS: Float = 0.008

    private var noiseFloor: Float = 0
    private var speechRMS: Float = 0
    private var currentGain: Float = 1.0
    private var quietChunks: Int = 0
    private var speechChunks: Int = 0
    private var chunksSeen: Int = 0

    mutating func process(_ chunk: [Float]) -> [Float] {
        guard !chunk.isEmpty else { return chunk }

        let chunkRMS = AudioLeveler.rms(chunk)
        let chunkPeak = AudioLeveler.peakMagnitude(chunk)

        if chunksSeen == 0 {
            // Seed conservatively so speaking immediately on chunk 0 never poisons noiseFloor above quiet speech.
            noiseFloor = min(chunkRMS, 0.0012)
        } else if chunkRMS < noiseFloor {
            noiseFloor = noiseFloor * 0.5 + chunkRMS * 0.5
        } else if chunkRMS < min(noiseFloor * 1.5, 0.0018) {
            noiseFloor = noiseFloor * 0.92 + chunkRMS * 0.08
        }
        chunksSeen += 1

        let speechThreshold = max(Self.minSpeechRMS, noiseFloor * 2.0)
        let isSpeech = chunkRMS >= speechThreshold
        if isSpeech {
            quietChunks = 0
            speechChunks += 1
            if speechRMS == 0 {
                speechRMS = chunkRMS
            } else {
                // Fast initial lock-in (~0.4s), then slow steady tracking so syllable dynamics stay natural.
                let alpha: Float = speechChunks <= 5 ? 0.35 : 0.08
                speechRMS = speechRMS * (1.0 - alpha) + chunkRMS * alpha
            }
        } else {
            quietChunks += 1
        }

        let targetGain: Float
        if speechRMS < Self.minSpeechRMS || chunkPeak < 1e-6 {
            targetGain = 1.0
        } else {
            let needed = Self.targetRMS / max(speechRMS, 1e-9)
            let peakCap = Self.maxPeak / max(chunkPeak, 1e-9)
            let noiseCap = noiseFloor > 1e-6 ? (Self.maxBoostedNoiseRMS / noiseFloor) : Self.maxLiveGain
            var g = max(1.0, min(needed, Self.maxLiveGain, peakCap, max(1.0, noiseCap)))
            // Hold gain steady across brief inter-word pauses (~1.0s), then gently relax toward 1.0
            // instead of ever inflating gain on silence.
            if !isSpeech && quietChunks > 12 {
                g = max(1.0, 1.0 + (g - 1.0) * pow(0.92, Float(quietChunks - 12)))
            }
            targetGain = g
        }

        // Instant peak limiter on loud transients; smooth lock-in and tracking otherwise.
        let clipCap = chunkPeak > 1e-6 ? (Self.maxPeak / chunkPeak) : Self.maxLiveGain
        let nextGain: Float
        if currentGain > clipCap {
            nextGain = min(targetGain, clipCap)
        } else if speechChunks <= 5 && targetGain > currentGain {
            nextGain = currentGain + (targetGain - currentGain) * 0.60
        } else {
            nextGain = currentGain + (targetGain - currentGain) * 0.15
        }

        let fromGain = currentGain
        currentGain = nextGain

        if fromGain == 1.0 && nextGain == 1.0 {
            return chunk
        }

        var out = [Float](repeating: 0, count: chunk.count)
        let denom = Float(max(1, chunk.count))
        for i in 0..<chunk.count {
            let g = fromGain + (nextGain - fromGain) * (Float(i) / denom)
            out[i] = max(-1.0, min(1.0, chunk[i] * g))
        }
        return out
    }
}
