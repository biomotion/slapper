// LoopFixtures.swift — loop sources written on the fly (Float32 PCM, so a 48 kHz file decodes sample-exact) and
// the measurements the loop tests share: alignment against the source modulo its length, adjacent-sample jumps,
// envelopes of a DC loop, burst onsets.
import AVFAudio
import Foundation
@testable import SlapAudio

enum LoopKit {
    static let sr = 48_000.0

    /// A loop source: `frames` frames, `channels` channels, sample(c, i).
    struct Source {
        let url: URL
        let frames: Int
        let data: [[Float]]

        func value(_ channel: Int, _ i: Int) -> Float { data[channel][((i % frames) + frames) % frames] }

        /// Largest |x[i] − x[i−1]| on `channel`, wrap (last → first) included.
        func maxStep(channel: Int = 0) -> Float {
            var m: Float = 0
            for i in 0..<frames { m = max(m, abs(value(channel, i) - value(channel, i - 1))) }
            return m
        }
    }

    @discardableResult
    static func write(_ dir: FixtureDir, _ name: String, frames: Int, channels: Int = 2, sampleRate: Double = sr,
                      _ sample: (Int, Int) -> Float) throws -> Source {
        let url = dir.path(name)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
                                       AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 32,
                                       AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                                       AVLinearPCMIsNonInterleaved: false]
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels))!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        var data: [[Float]] = []
        for c in 0..<channels {
            var column = [Float](repeating: 0, count: frames)
            for i in 0..<frames { column[i] = sample(c, i) }
            buffer.floatChannelData![c].update(from: column, count: frames)
            data.append(column)
        }
        do {   // the file is finalized when it is released at the end of this scope
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buffer)
        }
        return Source(url: url, frames: frames, data: data)
    }

    /// Constant `level` on every channel (envelopes read directly from the output).
    static func dc(_ dir: FixtureDir, _ name: String, level: Float, frames: Int = 4_800) throws -> Source {
        try write(dir, name, frames: frames) { _, _ in level }
    }

    /// Seamless fingerprint: whole numbers of periods of two partials plus an offset, 4410 frames (no common
    /// divisor with the tick or slice sizes, non-zero first sample). `rightSilent` keeps the right channel at 0.
    static func fingerprint(_ dir: FixtureDir, _ name: String, rightSilent: Bool = false) throws -> Source {
        let n = 4_410
        return try write(dir, name, frames: n) { c, i in
            if c == 1 && rightSilent { return 0 }
            let x = Double(i) / Double(n)
            return Float(0.25 * sin(2 * .pi * 5 * x) + 0.15 * sin(2 * .pi * 13 * x + 0.7) + 0.05)
        }
    }

    /// 0.1 s loop: a 5 ms Hann-windowed 2 kHz burst at the start, silence after (period measurements).
    static func burst(_ dir: FixtureDir, _ name: String, frames: Int = 4_800, sampleRate: Double = sr) throws -> Source {
        let burst = Int(0.005 * sampleRate)
        return try write(dir, name, frames: frames, sampleRate: sampleRate) { _, i in
            guard i < burst else { return 0 }
            let w = 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(burst))
            return Float(0.5 * w * sin(2 * .pi * 2_000 * Double(i) / sampleRate))
        }
    }

    // MARK: Rendering and measurements

    static func render(_ engine: SoundEngine, seconds: Double, slice: AVAudioFrameCount = 4_096,
                       sampleRate: Double = sr) throws -> AVAudioPCMBuffer {
        var parts: [AVAudioPCMBuffer] = []
        var left = AVAudioFrameCount((seconds * sampleRate).rounded())
        while left > 0 {
            let n = min(slice, left)
            parts.append(try engine.render(frames: n))
            left -= n
        }
        return joined(parts)
    }

    static func samples(_ b: AVAudioPCMBuffer, channel: Int = 0) -> [Float] {
        Array(UnsafeBufferPointer(start: b.floatChannelData![channel], count: Int(b.frameLength)))
    }

    /// Largest |x[i] − x[i−1]| over `range` (clamped).
    static func maxStep(_ x: [Float], in range: Range<Int>? = nil) -> (step: Float, at: Int) {
        let r = range ?? 0..<x.count
        var m: Float = 0, at = -1
        for i in max(1, r.lowerBound)..<min(x.count, r.upperBound) where abs(x[i] - x[i - 1]) > m {
            m = abs(x[i] - x[i - 1])
            at = i
        }
        return (m, at)
    }

    /// The offset k with x[i] ≈ gain · source[i − k] over `range` (searched over a whole period), and the largest
    /// error over the range for that k.
    static func alignment(_ x: [Float], _ source: Source, channel: Int = 0, gain: Float = 1,
                          range: Range<Int>) -> (offset: Int, maxError: Float) {
        let probe = range.lowerBound..<min(range.upperBound, range.lowerBound + 600)
        var best = (offset: 0, maxError: Float.infinity)
        for k in 0..<source.frames {
            var e: Float = 0
            for i in probe {
                e = max(e, abs(x[i] - gain * source.value(channel, i - k)))
                if e >= best.maxError { break }
            }
            if e < best.maxError { best = (k, e) }
        }
        var e: Float = 0
        for i in range { e = max(e, abs(x[i] - gain * source.value(channel, i - best.offset))) }
        return (best.offset, e)
    }

    /// Frames where |x| first exceeds `threshold` after at least `quiet` frames at or below it.
    static func onsets(_ x: [Float], threshold: Float = 0.05, quiet: Int = 1_000) -> [Int] {
        var result: [Int] = []
        var below = quiet
        for (i, v) in x.enumerated() {
            if abs(v) > threshold {
                if below >= quiet { result.append(i) }
                below = 0
            } else {
                below += 1
            }
        }
        return result
    }

    static func median(_ xs: [Int]) -> Int? {
        guard !xs.isEmpty else { return nil }
        return xs.sorted()[xs.count / 2]
    }

    static func frame(_ seconds: Double, sampleRate: Double = sr) -> Int { Int((seconds * sampleRate).rounded()) }
}
