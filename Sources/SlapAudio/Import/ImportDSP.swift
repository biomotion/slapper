// ImportDSP.swift — sample-level helpers for PackImporter / AudioAnalysis: measurement (peak, gated RMS),
// silence trim, fades, truncation and gain. Clips are plain [[Float]] (one array per channel, equal lengths),
// so every step is a pure function that tests can check without files.
import AVFAudio
import Foundation

enum ImportDSP {
    /// Gated-RMS block length and gate (blocks at or below the gate are ignored, like silence between words).
    static let gateBlockSeconds = 0.05
    static let gatedRMSFloordBFS = -50.0
    /// Silence trim: threshold and the audio kept before the first / after the last sample above it.
    static let silenceThresholddBFS = -45.0
    static let preRollSeconds = 0.005
    static let postRollSeconds = 0.010
    static let fadeInSeconds = 0.005
    static let fadeOutSeconds = 0.010
    /// Fade-out applied where a too-long clip is cut.
    static let truncateFadeSeconds = 0.050

    static func linear(dB: Double) -> Double { pow(10, dB / 20) }

    static func dBFS(_ linear: Double) -> Double { linear > 0 ? 20 * log10(linear) : -.infinity }

    // MARK: Buffers

    static func channels(of buffer: AVAudioPCMBuffer) -> [[Float]] {
        guard let data = buffer.floatChannelData else { return [] }
        let n = Int(buffer.frameLength)
        return (0..<Int(buffer.format.channelCount)).map { Array(UnsafeBufferPointer(start: data[$0], count: n)) }
    }

    /// Float32 deinterleaved buffer at `sampleRate` holding `channels` (nil for an empty clip).
    static func buffer(_ channels: [[Float]], sampleRate: Double) -> AVAudioPCMBuffer? {
        let frames = channels.first?.count ?? 0
        guard !channels.isEmpty, frames > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels.count)),
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(frames, 1))),
              let data = out.floatChannelData else { return nil }
        for (c, samples) in channels.enumerated() {
            samples.withUnsafeBufferPointer { data[c].update(from: $0.baseAddress!, count: frames) }
        }
        out.frameLength = AVAudioFrameCount(frames)
        return out
    }

    // MARK: Measurement

    static func peak(_ channels: [[Float]]) -> Double {
        var p: Float = 0
        for ch in channels { for x in ch { p = max(p, abs(x)) } }
        return Double(p)
    }

    /// RMS over all channels of the blocks (`gateBlockSeconds`) whose own RMS is above `gatedRMSFloordBFS`;
    /// 0 when every block is below the gate.
    static func gatedRMS(_ channels: [[Float]], sampleRate: Double) -> Double {
        let frames = channels.first?.count ?? 0
        guard frames > 0, sampleRate > 0 else { return 0 }
        let block = max(1, Int((gateBlockSeconds * sampleRate).rounded()))
        let gate = pow(10, gatedRMSFloordBFS / 10)        // mean-square threshold
        var sum = 0.0
        var count = 0
        var start = 0
        while start < frames {
            let end = min(start + block, frames)
            var blockSum = 0.0
            for ch in channels {
                for i in start..<end { let x = Double(ch[i]); blockSum += x * x }
            }
            let blockCount = (end - start) * channels.count
            if blockSum / Double(blockCount) > gate {
                sum += blockSum
                count += blockCount
            }
            start = end
        }
        return count > 0 ? (sum / Double(count)).squareRoot() : 0
    }

    // MARK: Editing

    /// First and one-past-last frame to keep: pre-roll before the first sample above the threshold and
    /// post-roll after the last one. nil if no sample is above the threshold.
    static func trimRange(_ channels: [[Float]], sampleRate: Double) -> Range<Int>? {
        let frames = channels.first?.count ?? 0
        let threshold = Float(linear(dB: silenceThresholddBFS))
        func loud(_ i: Int) -> Bool { channels.contains { abs($0[i]) > threshold } }
        guard let first = (0..<frames).first(where: loud), let last = (0..<frames).last(where: loud) else { return nil }
        let pre = Int((preRollSeconds * sampleRate).rounded())
        let post = Int((postRollSeconds * sampleRate).rounded())
        return max(0, first - pre)..<min(frames, last + 1 + post)
    }

    static func slice(_ channels: [[Float]], _ range: Range<Int>) -> [[Float]] {
        channels.map { Array($0[range]) }
    }

    /// Linear fade-in over the first `inFrames` and fade-out (ending at 0) over the last `outFrames`;
    /// both are limited to half the clip.
    static func fade(_ channels: inout [[Float]], inFrames: Int, outFrames: Int) {
        let frames = channels.first?.count ?? 0
        guard frames > 1 else { return }
        let fin = min(inFrames, frames / 2), fout = min(outFrames, frames / 2)
        for c in channels.indices {
            for i in 0..<fin { channels[c][i] *= Float(i) / Float(fin) }
            for j in 0..<fout { channels[c][frames - 1 - j] *= Float(j) / Float(fout) }
        }
    }

    static func scale(_ channels: inout [[Float]], by gain: Double) {
        guard gain != 1 else { return }
        let g = Float(gain)
        for c in channels.indices { for i in channels[c].indices { channels[c][i] *= g } }
    }

    /// Gain that brings the gated RMS to `targetRMSdBFS` without the peak exceeding `peakCeilingdBFS`
    /// (scale only: no limiter, no clipping). 1 when there is nothing to measure.
    static func normalizationGain(rms: Double, peak: Double, targetRMSdBFS: Double, peakCeilingdBFS: Double) -> Double {
        guard peak > 0 else { return 1 }
        let ceiling = linear(dB: peakCeilingdBFS)
        var gain = rms > 0 ? linear(dB: targetRMSdBFS) / rms : 1
        if peak * gain > ceiling { gain = ceiling / peak }
        return gain
    }
}
