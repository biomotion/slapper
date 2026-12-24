// PhaseCSupport.swift — (C-ui) test doubles for the Phase C views: a recorder behind SlapperActions (so pressing a
// button never prompts for Touch ID, the camera, an admin password or Screen Recording, and never opens a window),
// offscreen image rendering (SwiftUI ImageRenderer, no window at all) and pixel statistics.
import AppKit
import ImageIO
import Foundation
import SwiftUI
@testable import Slapper
import SlapCore

@MainActor
final class ActionRecorder {
    var calls: [String] = []
    /// What the fake image chooser returns.
    var chosenImage: URL? = nil
    /// Whether the fake Touch ID check passes (then the phase goes to idle, as the controller would report).
    var disarmSucceeds = true
    /// Applied when setKeepAwake runs (the real model would update the setting after the admin prompt).
    weak var model: SlapperModel?

    init(model: SlapperModel? = nil) { self.model = model }

    var actions: SlapperActions {
        SlapperActions(
            armAntiTheftNow: { [self] in calls.append("armNow") },
            disarmAntiTheft: { [self] in
                calls.append("disarm")
                if disarmSucceeds { model?.live.antiTheft = .idle; model?.live.alarmLevel = 0 }
            },
            requestCameraAccess: { [self] in calls.append("requestCamera") },
            setKeepAwake: { [self] on in
                calls.append("keepAwake(\(on))")
                model?.update { $0.antiTheft.keepAwakeLidClosed = on }
            },
            repairKeepAwake: { [self] in calls.append("repairKeepAwake") },
            testSiren: { [self] in calls.append("testSiren") },
            requestScreenRecording: { [self] in calls.append("requestScreenRecording") },
            recenterMotionCues: { [self] in calls.append("recenter") },
            resetMotionCues: { [self] in
                calls.append("resetMotionCues")
                model?.update { s in
                    let on = s.motionCues.enabled
                    s.motionCues = MotionCuesSettings()
                    s.motionCues.enabled = on
                }
            },
            playLidEffectPreview: { [self] in calls.append("playLidEffectPreview") },
            openPrivacySettings: { [self] pane in calls.append("privacy \(pane.rawValue)") },
            chooseWallpaperImage: { [self] in
                calls.append("chooseImage")
                return chosenImage
            },
            revealIntruderPhotos: { [self] in calls.append("revealIntruderPhotos") })
    }
}

/// Suspends (so the views' MainActor tasks can run) and spins the run loop until `condition` holds.
/// With a harness it also lays the view out again each turn (offscreen windows do not redraw by themselves).
@MainActor
func spin(_ h: RenderHarness? = nil, until condition: () -> Bool, timeout: Double = 2) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if condition() { h?.settle(); return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
        pumpRunLoop()
        h?.settle()
    }
    h?.settle()
    return condition()
}

/// One short turn of the main run loop (SwiftUI updates); synchronous, so it can be called from async tests.
@MainActor
func pumpRunLoop() {
    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
}

/// RGBA8 pixels of a SwiftUI view rendered by ImageRenderer (offscreen; nothing is shown).
struct Pixels {
    let width: Int
    let height: Int
    let data: [UInt8]

    @MainActor
    init?<V: View>(_ view: V, size: CGSize, scale: CGFloat = 1) {
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = scale
        guard let cg = renderer.cgImage else { return nil }
        width = cg.width
        height = cg.height
        var buf = [UInt8](repeating: 0, count: width * height * 4)
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                      bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return true
        }
        guard ok else { return nil }
        data = buf
        Self.save(cg, view: "\(V.self)")
    }

    /// (r, g, b, a) 0…1 at (x, y), y from the top.
    func rgba(_ x: Int, _ y: Int) -> (Double, Double, Double, Double) {
        let i = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
        return (Double(data[i]) / 255, Double(data[i + 1]) / 255, Double(data[i + 2]) / 255, Double(data[i + 3]) / 255)
    }

    func luminance(_ x: Int, _ y: Int) -> Double {
        let (r, g, b, _) = rgba(x, y)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    /// Mean luminance of rows y0..<y1 (fractions of the height).
    func meanLuminance(rows y0: Double, _ y1: Double) -> Double {
        var sum = 0.0, n = 0
        for y in Int(y0 * Double(height))..<max(Int(y0 * Double(height)) + 1, Int(y1 * Double(height))) {
            for x in stride(from: 0, to: width, by: 2) { sum += luminance(x, y); n += 1 }
        }
        return n > 0 ? sum / Double(n) : 0
    }

    /// Mean absolute luminance step between horizontal neighbours in rows y0..<y1 (detail; blur lowers it).
    func detail(rows y0: Double, _ y1: Double) -> Double {
        var sum = 0.0, n = 0
        for y in Int(y0 * Double(height))..<max(Int(y0 * Double(height)) + 1, Int(y1 * Double(height))) {
            for x in 1..<width { sum += abs(luminance(x, y) - luminance(x - 1, y)); n += 1 }
        }
        return n > 0 ? sum / Double(n) : 0
    }

    /// Mean absolute luminance difference to `other` in rows y0..<y1.
    func difference(_ other: Pixels, rows y0: Double, _ y1: Double) -> Double {
        var sum = 0.0, n = 0
        for y in Int(y0 * Double(height))..<max(Int(y0 * Double(height)) + 1, Int(y1 * Double(height))) {
            for x in stride(from: 0, to: width, by: 2) { sum += abs(luminance(x, y) - other.luminance(x, y)); n += 1 }
        }
        return n > 0 ? sum / Double(n) : 0
    }

    @MainActor private static var counter = 0

    /// PNG into $BUI_SNAPSHOT_DIR (when set) for a look at what the checks rendered.
    @MainActor
    private static func save(_ cg: CGImage, view: String) {
        guard let dir = ProcessInfo.processInfo.environment["BUI_SNAPSHOT_DIR"], !dir.isEmpty else { return }
        counter += 1
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let name = view.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.prefix(3).joined(separator: "-")
        try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("render-\(counter)-\(name).png"))
    }
}

/// A small PNG in a temporary folder (custom wallpaper fixture): a blue picture with a red stripe on the left.
enum TempImage {
    static func make(name: String = "wall.png") -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cui-\(getpid())-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        let ctx = CGContext(data: nil, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.85, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 40))
        let image = ctx.makeImage()!
        if let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, image, nil)
            CGImageDestinationFinalize(dest)
        }
        return url
    }
}
