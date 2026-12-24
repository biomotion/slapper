// PhaseCRenderTests.swift — (C-ui) what the preview drawings actually look like, rendered offscreen with SwiftUI's
// ImageRenderer (no window): the lid-effect fold (shade darkens the top, blur removes detail at the top only,
// feather fades the top edge, tilt reveals the dark panel at the top corners), the three styles' thumbnails, the
// Motion Cues sprites' colours and the band preview, and the alarm wallpaper thumbnail (the real generated picture).
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Slapper
import SlapCore
import ImageIO
import SlapSecurity

@Suite("C-ui renders", .serialized)
@MainActor
struct PhaseCRenderTests {
    static let size = CGSize(width: 320, height: 200)

    private func render(_ frame: LidEffectFrame) -> Pixels {
        Pixels(LidEffectRender(frame: frame), size: Self.size)!
    }

    private func only(tilt: Double = 0, feather: Double = 0, blur: Double = 0, shade: Double = 0) -> LidEffectFrame {
        LidEffectFrame(progress: 1, tiltDegrees: tilt, featherFraction: feather, blurOpacity: blur,
                       blurLayers: LidEffectPreviewMath.blurLayers, shadeOpacity: shade)
    }

    @Test("open lid: the pretend desktop as is (no effect)")
    func flat() {
        let flat = render(.hidden)
        #expect(flat.width == 320 && flat.height == 200)
        #expect(flat.detail(rows: 0, 0.5) > 0.002)                      // menu bar, clock, windows
        #expect(flat.meanLuminance(rows: 0, 1) > 0.15)
        // A frame with every effect at 0 looks the same as the open lid.
        let zero = render(only())
        #expect(flat.difference(zero, rows: 0, 1) < 0.01)
    }

    @Test("shade darkens the top more than the bottom")
    func shade() {
        let flat = render(.hidden), shaded = render(only(shade: 1))
        let topDrop = flat.meanLuminance(rows: 0, 0.25) - shaded.meanLuminance(rows: 0, 0.25)
        let bottomDrop = flat.meanLuminance(rows: 0.8, 1) - shaded.meanLuminance(rows: 0.8, 1)
        #expect(topDrop > 0.08, "top darkened by \(topDrop)")
        #expect(topDrop > bottomDrop * 2, "top \(topDrop) vs bottom \(bottomDrop)")
    }

    @Test("blur removes detail at the top, not at the bottom (masked layers)")
    func blur() {
        let flat = render(.hidden), blurred = render(only(blur: 1))
        let topRatio = blurred.detail(rows: 0, 0.3) / flat.detail(rows: 0, 0.3)
        let bottomDiff = flat.difference(blurred, rows: 0.85, 1)
        #expect(topRatio < 0.8, "top detail ratio \(topRatio)")
        #expect(bottomDiff < flat.difference(blurred, rows: 0, 0.3), "bottom changed \(bottomDiff)")
        // Blur opacity 0.5 sits between.
        let half = render(only(blur: 0.5))
        let halfRatio = half.detail(rows: 0, 0.3) / flat.detail(rows: 0, 0.3)
        #expect(halfRatio > topRatio && halfRatio < 1)
    }

    @Test("feather fades the top edge to the dark panel")
    func feather() {
        let flat = render(.hidden), feathered = render(only(feather: 0.22))
        #expect(feathered.meanLuminance(rows: 0, 0.03) < flat.meanLuminance(rows: 0, 0.03) * 0.5)
        #expect(abs(feathered.meanLuminance(rows: 0.5, 1) - flat.meanLuminance(rows: 0.5, 1)) < 0.01)
    }

    @Test("tilt folds the top down: dark panel at the top corners, bottom row unchanged")
    func tilt() {
        let flat = render(.hidden), tilted = render(only(tilt: 72))
        #expect(tilted.meanLuminance(rows: 0, 0.4) < 0.05, "top luminance \(tilted.meanLuminance(rows: 0, 0.4))")
        #expect(tilted.difference(flat, rows: 0.97, 1) < 0.08)
    }

    @Test("each style at full fold differs from the open desktop; Dusk is the darkest, None shows nothing")
    func styles() {
        let flat = render(.hidden)
        var fx = LidEffectsSettings()
        var top: [LidEffectStyle: Double] = [:]
        for style in [LidEffectStyle.drift, .dusk, .mist] {
            fx.style = style
            let p = render(LidEffectPreviewMath.frame(i: 0.5, settings: fx))
            #expect(p.difference(flat, rows: 0, 1) > 0.02, "\(style) looks unchanged")
            top[style] = p.meanLuminance(rows: 0.3, 0.7)
        }
        #expect(top[.dusk]! < top[.drift]! && top[.dusk]! < top[.mist]!, "\(top)")
        fx.style = .none
        #expect(render(LidEffectPreviewMath.frame(i: 1, settings: fx)).difference(flat, rows: 0, 1) < 0.01)
    }

    @Test("the laptop card and the style card render")
    func cards() {
        var fx = LidEffectsSettings()
        fx.style = .dusk
        let laptop = Pixels(LaptopIllustration(frame: LidEffectPreviewMath.frame(i: 0.6, settings: fx), screenWidth: 250),
                            size: CGSize(width: 300, height: 180))!
        #expect(laptop.meanLuminance(rows: 0, 1) > 0.05)
        let card = Pixels(LidEffectStyleCard(style: .mist, settings: fx, selected: true, onSelect: {}),
                          size: CGSize(width: 160, height: 170))!
        #expect(card.detail(rows: 0, 0.5) > 0.001)
    }

    @Test("Motion Cues sprites: warm Lava, cool Ice, golden Beacon with a beam, white Simple")
    func sprites() {
        func center(_ look: MotionCueLook, on bg: Color = .black) -> (Double, Double, Double, Double) {
            let p = Pixels(ZStack { bg; MotionCueSprite(look: look, diameter: 40, heading: 0) }, size: CGSize(width: 120, height: 120))!
            return p.rgba(64, 60)
        }
        let lava = center(.lava), ice = center(.ice), beacon = center(.beacon)
        #expect(lava.0 > lava.2 + 0.3, "lava \(lava)")
        #expect(ice.2 > ice.0, "ice \(ice)")
        #expect(beacon.0 > 0.6 && beacon.1 > 0.4 && beacon.0 > beacon.2, "beacon \(beacon)")
        let simple = center(.simple)
        #expect(simple.0 > 0.9 && simple.1 > 0.9 && simple.2 > 0.9, "simple on black \(simple)")
        let simpleOnWhite = center(.simple, on: .white)
        #expect(simpleOnWhite.0 < 0.1, "simple inverts white \(simpleOnWhite)")
        // Beacon's beam reaches past the lens along the heading (0 = right), not the other way.
        let b = Pixels(ZStack { Color.black; MotionCueSprite(look: .beacon, diameter: 40, heading: 0) }, size: CGSize(width: 160, height: 160))!
        #expect(b.luminance(80 + 36, 80) > b.luminance(80 - 36, 80) + 0.05)
    }

    @Test("band preview: dots appear inside both bands and get fainter with visibility")
    func bandPreview() {
        var m = MotionCuesSettings()
        m.size = 64
        m.visibility = 1
        let full = Pixels(MotionCueBandPreview(settings: m), size: CGSize(width: 480, height: 170))!
        m.visibility = 0
        let none = Pixels(MotionCueBandPreview(settings: m), size: CGSize(width: 480, height: 170))!
        // Only the bands change; the middle of the screen is the same picture.
        let leftFull = (0..<170).map { full.luminance(18, $0) }.reduce(0, +)
        let leftNone = (0..<170).map { none.luminance(18, $0) }.reduce(0, +)
        #expect(abs(leftFull - leftNone) > 1, "left band \(leftFull) vs \(leftNone)")
        var mid = 0.0
        for y in 0..<170 { mid += abs(full.luminance(240, y) - none.luminance(240, y)) }
        #expect(mid < 0.5)
    }

    @Test("the default thumbnail is the real alarm wallpaper (alarmPreviewPNG), not a separate sketch; custom thumbnails render")
    func wallpaper() throws {
        let sketch = Pixels(AlarmWallpaperSketch(), size: CGSize(width: 320, height: 200))!
        let (r, g, b, _) = sketch.rgba(160, 20)
        #expect(r > g && r > b, "dark red background \(r) \(g) \(b)")
        #expect(sketch.detail(rows: 0.3, 0.8) > 0.005)
        // The same pixels as WallpaperSwapper's drawing at that size (drawn 1:1).
        let data = try WallpaperSwapper.alarmPreviewPNG(width: 320, height: 200)
        let decoded = try #require(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let real = Pixels(Image(decoded, scale: 1, label: Text(verbatim: "")), size: CGSize(width: 320, height: 200))!
        #expect(sketch.difference(real, rows: 0, 1) < 0.02, "\(sketch.difference(real, rows: 0, 1))")
        #expect(ThumbnailCache.shared.alarmPreview().map { ($0.width, $0.height) }.map { $0 == (320, 200) } == true)
        let url = TempImage.make()
        let thumb = Pixels(WallpaperThumbnail(choice: .custom(url)), size: CGSize(width: 160, height: 100))!
        let c = thumb.rgba(80, 50)
        #expect(c.2 > 0.6 && c.1 > 0.3, "custom image \(c)")
    }
}
