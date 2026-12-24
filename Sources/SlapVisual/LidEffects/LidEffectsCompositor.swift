// LidEffectsCompositor.swift — the Lid Effects image pipeline in Core Image on a Metal-backed CIContext, shared by
// the live overlay and the settings preview, plus the perspective geometry.
//
// One frame, after the slapmac.com/lid-effects demo (docs/ARCHITECTURE.md §5.9):
//   sharp desktop
//   + blur group × blurOpacity    three Gaussian copies (0.7 / 1.8 / 3.8 % of the width) masked 20→80 / 12→56 /
//                                 4→36 % from the top, stacked over transparent — so the top is blurriest
//   + shade × shadeOpacity        black radial spots in both top corners (#000b) over a top linear band (#0006)
//   × feather                     top edge fades out over 22 %·i of the height
//   → perspective                 rotateX(tilt) around the bottom edge, perspective 1400 pt (CSS transform-origin
//                                 bottom), as a projective quad map
//   over opaque black             what the receding desktop uncovers.
// The blur group depends only on the captured frame, so the live path renders it once per captured frame at half
// size and every LidEffectFrame afterwards only composites. Everything is in memory; nothing touches the disk.
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreVideo
import Foundation
import Metal
import SlapCore

/// Corners of the tilted desktop in output pixels (y up, origin bottom-left).
struct LidQuad: Equatable {
    var bottomLeft: CGPoint
    var bottomRight: CGPoint
    var topLeft: CGPoint
    var topRight: CGPoint
}

enum LidEffectsGeometry {
    /// Largest tilt the projection accepts (90° is edge-on).
    static let maxTilt: Double = 89

    /// rotateX(tilt) around the bottom edge, then a perspective with the eye `d` in front of the bottom-centre
    /// (CSS `transform: perspective(d) rotateX(t)`, `transform-origin: bottom`): the top edge recedes to height
    /// H·cos t·s and width W·s with s = d / (d + H·sin t). A non-positive or non-finite d is orthographic (s = 1).
    static func projectedQuad(size: CGSize, tiltDegrees: Double, perspective d: Double) -> LidQuad {
        let w = Double(size.width), h = Double(size.height)
        let t = (tiltDegrees.isFinite ? min(max(tiltDegrees, 0), maxTilt) : 0) * Double.pi / 180
        let depth = h * sin(t)
        let s = d.isFinite && d > 0 ? d / (d + depth) : 1
        let top = h * cos(t) * s
        let half = w / 2
        return LidQuad(bottomLeft: CGPoint(x: 0, y: 0),
                       bottomRight: CGPoint(x: w, y: 0),
                       topLeft: CGPoint(x: half - half * s, y: top),
                       topRight: CGPoint(x: half + half * s, y: top))
    }

    /// Eye distance in pixels for an image `pixelWidth` wide covering a screen `pointWidth` points wide
    /// (LidEffectModel.perspectivePoints = 1400 pt).
    static func perspectivePixels(pixelWidth: Double, pointWidth: Double) -> Double {
        let pts = pointWidth.isFinite && pointWidth > 0 ? pointWidth : pixelWidth
        guard pts > 0, pixelWidth.isFinite, pixelWidth > 0 else { return LidEffectModel.perspectivePoints }
        return LidEffectModel.perspectivePoints * pixelWidth / pts
    }
}

final class LidEffectsCompositor: @unchecked Sendable {
    /// One Metal-backed context for the process (CIContext is thread-safe and expensive to create).
    static let shared = LidEffectsCompositor()

    /// Demo #000b: alpha of the top-corner radial spots at their centre.
    static let cornerShadeAlpha: Double = 0xbb / 255.0
    /// Demo #0006: alpha of the top linear band at the very top.
    static let topShadeAlpha: Double = 0x66 / 255.0
    /// Corner spot radius as a fraction of the width.
    static let cornerShadeRadius: Double = 0.55
    /// The top band fades out this far down (fraction of the height).
    static let topShadeExtent: Double = 0.45
    /// The blur group is rendered at this fraction of the frame size (it is low-pass; σ ≥ 10 px at 2940 px).
    static let blurGroupScale: Double = 0.5

    let context: CIContext

    init(context: CIContext? = nil) {
        self.context = context ?? Self.makeContext()
    }

    /// Working space: gamma-encoded extended sRGB, so blending and blur behave like the CSS demo (browsers
    /// composite encoded values; in linear light the #000b shade would look far lighter). Extended range keeps
    /// the P3 capture's colours. Half-float intermediates.
    static func makeContext() -> CIContext {
        var options: [CIContextOption: Any] = [.cacheIntermediates: false, .name: "slapper.lidEffects",
                                               .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue)]
        if let working = CGColorSpace(name: CGColorSpace.extendedSRGB) { options[.workingColorSpace] = working }
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: options)
    }

    // MARK: - Graph

    /// The three masked blur layers stacked over transparent (no opacity yet), sized `targetSize` (the live path
    /// uses half the frame size); `compose` scales it back over the frame. Layers with a non-positive or
    /// non-finite radius are skipped.
    static func blurGroup(of image: CIImage, layers: [LidBlurLayer], targetSize: CGSize? = nil) -> CIImage {
        let source = normalized(image)
        let full = source.extent
        guard full.width > 0, full.height > 0 else { return .empty() }
        let size = targetSize ?? CGSize(width: full.width * blurGroupScale, height: full.height * blurGroupScale)
        let sx = size.width / full.width, sy = size.height / full.height
        let small = (sx == 1 && sy == 1) ? source : source.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        let extent = CGRect(origin: .zero, size: size)
        let clamped = small.clampedToExtent()
        var group = CIImage.empty()
        for layer in layers {
            guard layer.radiusFraction.isFinite, layer.radiusFraction > 0 else { continue }
            let sigma = layer.radiusFraction * Double(full.width) * Double(sx)
            let blurred = clamped.applyingGaussianBlur(sigma: sigma).cropped(to: extent)
            let mask = layerMask(extent: extent, start: layer.maskStart, end: layer.maskEnd)
            group = masked(blurred, by: mask).composited(over: group)
        }
        return group.cropped(to: extent)
    }

    /// The whole frame over an opaque black backdrop, cropped to the sharp image's extent (moved to the origin).
    /// `blurGroup` (from blurGroup(of:…), any size) is scaled over the frame; nil = no blur. `perspective` is the
    /// eye distance in pixels (LidEffectsGeometry.perspectivePixels).
    static func compose(sharp image: CIImage, blurGroup group: CIImage?, frame: LidEffectFrame,
                        perspective: Double) -> CIImage {
        let sharp = normalized(image)
        let extent = sharp.extent
        let black = CIImage(color: .black).cropped(to: extent)
        guard frame.progress.isFinite, frame.progress > 0, extent.width > 0, extent.height > 0 else {
            return sharp.composited(over: black).cropped(to: extent)
        }
        var content = sharp

        if let group, frame.blurOpacity > 0 {
            let g = normalized(group)
            if g.extent.width > 0, g.extent.height > 0 {
                let up = g.transformed(by: CGAffineTransform(scaleX: extent.width / g.extent.width,
                                                             y: extent.height / g.extent.height)).cropped(to: extent)
                content = withOpacity(up, frame.blurOpacity).composited(over: content)
            }
        }
        if frame.shadeOpacity > 0 {
            content = withOpacity(shade(extent: extent), frame.shadeOpacity).composited(over: content)
        }
        if frame.featherFraction > 0 {
            content = masked(content, by: featherMask(extent: extent, fraction: frame.featherFraction))
        }
        content = content.cropped(to: extent)

        if frame.tiltDegrees.isFinite, frame.tiltDegrees > 0.01 {
            let quad = LidEffectsGeometry.projectedQuad(size: extent.size, tiltDegrees: frame.tiltDegrees,
                                                        perspective: perspective)
            let filter = CIFilter.perspectiveTransform()
            filter.inputImage = content
            filter.topLeft = quad.topLeft
            filter.topRight = quad.topRight
            filter.bottomLeft = quad.bottomLeft
            filter.bottomRight = quad.bottomRight
            content = (filter.outputImage ?? .empty()).cropped(to: extent)
        }
        return content.composited(over: black).cropped(to: extent)
    }

    /// Black corner spots over a top band, fully opaque recipe (callers scale it by shadeOpacity).
    static func shade(extent: CGRect) -> CIImage {
        let w = Double(extent.width), h = Double(extent.height)
        func spot(_ center: CGPoint) -> CIImage {
            let g = CIFilter.radialGradient()
            g.center = center
            g.radius0 = 0
            g.radius1 = Float(cornerShadeRadius * w)
            g.color0 = CIColor(red: 0, green: 0, blue: 0, alpha: cornerShadeAlpha)
            g.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: 0)
            return g.outputImage ?? .empty()
        }
        let band = CIFilter.linearGradient()
        band.point0 = CGPoint(x: extent.minX, y: extent.maxY)
        band.point1 = CGPoint(x: extent.minX, y: extent.maxY - topShadeExtent * h)
        band.color0 = CIColor(red: 0, green: 0, blue: 0, alpha: topShadeAlpha)
        band.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: 0)
        let top = band.outputImage ?? .empty()
        let left = spot(CGPoint(x: extent.minX, y: extent.maxY))
        let right = spot(CGPoint(x: extent.maxX, y: extent.maxY))
        return left.composited(over: right).composited(over: top).cropped(to: extent)
    }

    private static let opaqueMask = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
    private static let clearMask = CIColor(red: 0, green: 0, blue: 0, alpha: 0)

    /// Alpha mask over `extent` with stops as fractions from the top: opaque down to `start`, linear to clear at
    /// `end`, clear below (a blur layer's CSS mask `linear-gradient(to bottom, #000 start, transparent end)`).
    static func layerMask(extent: CGRect, start: Double, end: Double) -> CIImage {
        let h = Double(extent.height)
        let a = start.isFinite ? min(max(start, 0), 1) : 0
        var b = end.isFinite ? min(max(end, 0), 1) : 1
        if b <= a { b = a + 1e-3 }                  // a step, not an undefined gradient
        return gradient(extent: extent, from: (extent.maxY - a * h, opaqueMask), to: (extent.maxY - b * h, clearMask))
    }

    /// Feather mask: clear at the top edge, opaque from `fraction` of the height down.
    static func featherMask(extent: CGRect, fraction: Double) -> CIImage {
        let f = fraction.isFinite ? min(max(fraction, 1e-3), 1) : 1e-3
        return gradient(extent: extent, from: (extent.maxY, clearMask),
                        to: (extent.maxY - f * Double(extent.height), opaqueMask))
    }

    /// Vertical CILinearGradient (colours clamp beyond both stops), cropped to `extent`.
    private static func gradient(extent: CGRect, from: (y: Double, color: CIColor),
                                 to: (y: Double, color: CIColor)) -> CIImage {
        let g = CIFilter.linearGradient()
        g.point0 = CGPoint(x: extent.minX, y: from.y)
        g.point1 = CGPoint(x: extent.minX, y: to.y)
        g.color0 = from.color
        g.color1 = to.color
        return (g.outputImage ?? .empty()).cropped(to: extent)
    }

    /// `image` × mask.alpha (over transparent).
    static func masked(_ image: CIImage, by mask: CIImage) -> CIImage {
        let f = CIFilter.blendWithAlphaMask()
        f.inputImage = image
        f.backgroundImage = CIImage.empty()
        f.maskImage = mask
        return (f.outputImage ?? .empty()).cropped(to: image.extent)
    }

    /// `image` with its (premultiplied) alpha scaled by `opacity` (0...1).
    static func withOpacity(_ image: CIImage, _ opacity: Double) -> CIImage {
        guard opacity.isFinite else { return .empty() }
        if opacity >= 1 { return image }
        guard opacity > 0 else { return .empty() }
        let mask = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: opacity)).cropped(to: image.extent)
        return masked(image, by: mask)
    }

    static func normalized(_ image: CIImage) -> CIImage {
        let e = image.extent
        guard e.minX != 0 || e.minY != 0, e.minX.isFinite, e.minY.isFinite else { return image }
        return image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
    }

    // MARK: - Rendering

    /// Renders `image` (origin at 0,0) into `buffer` and waits for the GPU, so the caller may reuse or release
    /// the source right after. `colorSpace` nil = no colour matching.
    func render(_ image: CIImage, to buffer: CVPixelBuffer, colorSpace: CGColorSpace?) throws {
        let destination = CIRenderDestination(pixelBuffer: buffer)
        destination.colorSpace = colorSpace
        destination.alphaMode = .premultiplied
        let rect = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        let task = try context.startTask(toRender: image, from: rect, to: destination, at: .zero)
        _ = try task.waitUntilCompleted()
    }

    /// RGBA8 CGImage of `image`'s extent (preview and tests).
    func makeCGImage(_ image: CIImage, colorSpace: CGColorSpace) -> CGImage? {
        context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: colorSpace)
    }

    // MARK: - Buffers

    /// IOSurface-backed, Metal-compatible BGRA buffer attributes.
    static func bufferAttributes(width: Int, height: Int) -> [CFString: Any] {
        [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
         kCVPixelBufferWidthKey: width,
         kCVPixelBufferHeightKey: height,
         kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
         kCVPixelBufferMetalCompatibilityKey: true]
    }

    static func makePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        guard width > 0, height > 0 else { return nil }
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                         bufferAttributes(width: width, height: height) as CFDictionary, &buffer)
        return status == kCVReturnSuccess ? buffer : nil
    }

    static func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
        guard width > 0, height > 0 else { return nil }
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil,
                                             bufferAttributes(width: width, height: height) as CFDictionary, &pool)
        return status == kCVReturnSuccess ? pool : nil
    }

    /// The colour space a captured buffer was tagged with (ScreenCaptureKit attaches the one requested), else nil.
    static func colorSpace(of buffer: CVPixelBuffer) -> CGColorSpace? {
        guard let attachments = CVBufferCopyAttachments(buffer, .shouldPropagate) else { return nil }
        return CVImageBufferCreateColorSpaceFromAttachments(attachments)?.takeRetainedValue()
    }
}
