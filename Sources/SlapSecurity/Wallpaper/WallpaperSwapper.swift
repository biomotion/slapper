// WallpaperSwapper.swift — Anti-Theft armed wallpaper.
//
// The lock screen shows the desktop picture, so arming sets NSWorkspace.setDesktopImageURL on EVERY screen
// (SlapMac 1.4.4 fixed "not reverting on second and third displays") after journaling each screen's original
// URL + options; disarm restores each screen by its display UUID. Screens added while armed get the alarm image
// too (and are journaled); screens that disappeared are restored when they come back or at the next launch.
// The generated image is our own design ("ALARM ACTIVE / 請勿移動", Slapper colours), rendered once per screen
// size into Application Support; a user image (AntiTheftSettings.customWallpaperPath) replaces it.
// SLAPPER_SAFE_MODE=1 (or SLAPPER_MUTE=1) makes swap/restore logged no-ops.
//
// Rules that keep the user's real wallpaper safe:
//   - a screen is changed only after its original is in the journal (a failed journal write aborts the swap);
//   - an existing record is never replaced by a picture that is ours (the alarm image, or any generated
//     slapper-alarm-wallpaper-*.png), so a re-swap after a crash keeps the true original;
//   - a screen whose current picture is not a file that can be put back later (not a readable file URL) is left
//     unchanged instead of being swapped;
//   - restore skips (and forgets) a screen whose picture is no longer the alarm image we applied: the user chose a
//     new wallpaper since, which must not be reverted;
//   - an original whose file disappeared while armed (a rotating-wallpaper app, Downloads cleaned up) is replaced by
//     the system default picture, never left as the alarm image (`onOriginalMissing` tells the app);
//   - a record is removed from the journal only after its restore succeeded; records of disconnected screens stay
//     for later.
// All NSWorkspace / NSScreen access goes through `DesktopPictureBackend`, so tests run against a fake.
import AppKit
import ColorSync
import CoreText
import Foundation
import ImageIO

public enum WallpaperSwapError: Error, Equatable {
    case screenNotFound(String)
    case renderFailed
}

@MainActor
public final class WallpaperSwapper {
    /// Generated alarm pictures are named slapper-alarm-wallpaper-v<version>-<w>x<h>.png.
    public static let alarmImagePrefix = "slapper-alarm-wallpaper-"
    static let alarmImageVersion = 1
    /// Options for the alarm picture: fill the screen (scale proportionally, clip), black behind.
    static let alarmScaling = Int(NSImageScaling.scaleProportionallyUpOrDown.rawValue)

    public let journalURL: URL
    /// Decision lines (the controller points this at the app log).
    public var log: ((String) -> Void)?
    /// A screen's original picture was gone at restore: the system default picture (nil: none found, the record is
    /// kept) was set instead. The app shows a notice so the user can pick their wallpaper again.
    public var onOriginalMissing: ((_ screenID: String, _ fallback: URL?) -> Void)?

    let backend: DesktopPictureBackend
    private let disabledReason: String?
    private let center: NotificationCenter
    private let notificationQueue: OperationQueue?
    private var provider: ((CGSize) throws -> URL)?
    private var screenObserver: NSObjectProtocol?

    public convenience init(journalURL: URL) {
        self.init(journalURL: journalURL, backend: WorkspaceDesktopBackend(), disabledReason: SystemChangePolicy.disabledReason,
                  notificationCenter: .default, notificationQueue: .main)
    }

    init(journalURL: URL, backend: DesktopPictureBackend, disabledReason: String?, notificationCenter: NotificationCenter,
         notificationQueue: OperationQueue?) {
        self.journalURL = journalURL
        self.backend = backend
        self.disabledReason = disabledReason
        center = notificationCenter
        self.notificationQueue = notificationQueue
    }

    /// Journals originals, then applies `image` to every screen. Returns the records written.
    @discardableResult
    public func swapAll(to image: URL) throws -> [WallpaperRecord] {
        try swapAll(imageFor: { _ in image })
    }

    /// Like swapAll(to:) with a picture per screen pixel size (the generated alarm image); also used for screens
    /// connected while swapped. Throws if the journal cannot be written (nothing is changed then) or if no screen
    /// could be swapped.
    @discardableResult
    public func swapAll(imageFor: @escaping (CGSize) throws -> URL) throws -> [WallpaperRecord] {
        let screens = backend.screens()
        if let disabledReason {
            emit("wallpaper swap: no-op (\(disabledReason)), \(screens.count) screen(s)")
            return []
        }
        provider = imageFor
        observeScreens(true)
        return try swap(screens, provider: imageFor)
    }

    /// Restores every journaled screen that exists; returns screen IDs that could not be restored (kept in the
    /// journal for later).
    @discardableResult
    public func restoreAll() -> [String] {
        provider = nil
        let pending = restorePending()
        observeScreens(!pending.isEmpty)
        return pending
    }

    /// Swapped in this session (until restoreAll).
    public var isSwapped: Bool { provider != nil }

    /// Screens with a journaled original (swapped now, or waiting to be restored).
    public var pendingScreenIDs: [String] {
        RestoreJournalStore.load(from: journalURL)?.wallpapers.map(\.screenID) ?? []
    }

    /// Renders the alarm wallpaper for `pixelSize` into `directory` (cached by size) and returns its URL.
    public static func alarmImage(pixelSize: CGSize, in directory: URL) throws -> URL {
        let (w, h) = clampedPixelSize(pixelSize)
        let url = directory.appendingPathComponent("\(alarmImagePrefix)v\(alarmImageVersion)-\(w)x\(h).png")
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber, size.intValue > 0 {
            return url
        }
        let data = try AlarmWallpaperArt.png(width: w, height: h)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
    }

    /// The generated alarm picture as PNG data at `width` × `height` px, for the settings thumbnail: the very same
    /// drawing as the real wallpaper (AlarmWallpaperArt), only smaller. Nothing is written to disk.
    public static func alarmPreviewPNG(width: Int, height: Int) throws -> Data {
        try AlarmWallpaperArt.png(width: width, height: height)
    }

    /// True for a generated alarm picture (any size, any folder).
    public static func isGeneratedAlarmImage(_ url: URL) -> Bool {
        url.lastPathComponent.hasPrefix(alarmImagePrefix)
    }

    // MARK: - Internal

    /// Sizes outside 320...8192 px per side are clamped; a zero size means the 13" Air panel.
    static func clampedPixelSize(_ size: CGSize) -> (Int, Int) {
        func side(_ v: CGFloat, _ fallback: Int) -> Int {
            guard v.isFinite, v >= 1 else { return fallback }
            return min(max(Int(v.rounded()), 320), 8192)
        }
        return (side(size.width, 2560), side(size.height, 1664))
    }

    func screensDidChange() {
        if let provider {
            let journaled = Set(pendingScreenIDs)
            let added = backend.screens().filter { !journaled.contains($0.id) }
            guard !added.isEmpty else { return }
            emit("wallpaper: \(added.count) screen(s) connected while armed")
            do { _ = try swap(added, provider: provider) } catch { emit("wallpaper swap of new screens failed: \(error)") }
        } else {
            let pending = restorePending()
            observeScreens(!pending.isEmpty)
        }
    }

    private struct JournalWriteFailed: Error { let underlying: Error }

    private func swap(_ screens: [DesktopScreen], provider: (CGSize) throws -> URL) throws -> [WallpaperRecord] {
        var written: [WallpaperRecord] = []
        var firstError: Error?
        for screen in screens {
            do {
                if let record = try swap(screen, provider: provider) { written.append(record) }
            } catch let failure as JournalWriteFailed {
                emit("wallpaper swap aborted: journal write failed (\(failure.underlying))")
                throw failure.underlying
            } catch {
                emit("screen \(screen.id): alarm wallpaper not set (\(error))")
                if firstError == nil { firstError = error }
            }
        }
        if written.isEmpty, let firstError { throw firstError }
        return written
    }

    /// Journal first, then set. Returns the record now journaled for the screen, nil if the screen was left alone.
    private func swap(_ screen: DesktopScreen, provider: (CGSize) throws -> URL) throws -> WallpaperRecord? {
        let target = try provider(screen.pixelSize)
        let existing = RestoreJournalStore.load(from: journalURL)?.wallpapers.first { $0.screenID == screen.id }
        let current = backend.picture(for: screen.id)
        var record: WallpaperRecord
        if let current, !isOurs(current.url, target: target, existing: existing) {
            // What the screen shows now is the user's picture: that is the original (also over an outdated record).
            guard backend.canRestore(current.url) else {
                emit("screen \(screen.id): original picture is not a file Slapper could put back (\(Self.brief(current.url))); left unchanged")
                return nil
            }
            record = WallpaperRecord(screenID: screen.id, imageURL: current.url, scaling: current.scaling,
                                     allowClipping: current.allowClipping, fillColorRGBA: current.fillColorRGBA)
        } else if let existing {
            record = existing                                        // keep the true original
        } else {
            emit("screen \(screen.id): original picture unknown (\(current == nil ? "unreadable" : "already the alarm image")); left unchanged")
            return nil
        }
        record.appliedURL = target
        do {
            try RestoreJournalStore.update(at: journalURL) { journal in
                journal.wallpapers.removeAll { $0.screenID == screen.id }
                journal.wallpapers.append(record)
            }
        } catch {
            throw JournalWriteFailed(underlying: error)
        }
        do {
            try backend.setPicture(DesktopPicture(url: target, scaling: Self.alarmScaling, allowClipping: true,
                                                  fillColorRGBA: [0, 0, 0, 1]), for: screen.id)
        } catch {
            // Nothing changed on this screen: put its journal entry back as it was.
            _ = try? RestoreJournalStore.update(at: journalURL) { journal in
                journal.wallpapers.removeAll { $0.screenID == screen.id }
                if let existing { journal.wallpapers.append(existing) }
            }
            throw error
        }
        emit("screen \(screen.id): alarm wallpaper set (original journaled)")
        return record
    }

    private func restorePending() -> [String] {
        guard let journal = RestoreJournalStore.load(from: journalURL), !journal.wallpapers.isEmpty else { return [] }
        let ids = journal.wallpapers.map(\.screenID)
        if let disabledReason {
            emit("wallpaper restore: no-op (\(disabledReason)), \(ids.count) record(s) kept")
            return ids
        }
        let connected = Set(backend.screens().map(\.id))
        var kept: [String] = []
        var finished: Set<String> = []
        for record in journal.wallpapers {
            guard connected.contains(record.screenID) else {
                kept.append(record.screenID)
                emit("screen \(record.screenID): not connected; original kept in the journal")
                continue
            }
            if let applied = record.appliedURL, let current = backend.picture(for: record.screenID),
               !Self.same(current.url, applied) {
                finished.insert(record.screenID)
                emit("screen \(record.screenID): picture changed since the swap; left as is")
                continue
            }
            if !backend.canRestore(record.imageURL) {
                // Never leave the alarm picture up: the system default picture instead, and the app tells the user.
                guard let fallback = backend.fallbackPicture() else {
                    kept.append(record.screenID)
                    emit("screen \(record.screenID): original picture missing (\(Self.brief(record.imageURL))) and no system default picture; kept in the journal")
                    onOriginalMissing?(record.screenID, nil)
                    continue
                }
                do {
                    try backend.setPicture(DesktopPicture(url: fallback, scaling: Self.alarmScaling, allowClipping: true,
                                                          fillColorRGBA: nil), for: record.screenID)
                    finished.insert(record.screenID)
                    emit("screen \(record.screenID): original picture missing (\(Self.brief(record.imageURL))); the system default picture \(fallback.lastPathComponent) was set instead")
                    onOriginalMissing?(record.screenID, fallback)
                } catch {
                    kept.append(record.screenID)
                    emit("screen \(record.screenID): original picture missing; setting the system default picture failed (\(error)); kept in the journal")
                }
                continue
            }
            do {
                try backend.setPicture(DesktopPicture(record: record), for: record.screenID)
                finished.insert(record.screenID)
                emit("screen \(record.screenID): original wallpaper restored")
            } catch {
                kept.append(record.screenID)
                emit("screen \(record.screenID): restore failed (\(error)); kept in the journal")
            }
        }
        if !finished.isEmpty {
            do {
                try RestoreJournalStore.update(at: journalURL) { $0.wallpapers.removeAll { finished.contains($0.screenID) } }
            } catch {
                emit("wallpaper journal update failed: \(error)")
            }
        }
        return kept
    }

    private func isOurs(_ url: URL, target: URL, existing: WallpaperRecord?) -> Bool {
        Self.same(url, target) || existing?.appliedURL.map { Self.same(url, $0) } == true || Self.isGeneratedAlarmImage(url)
    }

    /// File name only for file URLs (the log never needs the user's folders), the URL otherwise.
    static func brief(_ url: URL) -> String {
        url.isFileURL ? url.lastPathComponent : url.absoluteString
    }

    static func same(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func observeScreens(_ on: Bool) {
        if on, screenObserver == nil {
            screenObserver = center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                                queue: notificationQueue) { [weak self] _ in
                MainActor.assumeIsolated { self?.screensDidChange() }
            }
        } else if !on, let screenObserver {
            center.removeObserver(screenObserver)
            self.screenObserver = nil
        }
    }

    private func emit(_ line: String) { log?(line) }
}

// MARK: - Desktop backend

struct DesktopScreen: Equatable {
    /// Display UUID (OverlayScreens.identifier format).
    var id: String
    var pixelSize: CGSize
}

struct DesktopPicture: Equatable {
    var url: URL
    var scaling: Int?
    var allowClipping: Bool?
    var fillColorRGBA: [Double]?

    init(url: URL, scaling: Int?, allowClipping: Bool?, fillColorRGBA: [Double]?) {
        self.url = url; self.scaling = scaling; self.allowClipping = allowClipping; self.fillColorRGBA = fillColorRGBA
    }

    init(record: WallpaperRecord) {
        self.init(url: record.imageURL, scaling: record.scaling, allowClipping: record.allowClipping,
                  fillColorRGBA: record.fillColorRGBA)
    }
}

/// The NSWorkspace / NSScreen calls WallpaperSwapper makes.
@MainActor
protocol DesktopPictureBackend: AnyObject {
    func screens() -> [DesktopScreen]
    func picture(for screenID: String) -> DesktopPicture?
    func setPicture(_ picture: DesktopPicture, for screenID: String) throws
    /// `url` can be set again later (a readable file).
    func canRestore(_ url: URL) -> Bool
    /// The picture set when an original is gone (the system default desktop), nil if there is none.
    func fallbackPicture() -> URL?
}

/// The system default desktop pictures, first readable one wins.
let systemDefaultDesktopPictures = ["/System/Library/CoreServices/DefaultDesktop.heic",
                                    "/System/Library/CoreServices/DefaultBackground.jpg"]

extension DesktopPictureBackend {
    func canRestore(_ url: URL) -> Bool {
        url.isFileURL && FileManager.default.isReadableFile(atPath: url.path)
    }

    func fallbackPicture() -> URL? {
        systemDefaultDesktopPictures.first { FileManager.default.isReadableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }
}

@MainActor
final class WorkspaceDesktopBackend: DesktopPictureBackend {
    func screens() -> [DesktopScreen] {
        NSScreen.screens.map { screen in
            DesktopScreen(id: Self.identifier(of: screen),
                          pixelSize: CGSize(width: screen.frame.width * screen.backingScaleFactor,
                                            height: screen.frame.height * screen.backingScaleFactor))
        }
    }

    func picture(for screenID: String) -> DesktopPicture? {
        guard let screen = screen(screenID), let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return nil }
        let options = NSWorkspace.shared.desktopImageOptions(for: screen) ?? [:]
        return DesktopPicture(url: url,
                              scaling: (options[.imageScaling] as? NSNumber)?.intValue,
                              allowClipping: (options[.allowClipping] as? NSNumber)?.boolValue,
                              fillColorRGBA: Self.rgba(options[.fillColor] as? NSColor))
    }

    func setPicture(_ picture: DesktopPicture, for screenID: String) throws {
        guard let screen = screen(screenID) else { throw WallpaperSwapError.screenNotFound(screenID) }
        var options: [NSWorkspace.DesktopImageOptionKey: Any] = [:]
        if let scaling = picture.scaling { options[.imageScaling] = NSNumber(value: scaling) }
        if let clip = picture.allowClipping { options[.allowClipping] = NSNumber(value: clip) }
        if let c = picture.fillColorRGBA, c.count == 4 {
            options[.fillColor] = NSColor(srgbRed: c[0], green: c[1], blue: c[2], alpha: c[3])
        }
        try NSWorkspace.shared.setDesktopImageURL(picture.url, for: screen, options: options)
    }

    private func screen(_ id: String) -> NSScreen? {
        NSScreen.screens.first { Self.identifier(of: $0) == id }
    }

    /// Same format as SlapVisual's OverlayScreens.identifier: display UUID, else "display-<id>".
    static func identifier(of screen: NSScreen) -> String {
        guard let number = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else {
            return "display-unknown"
        }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue(),
              let string = CFUUIDCreateString(nil, uuid) else { return "display-\(number)" }
        return string as String
    }

    private static func rgba(_ color: NSColor?) -> [Double]? {
        guard let c = color?.usingColorSpace(.sRGB) else { return nil }
        return [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent), Double(c.alphaComponent)]
    }
}

// MARK: - The generated alarm picture

/// Our own design: deep crimson field, amber hazard bands, a padlock with pulse rings, "ALARM ACTIVE" and
/// "請勿移動". Content sits in the middle band so the lock-screen clock (top) and login field (bottom) stay clear.
enum AlarmWallpaperArt {
    static func png(width: Int, height: Int) throws -> Data {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw WallpaperSwapError.renderFailed
        }
        draw(in: ctx, width: CGFloat(width), height: CGFloat(height), space: space)
        guard let image = ctx.makeImage() else { throw WallpaperSwapError.renderFailed }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
            throw WallpaperSwapError.renderFailed
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw WallpaperSwapError.renderFailed }
        return data as Data
    }

    static let crimson = (r: 0.47, g: 0.05, b: 0.09)
    static let night = (r: 0.07, g: 0.02, b: 0.03)
    static let amber = (r: 1.0, g: 0.69, b: 0.12)
    static let ivory = (r: 0.98, g: 0.96, b: 0.93)

    static func draw(in ctx: CGContext, width w: CGFloat, height h: CGFloat, space: CGColorSpace) {
        let u = min(w, h)
        let center = CGPoint(x: w / 2, y: h * 0.52)
        // Background: radial crimson → night.
        if let gradient = CGGradient(colorsSpace: space,
                                     colors: [color(crimson), color(night)] as CFArray, locations: [0, 1]) {
            ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center,
                                   endRadius: hypot(w, h) * 0.6, options: [.drawsAfterEndLocation])
        }
        // Hazard bands.
        let band = max(8, (u * 0.045).rounded())
        hazardBand(ctx, CGRect(x: 0, y: h - band, width: w, height: band))
        hazardBand(ctx, CGRect(x: 0, y: 0, width: w, height: band))
        // Padlock with pulse rings.
        let iconCenter = CGPoint(x: w / 2, y: h * 0.56)
        for (i, alpha) in [0.55, 0.32, 0.16].enumerated() {
            ctx.setStrokeColor(color(amber, alpha: alpha))
            ctx.setLineWidth(max(2, u * 0.006))
            let r = u * (0.085 + 0.035 * CGFloat(i))
            ctx.strokeEllipse(in: CGRect(x: iconCenter.x - r, y: iconCenter.y - r, width: 2 * r, height: 2 * r))
        }
        padlock(ctx, center: iconCenter, size: u * 0.11)
        // Text.
        let maxWidth = w * 0.86
        text(ctx, "ALARM ACTIVE", font: NSFont.systemFont(ofSize: u * 0.095, weight: .black) as CTFont, color: color(ivory),
             centerX: w / 2, baseline: h * 0.375, maxWidth: maxWidth, kern: u * 0.006)
        text(ctx, "請勿移動", font: cjkFont(size: u * 0.07), color: color(amber),
             centerX: w / 2, baseline: h * 0.29, maxWidth: maxWidth, kern: u * 0.012)
        text(ctx, "防盜警報已啟動 · 移動或觸碰這台 Mac 會觸發警笛", font: cjkFont(size: u * 0.024),
             color: color(ivory, alpha: 0.85), centerX: w / 2, baseline: h * 0.24, maxWidth: maxWidth, kern: 0)
        text(ctx, "SLAPPER · ANTI-THEFT", font: NSFont.systemFont(ofSize: u * 0.016, weight: .semibold) as CTFont,
             color: color(ivory, alpha: 0.55), centerX: w / 2, baseline: h - band - u * 0.04, maxWidth: maxWidth,
             kern: u * 0.004)
    }

    private static func hazardBand(_ ctx: CGContext, _ rect: CGRect) {
        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.setFillColor(color(amber))
        ctx.fill(rect)
        ctx.setFillColor(color(night))
        let stripe = rect.height
        var x = rect.minX - 2 * stripe
        while x < rect.maxX + stripe {
            ctx.beginPath()
            ctx.move(to: CGPoint(x: x, y: rect.minY))
            ctx.addLine(to: CGPoint(x: x + stripe, y: rect.minY))
            ctx.addLine(to: CGPoint(x: x + 2 * stripe, y: rect.maxY))
            ctx.addLine(to: CGPoint(x: x + stripe, y: rect.maxY))
            ctx.closePath()
            ctx.fillPath()
            x += 2 * stripe
        }
        ctx.restoreGState()
    }

    private static func padlock(_ ctx: CGContext, center c: CGPoint, size s: CGFloat) {
        let bodyW = s, bodyH = s * 0.78
        let body = CGRect(x: c.x - bodyW / 2, y: c.y - bodyH * 0.75, width: bodyW, height: bodyH)
        // Shackle.
        ctx.setStrokeColor(color(ivory))
        ctx.setLineWidth(s * 0.14)
        ctx.setLineCap(.butt)
        let r = s * 0.3
        ctx.beginPath()
        ctx.move(to: CGPoint(x: c.x - r, y: body.maxY - s * 0.02))
        ctx.addLine(to: CGPoint(x: c.x - r, y: body.maxY + s * 0.12))
        ctx.addArc(center: CGPoint(x: c.x, y: body.maxY + s * 0.12), radius: r, startAngle: .pi, endAngle: 0, clockwise: true)
        ctx.addLine(to: CGPoint(x: c.x + r, y: body.maxY - s * 0.02))
        ctx.strokePath()
        // Body.
        ctx.setFillColor(color(ivory))
        ctx.addPath(CGPath(roundedRect: body, cornerWidth: s * 0.12, cornerHeight: s * 0.12, transform: nil))
        ctx.fillPath()
        // Keyhole.
        ctx.setFillColor(color(crimson))
        let k = s * 0.11
        let keyCenter = CGPoint(x: c.x, y: body.midY + s * 0.06)
        ctx.fillEllipse(in: CGRect(x: keyCenter.x - k, y: keyCenter.y - k, width: 2 * k, height: 2 * k))
        ctx.fill(CGRect(x: keyCenter.x - k * 0.45, y: body.minY + s * 0.14, width: k * 0.9, height: keyCenter.y - body.minY - s * 0.14))
    }

    private static func cjkFont(size: CGFloat) -> CTFont {
        CTFontCreateUIFontForLanguage(.emphasizedSystem, size, "zh-Hant" as CFString)
            ?? CTFontCreateWithName("PingFangTC-Semibold" as CFString, size, nil)
    }

    /// One centred line, shrunk to `maxWidth` if needed.
    private static func text(_ ctx: CGContext, _ string: String, font: CTFont, color: CGColor, centerX: CGFloat,
                             baseline: CGFloat, maxWidth: CGFloat, kern: CGFloat) {
        func line(_ f: CTFont, _ k: CGFloat) -> CTLine {
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): f,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
                NSAttributedString.Key(kCTKernAttributeName as String): k,
            ]
            return CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
        }
        var l = line(font, kern)
        var width = CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil))
        if width > maxWidth, width > 0 {
            let scale = maxWidth / width
            l = line(CTFontCreateCopyWithAttributes(font, CTFontGetSize(font) * scale, nil, nil), kern * scale)
            width = CGFloat(CTLineGetTypographicBounds(l, nil, nil, nil))
        }
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: centerX - width / 2, y: baseline)
        CTLineDraw(l, ctx)
        ctx.restoreGState()
    }

    private static func color(_ c: (r: Double, g: Double, b: Double), alpha: Double = 1) -> CGColor {
        CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: alpha)
    }
}
