// ImportScratch.swift — a temporary folder for the importer tests plus synthetic signals written as audio files.
// Own helper (Fixtures.swift belongs to A-audio). Nothing here touches an audio device.
import AVFAudio
import Foundation

/// Removed when the test-suite instance is released.
final class ImportScratch {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SlapAudioImport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func path(_ relative: String) -> URL { url.appendingPathComponent(relative) }

    /// Writes `channels` (equal lengths) as Float32 PCM (.wav/.caf) or AAC (.m4a) at `sampleRate`.
    @discardableResult
    func write(_ relative: String, sampleRate: Double, channels: [[Float]]) throws -> URL {
        let out = path(relative)
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        let settings: [String: Any]
        if out.pathExtension == "m4a" {
            settings = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
                        AVNumberOfChannelsKey: channels.count, AVEncoderBitRateKey: 128_000]
        } else {
            settings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
                        AVNumberOfChannelsKey: channels.count, AVLinearPCMBitDepthKey: 32,
                        AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                        AVLinearPCMIsNonInterleaved: false]
        }
        let frames = channels.first?.count ?? 0
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels.count))!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(frames, 1)))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for (c, samples) in channels.enumerated() {
            for i in 0..<frames { buffer.floatChannelData![c][i] = samples[i] }
        }
        // The file is finalized when `file` is released at the end of this scope.
        let file = try AVAudioFile(forWriting: out, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        if frames > 0 { try file.write(from: buffer) }
        return out
    }

    @discardableResult
    func bytes(_ relative: String, _ data: Data) throws -> URL {
        let out = path(relative)
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: out)
        return out
    }

    /// Visible entries of a folder (sorted names), empty if it does not exist.
    func listing(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }
}

enum ImportSignal {
    static func sine(_ sr: Double, seconds: Double, freq: Double = 440, amp: Float) -> [Float] {
        (0..<Int((seconds * sr).rounded())).map { amp * Float(sin(2 * Double.pi * freq * Double($0) / sr)) }
    }

    static func silence(_ sr: Double, seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int((seconds * sr).rounded()))
    }

    static func dB(_ linear: Double) -> Double { 20 * log10(linear) }
}
