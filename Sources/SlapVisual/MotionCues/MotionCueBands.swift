// MotionCueBands.swift — band geometry (pure) and the CALayer sprites inside one band window.
// Coordinates are screen-local AppKit points (origin bottom-left), like OverlayWindowController's `frame`.
import AppKit
import QuartzCore
import SlapCore

/// Where a band window sits and where each dot is drawn, for one display size, spread and sprite canvas.
struct MotionCueBandGeometry: Equatable {
    var screenSize: CGSize
    var layout: MotionCueBandLayout
    /// Sprite canvas side in points (dot plus glow / beam).
    var canvas: CGFloat

    /// Screen-local frame of a band window: from the screen edge to the band's inner edge plus half a sprite,
    /// full height (sprites near the top and bottom fade out instead of being cut), at most half the screen.
    func bandFrame(_ side: MotionCueSide) -> CGRect {
        let w = screenSize.width
        let width = min(w / 2, (CGFloat(layout.inner) * w + canvas / 2 + 2).rounded(.up))
        let x = side == .left ? 0 : w - width
        return CGRect(x: x, y: 0, width: width, height: screenSize.height)
    }

    /// Screen-local centre of a dot.
    func screenPoint(_ dot: MotionCueDot) -> CGPoint {
        let fromEdge = CGFloat(layout.edge + dot.x * layout.width) * screenSize.width
        let fromTop = CGFloat(layout.top + dot.y * layout.height) * screenSize.height
        let x = dot.side == .left ? fromEdge : screenSize.width - fromEdge
        return CGPoint(x: x, y: screenSize.height - fromTop)
    }

    /// Centre in the band window's own coordinates.
    func localPoint(_ dot: MotionCueDot) -> CGPoint {
        let p = screenPoint(dot)
        let origin = bandFrame(dot.side).origin
        return CGPoint(x: p.x - origin.x, y: p.y - origin.y)
    }

    /// Fractions of the screen used for the Simple look's backdrop lookup: from the dot's edge and from the top.
    func backdropPoint(_ dot: MotionCueDot) -> (fromEdge: Double, fromTop: Double) {
        (layout.edge + dot.x * layout.width, layout.top + dot.y * layout.height)
    }
}

/// Pre-rendered sprites for one look, size and backing scale.
struct MotionCueSpriteSet {
    var look: MotionCueLook
    var diameter: Double
    var scale: Double
    var standard: CGImage?
    /// Simple only: the black dot.
    var dark: CGImage?
    /// Canvas side in points.
    var canvas: CGFloat

    init(look: MotionCueLook, diameter: Double, scale: Double) {
        self.look = look
        self.diameter = diameter
        self.scale = scale
        standard = MotionCueSpriteArt.render(look: look, diameter: diameter, scale: scale)
        dark = look == .simple ? MotionCueSpriteArt.render(look: look, variant: .dark, diameter: diameter, scale: scale) : nil
        canvas = CGFloat(MotionCueSpriteArt.canvasPoints(look: look, diameter: diameter, scale: scale) ?? diameter)
    }

    func image(_ variant: MotionCueSpriteVariant) -> CGImage? {
        variant == .dark ? (dark ?? standard) : standard
    }
}

/// The sprite layers of one band, inside the band window's content layer. Updates run inside a CATransaction
/// with actions disabled (the caller's), so nothing animates implicitly.
@MainActor
final class MotionCueBandRenderer {
    let side: MotionCueSide
    let container = CALayer()
    private(set) var dotLayers: [CALayer] = []
    /// Simple: the black/white choice per dot (hysteresis needs the previous one).
    private(set) var variants: [MotionCueSpriteVariant] = []
    /// Image currently set on each layer (avoids re-setting identical contents every refresh).
    private var images: [CGImage?] = []

    static let disabledActions: [String: any CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "opacity": NSNull(), "contents": NSNull(),
        "transform": NSNull(), "hidden": NSNull(), "contentsScale": NSNull(), "frame": NSNull(),
        "sublayers": NSNull(), "onOrderIn": NSNull(), "onOrderOut": NSNull(),
    ]

    init(side: MotionCueSide, in parent: CALayer) {
        self.side = side
        container.actions = Self.disabledActions
        container.frame = parent.bounds
        container.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        parent.addSublayer(container)
    }

    /// Draws this side's dots. `dim` multiplies every opacity (Reduce Motion); `rotation` is the layer angle
    /// (Beacon) or nil; `backdrop` (Simple) picks black or white per dot.
    func update(dots: [MotionCueDot], geometry: MotionCueBandGeometry, sprites: MotionCueSpriteSet,
                dim: Double, rotation: CGFloat?, backdrop: MotionCueBackdrop?) {
        resize(to: dots.count, sprites: sprites)
        let transform = rotation.map { CATransform3DMakeRotation($0, 0, 0, 1) } ?? CATransform3DIdentity
        let size = CGSize(width: sprites.canvas, height: sprites.canvas)
        for (i, dot) in dots.enumerated() {
            let layer = dotLayers[i]
            var variant = MotionCueSpriteVariant.standard
            if sprites.look == .simple, let backdrop {
                let at = geometry.backdropPoint(dot)
                variant = MotionCueBackdrop.variant(previous: variants[i],
                                                    luminance: backdrop.luminance(side: side, fromEdge: at.fromEdge,
                                                                                  fromTop: at.fromTop))
            }
            variants[i] = variant
            let image = sprites.image(variant)
            if images[i] !== image {
                layer.contents = image
                images[i] = image
            }
            if layer.bounds.size != size { layer.bounds = CGRect(origin: .zero, size: size) }
            if layer.contentsScale != CGFloat(sprites.scale) { layer.contentsScale = CGFloat(sprites.scale) }
            layer.position = geometry.localPoint(dot)
            let opacity = Float(min(1, max(0, (dot.opacity.isFinite ? dot.opacity : 0) * dim)))
            layer.opacity = opacity
            layer.isHidden = opacity < 0.004
            if !CATransform3DEqualToTransform(layer.transform, transform) { layer.transform = transform }
        }
    }

    func remove() {
        container.removeFromSuperlayer()
        dotLayers.removeAll()
        variants.removeAll()
        images.removeAll()
    }

    private func resize(to count: Int, sprites: MotionCueSpriteSet) {
        while dotLayers.count > count {
            dotLayers.removeLast().removeFromSuperlayer()
            variants.removeLast()
            images.removeLast()
        }
        while dotLayers.count < count {
            let layer = CALayer()
            layer.actions = Self.disabledActions
            layer.contentsGravity = .resize
            layer.opacity = 0
            layer.isHidden = true
            container.addSublayer(layer)
            dotLayers.append(layer)
            variants.append(.standard)
            images.append(nil)
        }
    }
}
