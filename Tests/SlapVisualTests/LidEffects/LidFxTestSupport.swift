// LidFxTestSupport.swift — helpers for the Lid Effects tests: offscreen pixel reads (CIImage / CGImage /
// CVPixelBuffer → sRGB RGBA8 with row 0 at the top), synthetic test images, a fake frame source and a wait
// helper. Nothing here needs Screen Recording, starts ScreenCaptureKit or opens a window.
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreVideo
import Foundation
import SlapCore
@testable import SlapVisual

/// sRGB RGBA8 pixels, row 0 = top of the image.
struct LidFxBitmap {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    init?(_ image: CGImage) {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let ok: Bool = data.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        width = w
        height = h
        bytes = data
    }

    init?(_ image: CIImage, compositor: LidEffectsCompositor = .shared) {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let cg = compositor.makeCGImage(image, colorSpace: space) else { return nil }
        self.init(cg)
    }

    /// Reads a BGRA CVPixelBuffer (as rendered by the live path) without colour conversion.
    init?(bgra buffer: CVPixelBuffer) {
        width = CVPixelBufferGetWidth(buffer)
        height = CVPixelBufferGetHeight(buffer)
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        var data = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let o = (y * width + x) * 4
                data[o] = row[x * 4 + 2]; data[o + 1] = row[x * 4 + 1]; data[o + 2] = row[x * 4]
                data[o + 3] = row[x * 4 + 3]
            }
        }
        bytes = data
    }

    /// Rec. 709 luma of the encoded values, 0...1.
    func luma(_ x: Int, _ y: Int) -> Double {
        let o = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
        return (0.2126 * Double(bytes[o]) + 0.7152 * Double(bytes[o + 1]) + 0.0722 * Double(bytes[o + 2])) / 255
    }

    func alpha(_ x: Int, _ y: Int) -> Double {
        Double(bytes[(min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4 + 3]) / 255
    }

    /// Mean |ΔL| between horizontal neighbours over rows [top, bottom) and columns [left, right) — fine detail.
    func detail(rows: Range<Int>, columns: Range<Int>? = nil) -> Double {
        let cols = columns ?? 0..<width
        var sum = 0.0, n = 0
        for y in rows where y >= 0 && y < height {
            for x in cols.lowerBound..<(cols.upperBound - 1) where x >= 0 && x + 1 < width {
                sum += abs(luma(x + 1, y) - luma(x, y))
                n += 1
            }
        }
        return n > 0 ? sum / Double(n) : 0
    }

    func meanLuma(rows: Range<Int>, columns: Range<Int>? = nil) -> Double {
        let cols = columns ?? 0..<width
        var sum = 0.0, n = 0
        for y in rows where y >= 0 && y < height {
            for x in cols where x >= 0 && x < width {
                sum += luma(x, y)
                n += 1
            }
        }
        return n > 0 ? sum / Double(n) : 0
    }

    func maxDifference(_ other: LidFxBitmap) -> Int {
        guard width == other.width, height == other.height else { return Int.max }
        var m = 0
        for i in 0..<bytes.count where i % 4 != 3 { m = max(m, abs(Int(bytes[i]) - Int(other.bytes[i]))) }
        return m
    }

    /// Rows of a fraction range from the top.
    func rows(_ from: Double, _ to: Double) -> Range<Int> {
        Int((from * Double(height)).rounded())..<Int((to * Double(height)).rounded())
    }
}

enum LidFxImages {
    /// Black/white checkerboard with `cell`-pixel squares (fine detail everywhere).
    static func checkerboard(width: Int, height: Int, cell: Float = 4) -> CIImage {
        let f = CIFilter.checkerboardGenerator()
        f.center = .zero
        f.color0 = CIColor(red: 1, green: 1, blue: 1)
        f.color1 = CIColor(red: 0, green: 0, blue: 0)
        f.width = cell
        f.sharpness = 1
        return (f.outputImage ?? .empty()).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    static func uniform(width: Int, height: Int, white: CGFloat = 1) -> CIImage {
        CIImage(color: CIColor(red: white, green: white, blue: white))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// An IOSurface-backed BGRA buffer with `image` rendered into it (sRGB tagged), like a captured frame.
    static func buffer(_ image: CIImage, width: Int, height: Int) -> CVPixelBuffer? {
        guard let buffer = LidEffectsCompositor.makePixelBuffer(width: width, height: height),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        do { try LidEffectsCompositor.shared.render(image, to: buffer, colorSpace: space) } catch { return nil }
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        return buffer
    }

    /// A frame with only the given effects (everything else off).
    static func frame(progress: Double = 0.5, tilt: Double = 0, feather: Double = 0, blur: Double = 0,
                      layers: [LidBlurLayer] = LidEffectModel.blurLayers, shade: Double = 0) -> LidEffectFrame {
        LidEffectFrame(progress: progress, tiltDegrees: tilt, featherFraction: feather, blurOpacity: blur,
                       blurLayers: blur > 0 ? layers : [], shadeOpacity: shade)
    }
}

/// A frame source the test drives: counts calls, can fail, emits frames on demand from a background queue.
final class LidFxFakeSource: LidEffectsFrameSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _onFrame: ((CVPixelBuffer) -> Void)?
    private var _onStop: ((Error) -> Void)?
    private(set) var prepares = 0
    private(set) var starts = 0
    private(set) var stops = 0
    var prepareError: Error?
    var startError: Error?
    /// Emit `frameOnStart` right after a successful start (like a still desktop).
    var frameOnStart: CVPixelBuffer?
    private let queue = DispatchQueue(label: "lidfx.fake.source")

    var onFrame: ((CVPixelBuffer) -> Void)? {
        get { lock.withLock { _onFrame } }
        set { lock.withLock { _onFrame = newValue } }
    }

    var onStop: ((Error) -> Void)? {
        get { lock.withLock { _onStop } }
        set { lock.withLock { _onStop = newValue } }
    }

    var counts: (prepares: Int, starts: Int, stops: Int) { lock.withLock { (prepares, starts, stops) } }

    func prepare() async throws {
        lock.withLock { prepares += 1 }
        if let prepareError { throw prepareError }
    }

    func start() async throws {
        lock.withLock { starts += 1 }
        if let startError { throw startError }
        if let frame = frameOnStart { emit(frame) }
    }

    func stop() async {
        lock.withLock { stops += 1 }
    }

    /// Delivers `buffer` on the source's queue (as ScreenCaptureKit would) and waits until the callback returned.
    func emit(_ buffer: CVPixelBuffer) {
        queue.sync { onFrame?(buffer) }
    }

    func interrupt(_ error: Error) {
        queue.sync { onStop?(error) }
    }
}

/// Polls `condition` on the main actor (5 ms steps) until it holds or `timeout` passes.
@MainActor
func lidFxWait(timeout: Double = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline { return false }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return true
}

/// Lets queued main-queue blocks (renderer deliveries) run.
@MainActor
func lidFxDrainMain(_ seconds: Double = 0.05) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
}
