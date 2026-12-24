// MotionCueBackdrop.swift — what is behind the bands, for the Simple look ("your background, inverted"):
// a coarse luminance grid per screen edge measured from DesktopCapture frames (≤ 4 fps, 1 fps at rest, scaled
// to a quarter), so each dot can be white over dark content and black over bright content. A window cannot
// blend with other apps' pixels (no difference blend across windows), so the inversion is this black/white choice
// with hysteresis. Frames are read in the capture callback and dropped right away; nothing is kept or written.
import CoreGraphics
import CoreVideo
import Foundation
import os
import SlapCore

/// Mean luminance (0 = black, 1 = white) of the screen strips under the bands.
struct MotionCueBackdrop: Sendable, Equatable {
    /// Grid per side: rows over the full screen height (top → bottom), columns from the screen edge inwards.
    static let rows = 24
    static let columns = 4
    /// Width covered from each edge (fraction of the screen width): the widest band plus its sprites.
    static let coveredWidth = 0.26
    /// Samples per cell and axis (enough for an average; a quarter-scale capture has ~5 px per cell column).
    static let samplesPerAxis = 6

    /// rows × columns, row-major from the top; column 0 touches the screen edge.
    var left: [Double]
    var right: [Double]

    /// Luminance at a point given as fractions of the screen: from that side's edge and from the top.
    func luminance(side: MotionCueSide, fromEdge x: Double, fromTop y: Double) -> Double? {
        guard x.isFinite, y.isFinite, x >= 0, y >= 0, x < Self.coveredWidth, y <= 1 else { return nil }
        let grid = side == .left ? left : right
        guard grid.count == Self.rows * Self.columns else { return nil }
        let column = min(Self.columns - 1, Int(x / Self.coveredWidth * Double(Self.columns)))
        let row = min(Self.rows - 1, Int(y * Double(Self.rows)))
        return grid[row * Self.columns + column]
    }

    /// Pure core: averages `luma(x, y)` (pixel coordinates, top-left origin) over each cell.
    static func measure(width: Int, height: Int, luma: (Int, Int) -> Double) -> MotionCueBackdrop? {
        guard width >= 2, height >= 2 else { return nil }
        let stripWidth = max(1, Int((Double(width) * coveredWidth).rounded(.down)))
        func grid(mirrored: Bool) -> [Double] {
            var cells = [Double](repeating: 0, count: rows * columns)
            for row in 0..<rows {
                let y0 = row * height / rows, y1 = max(y0 + 1, (row + 1) * height / rows)
                for column in 0..<columns {
                    let x0 = column * stripWidth / columns, x1 = max(x0 + 1, (column + 1) * stripWidth / columns)
                    var sum = 0.0
                    var n = 0
                    for sy in 0..<samplesPerAxis {
                        let y = min(height - 1, y0 + (y1 - y0) * (2 * sy + 1) / (2 * samplesPerAxis))
                        for sx in 0..<samplesPerAxis {
                            let fromEdge = min(width - 1, x0 + (x1 - x0) * (2 * sx + 1) / (2 * samplesPerAxis))
                            let x = mirrored ? width - 1 - fromEdge : fromEdge
                            let l = luma(x, y)
                            if l.isFinite { sum += l; n += 1 }
                        }
                    }
                    cells[row * columns + column] = n > 0 ? min(1, max(0, sum / Double(n))) : 0
                }
            }
            return cells
        }
        return MotionCueBackdrop(left: grid(mirrored: false), right: grid(mirrored: true))
    }

    /// Luminance grid of one captured frame (32BGRA / 32ARGB / ARGB2101010 / 420v / 420f — what ScreenCaptureKit
    /// delivers); nil for other formats. Reads the buffer only inside this call.
    static func measure(_ buffer: CVPixelBuffer) -> MotionCueBackdrop? {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let planar = CVPixelBufferIsPlanar(buffer)
        let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, 0) : CVPixelBufferGetWidth(buffer)
        let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, 0) : CVPixelBufferGetHeight(buffer)
        let rowBytes = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer)
        else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        func rgb(_ r: Double, _ g: Double, _ b: Double) -> Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }
        switch format {
        case kCVPixelFormatType_32BGRA:
            return measure(width: width, height: height) { x, y in
                let p = bytes + y * rowBytes + x * 4
                return rgb(Double(p[2]), Double(p[1]), Double(p[0])) / 255
            }
        case kCVPixelFormatType_32ARGB:
            return measure(width: width, height: height) { x, y in
                let p = bytes + y * rowBytes + x * 4
                return rgb(Double(p[1]), Double(p[2]), Double(p[3])) / 255
            }
        case kCVPixelFormatType_ARGB2101010LEPacked:
            return measure(width: width, height: height) { x, y in
                let p = UnsafeRawPointer(bytes + y * rowBytes + x * 4)
                let v = UInt32(littleEndian: p.loadUnaligned(as: UInt32.self))
                let r = Double((v >> 20) & 0x3FF), g = Double((v >> 10) & 0x3FF), b = Double(v & 0x3FF)
                return rgb(r, g, b) / 1023
            }
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            return measure(width: width, height: height) { x, y in
                (Double(bytes[y * rowBytes + x]) - 16) / 219
            }
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return measure(width: width, height: height) { x, y in
                Double(bytes[y * rowBytes + x]) / 255
            }
        default:
            return nil
        }
    }

    /// Black-or-white choice with hysteresis: dark dot from luminance ≥ 0.6, white again at ≤ 0.4.
    static let darkAbove = 0.6
    static let lightBelow = 0.4

    static func variant(previous: MotionCueSpriteVariant, luminance: Double?) -> MotionCueSpriteVariant {
        guard let l = luminance, l.isFinite else { return previous }
        if l >= darkAbove { return .dark }
        if l <= lightBelow { return .standard }
        return previous
    }
}

/// Source of backdrop grids for the Simple look.
@MainActor
protocol MotionCuesBackdropSampling: AnyObject {
    /// Starts sampling a display; grids and failures arrive on the main actor.
    func start(displayID: CGDirectDisplayID, onBackdrop: @escaping (MotionCueBackdrop) -> Void,
               onFailure: @escaping (String) -> Void)
    /// Full rate (activeFPS) while the dots move, idleFPS while they rest.
    func setActive(_ active: Bool)
    func stop()
}

/// DesktopCapture of the built-in display at a quarter of its resolution, ≤ 4 fps (1 fps while the dots rest).
@MainActor
final class MotionCuesDesktopSampler: MotionCuesBackdropSampling {
    static let activeFPS: Double = 4
    static let idleFPS: Double = 1
    static let captureScale: Double = 0.25

    private var capture: DesktopCapture?
    private var generation = 0
    private var active = true

    func start(displayID: CGDirectDisplayID, onBackdrop: @escaping (MotionCueBackdrop) -> Void,
               onFailure: @escaping (String) -> Void) {
        stop()
        generation += 1
        let token = generation
        let capture = DesktopCapture(displayID: displayID, fps: active ? Self.activeFPS : Self.idleFPS,
                                     scale: Self.captureScale)
        // Capture queue: measure, drop the buffer, hand the small grid to main. A frame closer than 0.2 s to the
        // previous one is skipped (never more than 4 fps of work, whatever the stream delivers).
        let last = OSAllocatedUnfairLock<Double>(initialState: -.infinity)
        capture.onFrame = { [weak self] buffer in
            let now = MonotonicClock.now()
            let due = last.withLock { previous -> Bool in
                guard now - previous >= 0.2 else { return false }
                previous = now
                return true
            }
            guard due, let backdrop = MotionCueBackdrop.measure(buffer) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == token else { return }
                    onBackdrop(backdrop)
                }
            }
        }
        self.capture = capture
        Task { @MainActor [weak self] in
            do {
                try await capture.start()
            } catch {
                guard let self, self.generation == token else { return }
                self.stop()
                onFailure(String(describing: error))
            }
        }
    }

    func setActive(_ active: Bool) {
        guard active != self.active else { return }
        self.active = active
        capture?.setFrameRate(active ? Self.activeFPS : Self.idleFPS)
    }

    func stop() {
        generation += 1
        guard let capture else { return }
        self.capture = nil
        capture.onFrame = nil
        Task { await capture.stop() }
    }
}
