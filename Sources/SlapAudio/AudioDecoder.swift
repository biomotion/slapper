// AudioDecoder.swift — file → AVAudioPCMBuffer in the engine's canonical format (decode once, convert once).
//
// AVAudioFile reads wav/aiff/caf/m4a(AAC, ALAC)/flac/mp3/Opus-in-CAF/Ogg Opus on macOS 27 (not afconvert's
// Opus-in-MP4). Its processingFormat is Float32 deinterleaved at the file's rate and channel count; read() throws
// eofErr (-39) at the end instead of returning 0 frames, and file.length is only an estimate for some compressed
// formats, so files are read in chunks until EOF. AVAudioConverter then does rate + channel conversion
// (mono is copied into both channels at full level, verified bit-identical L/R).
import AVFAudio
import Foundation

public enum SoundEngineError: Error, Equatable, Sendable, CustomStringConvertible {
    /// AVAudioFile could not open or decode the file (missing, not audio, unsupported codec).
    case unreadable(URL, String)
    /// The file decoded to zero frames.
    case empty(URL)
    /// AVAudioConverter could not convert the decoded audio to the output format.
    case conversionFailed(URL, String)
    /// shutdown() was called; create a new SoundEngine.
    case shutDown

    public var description: String {
        switch self {
        case .unreadable(let url, let why): "cannot read \(url.lastPathComponent): \(why)"
        case .empty(let url): "\(url.lastPathComponent) contains no audio"
        case .conversionFailed(let url, let why): "cannot convert \(url.lastPathComponent): \(why)"
        case .shutDown: "the sound engine has been shut down"
        }
    }
}

enum AudioDecoder {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static let readChunk: AVAudioFrameCount = 16_384

    /// Canonical playback format: Float32, deinterleaved, stereo, at `sampleRate`.
    static func canonicalFormat(sampleRate: Double) -> AVAudioFormat {
        AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
    }

    /// Capacity beyond the content that a decoded buffer may keep (read() over-allocates by up to a read chunk).
    static let maxSlackFrames: AVAudioFrameCount = 4_096

    /// Reads `url` completely (at most `maxSeconds`) and converts it to `target`. The result is right-sized
    /// (the engine caches it for the app's lifetime).
    static func decode(_ url: URL, to target: AVAudioFormat, maxSeconds: Double) throws -> AVAudioPCMBuffer {
        let source = try read(url, maxSeconds: maxSeconds)
        do { return try compacted(convert(source, to: target)) } catch {
            throw SoundEngineError.conversionFailed(url, describe(error))
        }
    }

    /// `b` itself, or an exactly sized copy when its capacity exceeds the content by more than maxSlackFrames.
    static func compacted(_ b: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        guard b.frameCapacity > b.frameLength + maxSlackFrames else { return b }
        guard let copy = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: max(b.frameLength, 1)) else {
            throw Failure(description: "cannot allocate \(b.frameLength) frames")
        }
        append(b, to: copy)
        return copy
    }

    /// Bytes allocated for the buffer's samples (frame capacity × all channels).
    static func byteCount(_ b: AVAudioPCMBuffer) -> Int {
        let bytesPerFrame = Int(b.format.streamDescription.pointee.mBytesPerFrame)
        return Int(b.frameCapacity) * bytesPerFrame * (b.format.isInterleaved ? 1 : Int(b.format.channelCount))
    }

    /// Whole file in its processing format (Float32 deinterleaved, file rate/channels), truncated to `maxSeconds`.
    static func read(_ url: URL, maxSeconds: Double) throws -> AVAudioPCMBuffer {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch {
            throw SoundEngineError.unreadable(url, describe(error))
        }
        let pf = file.processingFormat
        guard pf.sampleRate > 0, pf.channelCount > 0, pf.commonFormat == .pcmFormatFloat32, !pf.isInterleaved else {
            throw SoundEngineError.unreadable(url, "unsupported processing format \(pf)")
        }
        let limit = AVAudioFrameCount(clamping: Int64(max(maxSeconds, 0) * pf.sampleRate))
        let estimate = AVAudioFrameCount(clamping: max(file.length, 0))
        guard var out = AVAudioPCMBuffer(pcmFormat: pf, frameCapacity: min(estimate, limit) + readChunk),
              let chunk = AVAudioPCMBuffer(pcmFormat: pf, frameCapacity: readChunk) else {
            throw SoundEngineError.unreadable(url, "cannot allocate \(estimate) frames")
        }
        while out.frameLength < limit {
            do {
                try file.read(into: chunk, frameCount: min(readChunk, limit - out.frameLength))
            } catch let e as NSError where e.domain == NSOSStatusErrorDomain && e.code == -39 {
                break                                   // eofErr: AVAudioFile throws at EOF
            } catch {
                if out.frameLength > 0 { break }        // keep what decoded before a damaged tail
                throw SoundEngineError.unreadable(url, describe(error))
            }
            if chunk.frameLength == 0 { break }
            if out.frameLength + chunk.frameLength > out.frameCapacity {
                let grown = max(out.frameCapacity * 2, out.frameLength + chunk.frameLength)
                guard let bigger = AVAudioPCMBuffer(pcmFormat: pf, frameCapacity: min(grown, limit + readChunk)) else {
                    throw SoundEngineError.unreadable(url, "cannot allocate \(grown) frames")
                }
                append(out, to: bigger)
                out = bigger
            }
            append(chunk, to: out)
        }
        guard out.frameLength > 0 else { throw SoundEngineError.empty(url) }
        return out
    }

    /// Same sample layout (rate, channels, sample type, interleaving): only metadata such as the layout may differ.
    static func sameLayout(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
        a.sampleRate == b.sampleRate && a.channelCount == b.channelCount
            && a.commonFormat == b.commonFormat && a.isInterleaved == b.isInterleaved
    }

    /// Converts `src` to `target` (sample rate and channel count). Returns `src` itself when the format is equal.
    static func convert(_ src: AVAudioPCMBuffer, to target: AVAudioFormat) throws -> AVAudioPCMBuffer {
        if src.format.isEqual(target) { return src }
        if sameLayout(src.format, target) {
            // e.g. a stereo 48 kHz file whose format carries a channel layout: re-tag with a plain copy.
            guard let copy = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: max(src.frameLength, 1)) else {
                throw Failure(description: "cannot allocate \(src.frameLength) frames")
            }
            append(src, to: copy)
            return copy
        }
        guard let converter = AVAudioConverter(from: src.format, to: target) else {
            throw Failure(description: "no converter \(src.format) -> \(target)")
        }
        if src.format.channelCount == 1, target.channelCount == 2 {
            converter.channelMap = [0, 0]               // mono into both channels at full level
        } else if src.format.channelCount > target.channelCount {
            converter.downmix = true
        }
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        let ratio = target.sampleRate / src.format.sampleRate
        let expected = AVAudioFrameCount(clamping: Int64((Double(src.frameLength) * ratio).rounded(.up)))
        var pieces: [AVAudioPCMBuffer] = []
        var fed = false
        while true {
            let capacity = pieces.isEmpty ? expected + 1024 : readChunk
            guard let piece = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
                throw Failure(description: "cannot allocate \(capacity) frames")
            }
            var error: NSError?
            let status = converter.convert(to: piece, error: &error) { _, inputStatus in
                if fed { inputStatus.pointee = .endOfStream; return nil }
                fed = true
                inputStatus.pointee = .haveData
                return src
            }
            if status == .error { throw error ?? Failure(description: "AVAudioConverter error") }
            if piece.frameLength > 0 { pieces.append(piece) }
            if status != .haveData || piece.frameLength == 0 { break }
        }
        return try concatenate(pieces, format: target)
    }

    static func concatenate(_ pieces: [AVAudioPCMBuffer], format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        if pieces.count == 1 { return pieces[0] }
        let total = pieces.reduce(AVAudioFrameCount(0)) { $0 + $1.frameLength }
        guard total > 0 else { throw Failure(description: "conversion produced no audio") }
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: total) else {
            throw Failure(description: "cannot allocate \(total) frames")
        }
        for p in pieces { append(p, to: out) }
        return out
    }

    /// Appends `src` after `dst.frameLength` (same channel count, deinterleaved Float32, capacity checked by caller).
    static func append(_ src: AVAudioPCMBuffer, to dst: AVAudioPCMBuffer) {
        guard let s = src.floatChannelData, let d = dst.floatChannelData else { return }
        let n = Int(min(src.frameLength, dst.frameCapacity - dst.frameLength))
        for c in 0..<Int(min(src.format.channelCount, dst.format.channelCount)) {
            (d[c] + Int(dst.frameLength)).update(from: s[c], count: n)
        }
        dst.frameLength += AVAudioFrameCount(n)
    }

    static func describe(_ error: Error) -> String {
        if let e = error as? SoundEngineError { return e.description }
        if let f = error as? Failure { return f.description }
        let ns = error as NSError
        return "\(ns.domain) code=\(ns.code)"
    }
}
