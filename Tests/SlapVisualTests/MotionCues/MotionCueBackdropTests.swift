// MotionCueBackdropTests.swift — the Simple look's backdrop: luminance grids measured from synthetic in-memory
// pixel buffers (never a screen capture), the per-side / per-cell lookup, and the black-or-white hysteresis.
import CoreVideo
import Foundation
import Testing
import SlapCore
@testable import SlapVisual

/// An in-memory pixel buffer of `format`, filled by `fill(bytes, rowBytes, width, height)`.
private func mcBuffer(_ format: OSType, width: Int = 400, height: Int = 240,
                      fill: (UnsafeMutablePointer<UInt8>, Int, Int, Int) -> Void) -> CVPixelBuffer? {
    var buffer: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, format, nil, &buffer) == kCVReturnSuccess, let buffer else { return nil }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let planar = CVPixelBufferIsPlanar(buffer)
    guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer)
    else { return nil }
    let rowBytes = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
    fill(base.assumingMemoryBound(to: UInt8.self), rowBytes, width, height)
    return buffer
}

/// 32-bit pixels: `pixel(x, y)` returns the four bytes in memory order.
private func mcBuffer32(_ format: OSType, width: Int = 400, height: Int = 240,
                        pixel: @escaping (Int, Int) -> [UInt8]) -> CVPixelBuffer? {
    mcBuffer(format, width: width, height: height) { bytes, rowBytes, w, h in
        for y in 0..<h {
            for x in 0..<w {
                let p = pixel(x, y)
                for k in 0..<4 { bytes[y * rowBytes + x * 4 + k] = p[k] }
            }
        }
    }
}

private func near(_ a: Double, _ b: Double, _ tol: Double) -> Bool { abs(a - b) <= tol }

@Suite("Motion Cues backdrop")
struct MotionCueBackdropTests {
    @Test("BGRA: a dark left edge and a bright right edge give 0 and 1 grids")
    func leftRight() throws {
        let buffer = try #require(mcBuffer32(kCVPixelFormatType_32BGRA) { x, _ in
            x < 200 ? [0, 0, 0, 255] : [255, 255, 255, 255]
        })
        let b = try #require(MotionCueBackdrop.measure(buffer))
        #expect(b.left.count == MotionCueBackdrop.rows * MotionCueBackdrop.columns)
        #expect(b.left.allSatisfy { $0 == 0 })
        #expect(b.right.allSatisfy { near($0, 1, 1e-9) })
    }

    @Test("rows run top → bottom on both sides; columns from the screen edge inwards")
    func rowsAndColumns() throws {
        let buffer = try #require(mcBuffer32(kCVPixelFormatType_32BGRA) { _, y in
            y < 120 ? [255, 255, 255, 255] : [0, 0, 0, 255]
        })
        let b = try #require(MotionCueBackdrop.measure(buffer))
        for side in [MotionCueSide.left, .right] {
            #expect(near(b.luminance(side: side, fromEdge: 0.05, fromTop: 0.1)!, 1, 1e-9))
            #expect(b.luminance(side: side, fromEdge: 0.05, fromTop: 0.9)! == 0)
        }
        // A horizontal ramp: brighter towards the middle of the screen on the left side, darker on the right.
        let ramp = try #require(mcBuffer32(kCVPixelFormatType_32BGRA) { x, _ in
            let v = UInt8(min(255, x * 255 / 399))
            return [v, v, v, 255]
        })
        let r = try #require(MotionCueBackdrop.measure(ramp))
        let leftRow = (0..<MotionCueBackdrop.columns).map { r.left[$0] }
        let rightRow = (0..<MotionCueBackdrop.columns).map { r.right[$0] }
        #expect(leftRow == leftRow.sorted() && leftRow.first! < leftRow.last!)
        #expect(rightRow == rightRow.sorted(by: >) && rightRow.first! > rightRow.last!)
        #expect(leftRow.last! < 0.3 && rightRow.last! > 0.7)                 // only the outer 26 % is measured
    }

    @Test("BGRA, ARGB and ARGB2101010 use Rec. 709 weights; pure red ≈ 0.2126")
    func formats() throws {
        let argb = try #require(mcBuffer32(kCVPixelFormatType_32ARGB) { _, _ in [255, 255, 0, 0] })
        let argbGrid = try #require(MotionCueBackdrop.measure(argb))
        #expect(near(argbGrid.right[5], 0.2126, 1e-9))
        let bgraGreen = try #require(mcBuffer32(kCVPixelFormatType_32BGRA) { _, _ in [0, 255, 0, 255] })
        let greenGrid = try #require(MotionCueBackdrop.measure(bgraGreen))
        #expect(near(greenGrid.left[7], 0.7152, 1e-9))
        // 2:10:10:10 little endian, white.
        let white: UInt32 = (3 << 30) | (1023 << 20) | (1023 << 10) | 1023
        let l10r = try #require(mcBuffer32(kCVPixelFormatType_ARGB2101010LEPacked) { _, _ in
            withUnsafeBytes(of: white.littleEndian) { Array($0) }
        })
        let l10rGrid = try #require(MotionCueBackdrop.measure(l10r))
        #expect(near(l10rGrid.left[0], 1, 1e-9))
    }

    @Test("420v / 420f: the luma plane, video range 16…235 mapped to 0…1")
    func yuv() throws {
        func luma(_ format: OSType, _ value: UInt8) throws -> MotionCueBackdrop {
            let buffer = try #require(mcBuffer(format) { bytes, rowBytes, w, h in
                for y in 0..<h { for x in 0..<w { bytes[y * rowBytes + x] = value } }
            })
            return try #require(MotionCueBackdrop.measure(buffer))
        }
        let video235 = try luma(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 235)
        let video16 = try luma(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 16)
        let video0 = try luma(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 0)
        let full255 = try luma(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, 255)
        let full51 = try luma(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, 51)
        #expect(near(video235.left[0], 1, 1e-9))
        #expect(video16.left[0] == 0)
        #expect(video0.left[0] == 0)                                        // clamped
        #expect(near(full255.right[3], 1, 1e-9))
        #expect(near(full51.right[3], 0.2, 1e-9))
    }

    @Test("unsupported formats and tiny frames give nil")
    func unsupported() throws {
        let rgb24 = try #require(mcBuffer(kCVPixelFormatType_24RGB) { _, _, _, _ in })
        #expect(MotionCueBackdrop.measure(rgb24) == nil)
        #expect(MotionCueBackdrop.measure(width: 1, height: 100) { _, _ in 1 } == nil)
        // Non-finite samples are skipped.
        let b = try #require(MotionCueBackdrop.measure(width: 100, height: 100) { x, _ in x % 2 == 0 ? .nan : 0.5 })
        #expect(b.left.allSatisfy { $0 == 0.5 || $0 == 0 })
    }

    @Test("lookup: outside the covered strip or non-finite → nil; cells by fraction")
    func lookup() {
        var left = [Double](repeating: 0, count: MotionCueBackdrop.rows * MotionCueBackdrop.columns)
        left[MotionCueBackdrop.columns * 23 + 3] = 0.9                      // bottom row, innermost column
        let b = MotionCueBackdrop(left: left, right: left)
        #expect(b.luminance(side: .left, fromEdge: 0.25, fromTop: 0.99) == 0.9)
        #expect(b.luminance(side: .left, fromEdge: 0.25, fromTop: 1.0) == 0.9)
        #expect(b.luminance(side: .left, fromEdge: 0.01, fromTop: 0.99) == 0)
        #expect(b.luminance(side: .left, fromEdge: 0.26, fromTop: 0.5) == nil)
        #expect(b.luminance(side: .left, fromEdge: -0.01, fromTop: 0.5) == nil)
        #expect(b.luminance(side: .left, fromEdge: 0.1, fromTop: .nan) == nil)
        #expect(MotionCueBackdrop(left: [], right: []).luminance(side: .right, fromEdge: 0.1, fromTop: 0.5) == nil)
    }

    @Test("black-or-white with hysteresis: dark from 0.6, white again at 0.4")
    func hysteresis() {
        typealias B = MotionCueBackdrop
        #expect(B.variant(previous: .standard, luminance: 0.59) == .standard)
        #expect(B.variant(previous: .standard, luminance: 0.6) == .dark)
        #expect(B.variant(previous: .dark, luminance: 0.45) == .dark)
        #expect(B.variant(previous: .dark, luminance: 0.4) == .standard)
        #expect(B.variant(previous: .standard, luminance: 0.5) == .standard)
        #expect(B.variant(previous: .dark, luminance: nil) == .dark)
        #expect(B.variant(previous: .standard, luminance: .nan) == .standard)
    }
}
