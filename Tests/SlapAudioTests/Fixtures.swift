// Fixtures.swift — audio files generated on the fly in a temporary directory, plus buffer measurements.
import AVFAudio
import Foundation

/// A temporary directory removed when the fixture is released (one per test-suite instance).
final class FixtureDir {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SlapAudioTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func path(_ name: String) -> URL { url.appendingPathComponent(name) }

    /// One sine per channel (`freqs[c]`, `amps[c]`), written as Float32 PCM (.wav/.caf) or AAC (.m4a).
    /// `onsetClick` sets the first sample of every channel to `amps[c]` (sharp onset for latency taps).
    @discardableResult
    func sine(_ name: String, sampleRate: Double, seconds: Double, freqs: [Double], amps: [Float],
              onsetClick: Bool = false) throws -> URL {
        let url = path(name)
        let channels = freqs.count
        let settings: [String: Any]
        if url.pathExtension == "m4a" {
            settings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
                        AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: 128_000]
        } else {
            settings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
                        AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 32,
                        AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false]
        }
        let frames = AVAudioFrameCount((seconds * sampleRate).rounded())
        let buffer = Self.sineBuffer(sampleRate: sampleRate, frames: frames, freqs: freqs, amps: amps, onsetClick: onsetClick)
        // The file is finalized when `file` is released at the end of this scope.
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        if frames > 0 { try file.write(from: buffer) }
        return url
    }

    static func sineBuffer(sampleRate: Double, frames: AVAudioFrameCount, freqs: [Double], amps: [Float],
                           onsetClick: Bool = false) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(freqs.count))!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(frames, 1))!
        buffer.frameLength = frames
        for c in 0..<freqs.count {
            let d = buffer.floatChannelData![c]
            for i in 0..<Int(frames) {
                d[i] = amps[c] * Float(sin(2 * Double.pi * freqs[c] * Double(i) / sampleRate))
            }
            if onsetClick, frames > 0 { d[0] = amps[c] }
        }
        return buffer
    }
}

enum Measure {
    /// Largest |sample| over all channels (or one channel).
    static func peak(_ b: AVAudioPCMBuffer, channel: Int? = nil) -> Float {
        let channels = channel.map { [$0] } ?? Array(0..<Int(b.format.channelCount))
        var p: Float = 0
        for c in channels {
            let d = b.floatChannelData![c]
            for i in 0..<Int(b.frameLength) { p = max(p, abs(d[i])) }
        }
        return p
    }

    /// First and last frame whose |sample| exceeds `threshold` on any channel.
    static func span(_ b: AVAudioPCMBuffer, threshold: Float = 1e-4) -> (first: Int, last: Int)? {
        var first: Int?, last: Int?
        for i in 0..<Int(b.frameLength) {
            for c in 0..<Int(b.format.channelCount) where abs(b.floatChannelData![c][i]) > threshold {
                if first == nil { first = i }
                last = i
                break
            }
        }
        guard let first, let last else { return nil }
        return (first, last)
    }

    /// Audible duration in seconds (span of samples above `threshold`).
    static func audibleSeconds(_ b: AVAudioPCMBuffer, threshold: Float = 1e-4) -> Double {
        guard let s = span(b, threshold: threshold) else { return 0 }
        return Double(s.last - s.first + 1) / b.format.sampleRate
    }

    /// max |L - R| over the buffer.
    static func maxChannelDifference(_ b: AVAudioPCMBuffer) -> Float {
        let l = b.floatChannelData![0], r = b.floatChannelData![1]
        var m: Float = 0
        for i in 0..<Int(b.frameLength) { m = max(m, abs(l[i] - r[i])) }
        return m
    }

    /// First frame at or after `from` whose |sample| exceeds `threshold` (on `channel`, or on any channel).
    static func firstAbove(_ b: AVAudioPCMBuffer, threshold: Float = 0, channel: Int? = nil, from: Int = 0) -> Int? {
        let channels = channel.map { [$0] } ?? Array(0..<Int(b.format.channelCount))
        for i in max(0, from)..<Int(b.frameLength) {
            for c in channels where abs(b.floatChannelData![c][i]) > threshold { return i }
        }
        return nil
    }

    /// Seconds from the buffer start to the first sample above `threshold`.
    static func onsetSeconds(_ b: AVAudioPCMBuffer, threshold: Float = 0, channel: Int? = nil, from: Int = 0) -> Double? {
        firstAbove(b, threshold: threshold, channel: channel, from: from).map { Double($0) / b.format.sampleRate }
    }

    /// Largest |sample| over frames `range` (clamped to the buffer).
    static func peak(_ b: AVAudioPCMBuffer, frames range: Range<Int>, channel: Int? = nil) -> Float {
        let channels = channel.map { [$0] } ?? Array(0..<Int(b.format.channelCount))
        let lo = max(0, range.lowerBound), hi = min(Int(b.frameLength), range.upperBound)
        var p: Float = 0
        guard lo < hi else { return 0 }
        for c in channels {
            let d = b.floatChannelData![c]
            for i in lo..<hi { p = max(p, abs(d[i])) }
        }
        return p
    }
}

/// Concatenates rendered slices (same format) into one buffer.
func joined(_ parts: [AVAudioPCMBuffer]) -> AVAudioPCMBuffer {
    let total = parts.reduce(AVAudioFrameCount(0)) { $0 + $1.frameLength }
    let out = AVAudioPCMBuffer(pcmFormat: parts[0].format, frameCapacity: max(total, 1))!
    for p in parts {
        for c in 0..<Int(p.format.channelCount) {
            (out.floatChannelData![c] + Int(out.frameLength)).update(from: p.floatChannelData![c], count: Int(p.frameLength))
        }
        out.frameLength += p.frameLength
    }
    return out
}

/// Polls `condition` every millisecond for up to `seconds` (real time). True if it became true.
func waitFor(_ seconds: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        usleep(1_000)
    }
    return condition()
}
