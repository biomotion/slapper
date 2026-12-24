// WallpaperSwapperTests.swift — per-screen swap/restore against a fake desktop (no NSWorkspace call, no real
// wallpaper change) and the generated alarm picture rendered offscreen into a temporary folder.
import AppKit
import Foundation
import ImageIO
import Testing
@testable import SlapSecurity

@MainActor
private final class SwapRig {
    let folder = RuntimeTempFolder("SlapSecurityWallpaper")
    let center = NotificationCenter()
    let desktop: FakeDesktopBackend
    let swapper: WallpaperSwapper
    let journalURL: URL
    let alarm: URL
    var lines: [String] = []
    var originals: [String: URL] = [:]

    init(screens: [DesktopScreen] = [fakeScreenA, fakeScreenB], disabledReason: String? = nil) {
        journalURL = folder.path("Slapper/restore-journal.json")
        desktop = FakeDesktopBackend(screens: screens)
        swapper = WallpaperSwapper(journalURL: journalURL, backend: desktop, disabledReason: disabledReason,
                                   notificationCenter: center, notificationQueue: nil)
        alarm = folder.file("AlarmWallpaper/slapper-alarm-wallpaper-v1-640x400.png")
        for s in screens { setOriginal(s.id) }
        swapper.log = { [unowned self] in self.lines.append($0) }
    }

    @discardableResult
    func setOriginal(_ id: String, name: String? = nil) -> URL {
        let u = folder.file("Pictures/\(name ?? "orig-\(id.prefix(4))").heic")
        originals[id] = u
        desktop.pictures[id] = DesktopPicture(url: u, scaling: 2, allowClipping: false, fillColorRGBA: [0.1, 0.2, 0.3, 1])
        return u
    }

    var journal: RestoreJournal? { RestoreJournalStore.load(from: journalURL) }
    func current(_ id: String) -> URL? { desktop.pictures[id]?.url }
}

@Suite("WallpaperSwapper (fake desktop)")
struct WallpaperSwapperTests {
    @MainActor @Test("every screen is journaled BEFORE its picture changes; restore puts originals and options back")
    func journalFirstThenRestore() throws {
        let rig = SwapRig()
        var checked = 0
        rig.desktop.onSet = { [unowned rig] id, picture in
            guard picture.url == rig.alarm else { return }
            let record = rig.journal?.wallpapers.first { $0.screenID == id }
            #expect(record?.imageURL == rig.originals[id])                 // on disk before the change
            #expect(record?.appliedURL == rig.alarm)
            checked += 1
        }
        let records = try rig.swapper.swapAll(to: rig.alarm)
        #expect(checked == 2 && records.count == 2 && rig.swapper.isSwapped)
        #expect(rig.current(fakeScreenA.id) == rig.alarm && rig.current(fakeScreenB.id) == rig.alarm)
        #expect(rig.desktop.pictures[fakeScreenA.id]?.scaling == WallpaperSwapper.alarmScaling)
        #expect(Set(rig.swapper.pendingScreenIDs) == [fakeScreenA.id, fakeScreenB.id])
        let kept = rig.swapper.restoreAll()
        #expect(kept.isEmpty && !rig.swapper.isSwapped)
        #expect(rig.desktop.pictures[fakeScreenA.id] == DesktopPicture(url: rig.originals[fakeScreenA.id]!, scaling: 2,
                                                                   allowClipping: false, fillColorRGBA: [0.1, 0.2, 0.3, 1]))
        #expect(rig.current(fakeScreenB.id) == rig.originals[fakeScreenB.id])
        #expect(!FileManager.default.fileExists(atPath: rig.journalURL.path))
    }

    @MainActor @Test("restore touches only journaled screens")
    func onlyJournaledScreens() throws {
        let rig = SwapRig(screens: [fakeScreenA, fakeScreenB, fakeScreenC])
        try RestoreJournalStore.update(at: rig.journalURL) {
            var r = WallpaperRecord(screenID: fakeScreenA.id, imageURL: rig.originals[fakeScreenA.id]!)
            r.appliedURL = rig.alarm
            $0.wallpapers = [r]
        }
        rig.desktop.pictures[fakeScreenA.id]?.url = rig.alarm
        rig.swapper.restoreAll()
        #expect(rig.desktop.sets.map(\.screen) == [fakeScreenA.id])
        #expect(rig.current(fakeScreenA.id) == rig.originals[fakeScreenA.id])
    }

    @MainActor @Test("a disconnected screen stays journaled and is restored when it comes back")
    func disconnectedScreen() throws {
        let rig = SwapRig()
        try rig.swapper.swapAll(to: rig.alarm)
        rig.desktop.screenList = [fakeScreenA]                                // B unplugged while armed
        let kept = rig.swapper.restoreAll()
        #expect(kept == [fakeScreenB.id])
        #expect(rig.journal?.wallpapers.map(\.screenID) == [fakeScreenB.id])
        #expect(rig.lines.contains { $0.contains("not connected") })
        rig.desktop.screenList = [fakeScreenA, fakeScreenB]                       // plugged back in
        rig.center.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(rig.current(fakeScreenB.id) == rig.originals[fakeScreenB.id])
        #expect(!FileManager.default.fileExists(atPath: rig.journalURL.path))
    }

    @MainActor @Test("a screen connected while swapped gets the alarm picture and is journaled")
    func screenAddedWhileSwapped() throws {
        let rig = SwapRig(screens: [fakeScreenA])
        let generated = rig.folder.path("Generated")
        try rig.swapper.swapAll(imageFor: { size in try WallpaperSwapper.alarmImage(pixelSize: size, in: generated) })
        rig.desktop.screenList = [fakeScreenA, fakeScreenC]
        rig.setOriginal(fakeScreenC.id)
        rig.swapper.screensDidChange()
        let c = try #require(rig.journal?.wallpapers.first { $0.screenID == fakeScreenC.id })
        #expect(c.imageURL == rig.originals[fakeScreenC.id])
        #expect(rig.current(fakeScreenC.id)?.lastPathComponent == "slapper-alarm-wallpaper-v1-640x480.png")
        #expect(rig.current(fakeScreenA.id)?.lastPathComponent == "slapper-alarm-wallpaper-v1-640x400.png")
        rig.swapper.restoreAll()
        #expect(rig.current(fakeScreenC.id) == rig.originals[fakeScreenC.id] && rig.current(fakeScreenA.id) == rig.originals[fakeScreenA.id])
    }

    @MainActor @Test("a wallpaper the user picked after the swap is never reverted")
    func userChangedWallpaper() throws {
        let rig = SwapRig()
        try rig.swapper.swapAll(to: rig.alarm)
        let mine = rig.folder.file("Pictures/new-choice.png")
        rig.desktop.pictures[fakeScreenB.id]?.url = mine
        rig.swapper.restoreAll()
        #expect(rig.current(fakeScreenB.id) == mine)
        #expect(rig.current(fakeScreenA.id) == rig.originals[fakeScreenA.id])
        #expect(rig.journal == nil)
        #expect(rig.lines.contains { $0.contains("changed since the swap") })
    }

    @MainActor @Test("an original whose file is gone: the system default picture replaces the alarm image (phase C fix)")
    func missingOriginal() throws {
        let rig = SwapRig(screens: [fakeScreenA])
        var missing: [(String, URL?)] = []
        rig.swapper.onOriginalMissing = { missing.append(($0, $1)) }
        try rig.swapper.swapAll(to: rig.alarm)
        try FileManager.default.removeItem(at: rig.originals[fakeScreenA.id]!)
        #expect(rig.swapper.restoreAll().isEmpty)
        #expect(rig.current(fakeScreenA.id) == rig.desktop.fallback && rig.current(fakeScreenA.id) != rig.alarm)
        #expect(rig.journal == nil)
        #expect(missing.count == 1 && missing.first?.0 == fakeScreenA.id && missing.first?.1 == rig.desktop.fallback)
        #expect(rig.lines.contains { $0.contains("the system default picture DefaultDesktop.heic was set instead") })
    }

    @MainActor @Test("original gone and no system default picture: the record stays journaled, the app is told")
    func missingOriginalNoFallback() throws {
        let rig = SwapRig(screens: [fakeScreenA])
        rig.desktop.fallback = nil
        var missing: [(String, URL?)] = []
        rig.swapper.onOriginalMissing = { missing.append(($0, $1)) }
        try rig.swapper.swapAll(to: rig.alarm)
        try FileManager.default.removeItem(at: rig.originals[fakeScreenA.id]!)
        #expect(rig.swapper.restoreAll() == [fakeScreenA.id])
        #expect(rig.journal?.wallpapers.map(\.screenID) == [fakeScreenA.id])
        #expect(missing.count == 1 && missing.first?.1 == nil)
    }

    @MainActor @Test("a screen whose current picture could not be put back later is left unchanged at swap time")
    func unrestorableOriginalNotSwapped() throws {
        let rig = SwapRig()
        let gone = rig.folder.path("Pictures/rotating-wallpaper-cache.jpg")       // never created
        rig.desktop.pictures[fakeScreenA.id] = DesktopPicture(url: gone, scaling: 2, allowClipping: false, fillColorRGBA: nil)
        rig.desktop.pictures[fakeScreenB.id]?.url = rig.originals[fakeScreenB.id]!
        let records = try rig.swapper.swapAll(to: rig.alarm)
        #expect(records.map(\.screenID) == [fakeScreenB.id])
        #expect(rig.current(fakeScreenA.id) == gone && rig.current(fakeScreenB.id) == rig.alarm)
        #expect(rig.journal?.wallpapers.map(\.screenID) == [fakeScreenB.id])
        #expect(rig.lines.contains { $0.contains("not a file Slapper could put back") })
        rig.desktop.pictures[fakeScreenA.id] = DesktopPicture(url: URL(string: "https://example.invalid/x.jpg")!, scaling: nil,
                                                               allowClipping: nil, fillColorRGBA: nil)
        #expect(!rig.desktop.canRestore(URL(string: "https://example.invalid/x.jpg")!))
    }

    @MainActor @Test("re-swapping keeps the true original instead of journaling the alarm picture")
    func reswapKeepsOriginal() throws {
        let rig = SwapRig(screens: [fakeScreenA])
        try rig.swapper.swapAll(to: rig.alarm)
        let second = rig.folder.file("AlarmWallpaper/custom-alarm.png")
        try rig.swapper.swapAll(to: second)                                // e.g. a stale record after a crash
        let r = try #require(rig.journal?.wallpapers.first)
        #expect(r.imageURL == rig.originals[fakeScreenA.id] && r.appliedURL == second)
        #expect(rig.journal?.wallpapers.count == 1)
    }

    @MainActor @Test("a screen already showing a generated alarm picture with no record is left alone")
    func unknownOriginal() throws {
        let rig = SwapRig(screens: [fakeScreenA, fakeScreenB])
        rig.desktop.pictures[fakeScreenB.id]?.url = rig.folder.file("Elsewhere/slapper-alarm-wallpaper-v1-800x450.png")
        rig.desktop.pictures[fakeScreenA.id] = nil                             // unreadable
        #expect(throws: Never.self) { try rig.swapper.swapAll(to: rig.alarm) }
        #expect(rig.desktop.sets.isEmpty && rig.journal == nil)
        #expect(rig.lines.filter { $0.contains("original picture unknown") }.count == 2)
    }

    @MainActor @Test("a failed set rolls back that screen's journal entry; all failing throws")
    func setFailure() throws {
        let rig = SwapRig()
        rig.desktop.failSet = [fakeScreenB.id]
        let records = try rig.swapper.swapAll(to: rig.alarm)
        #expect(records.map(\.screenID) == [fakeScreenA.id])
        #expect(rig.journal?.wallpapers.map(\.screenID) == [fakeScreenA.id])
        rig.swapper.restoreAll()
        let rig2 = SwapRig(screens: [fakeScreenA])
        rig2.desktop.failSet = [fakeScreenA.id]
        #expect(throws: RuntimeFakeError.self) { try rig2.swapper.swapAll(to: rig2.alarm) }
        #expect(rig2.journal == nil)
    }

    @MainActor @Test("journal write failure: nothing is changed")
    func journalFailure() throws {
        let folder = RuntimeTempFolder()
        let blocker = folder.file("not-a-folder")                         // the journal's parent is a file
        let desktop = FakeDesktopBackend(screens: [fakeScreenA])
        desktop.pictures[fakeScreenA.id] = DesktopPicture(url: folder.file("o.heic"), scaling: nil, allowClipping: nil, fillColorRGBA: nil)
        let swapper = WallpaperSwapper(journalURL: blocker.appendingPathComponent("restore-journal.json"), backend: desktop,
                                       disabledReason: nil, notificationCenter: NotificationCenter(), notificationQueue: nil)
        #expect(throws: (any Error).self) { try swapper.swapAll(to: folder.file("alarm.png")) }
        #expect(desktop.sets.isEmpty)
    }

    @MainActor @Test("SAFE_MODE / MUTE: swap and restore are logged no-ops; stale records are kept")
    func safeMode() throws {
        let rig = SwapRig(disabledReason: "SLAPPER_SAFE_MODE")
        #expect(try rig.swapper.swapAll(to: rig.alarm).isEmpty)
        #expect(rig.desktop.sets.isEmpty && rig.journal == nil && !rig.swapper.isSwapped)
        try RestoreJournalStore.update(at: rig.journalURL) {
            $0.wallpapers = [WallpaperRecord(screenID: fakeScreenA.id, imageURL: rig.originals[fakeScreenA.id]!)]
        }
        #expect(rig.swapper.restoreAll() == [fakeScreenA.id])
        #expect(rig.desktop.sets.isEmpty && rig.journal?.wallpapers.count == 1)
        #expect(rig.lines.contains("wallpaper swap: no-op (SLAPPER_SAFE_MODE), 2 screen(s)"))
        #expect(rig.lines.contains { $0.hasPrefix("wallpaper restore: no-op (SLAPPER_SAFE_MODE)") })
    }

    @MainActor @Test("the generated picture: PNG of the requested size, cached per size, our colours")
    func alarmImage() throws {
        let folder = RuntimeTempFolder()
        let dir = folder.path("AlarmWallpaper")
        let url = try WallpaperSwapper.alarmImage(pixelSize: CGSize(width: 640, height: 400), in: dir)
        #expect(url.lastPathComponent == "slapper-alarm-wallpaper-v1-640x400.png")
        #expect(WallpaperSwapper.isGeneratedAlarmImage(url))
        let modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        let again = try WallpaperSwapper.alarmImage(pixelSize: CGSize(width: 640.2, height: 399.8), in: dir)
        #expect(again == url)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == modified)
        let other = try WallpaperSwapper.alarmImage(pixelSize: CGSize(width: 800, height: 450), in: dir)
        #expect(other != url && folder.entries == ["AlarmWallpaper"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)

        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        #expect(CGImageSourceGetType(source) as String? == "public.png")
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 640 && image.height == 400)
        let pixels = try rgba(image)
        func at(_ x: Int, _ yFromTop: Int) -> (Int, Int, Int) {
            let i = (yFromTop * image.width + x) * 4
            return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
        }
        let corner = at(320, 40)                                             // background below the top band
        #expect(corner.0 > corner.1 + 10 && corner.0 > corner.2 && corner.0 < 160)   // dark crimson
        let band = (0..<640).map { at($0, 4) }
        #expect(band.contains { $0.0 > 200 && $0.1 > 120 && $0.2 < 90 })        // amber stripes
        #expect(band.contains { $0.0 < 60 })                                    // and dark stripes
        // Text and padlock: bright ivory pixels in the middle band.
        let middle = stride(from: 150, to: 290, by: 2).flatMap { y in stride(from: 100, to: 540, by: 3).map { at($0, y) } }
        #expect(middle.filter { $0.0 > 230 && $0.1 > 220 && $0.2 > 200 }.count > 50)
    }

    @MainActor @Test("alarmPreviewPNG: the same drawing as the wallpaper, any small size, nothing written to disk")
    func alarmPreview() throws {
        let folder = RuntimeTempFolder()
        let data = try WallpaperSwapper.alarmPreviewPNG(width: 320, height: 200)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == "public.png")
        let preview = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(preview.width == 320 && preview.height == 200)              // not clamped to the wallpaper's 320 px minimum
        #expect(folder.entries.isEmpty)
        // Pixel for pixel what the wallpaper path renders at that size.
        let url = try WallpaperSwapper.alarmImage(pixelSize: CGSize(width: 640, height: 400), in: folder.path("AlarmWallpaper"))
        let big = try #require(CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        let bigPreview = try #require(CGImageSourceCreateWithData(try WallpaperSwapper.alarmPreviewPNG(width: 640, height: 400) as CFData, nil)
            .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(try rgba(big) == rgba(bigPreview))
        // Not blank: the dark crimson field, amber hazard band and bright text are all there.
        let pixels = try rgba(preview)
        func at(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let i = (y * preview.width + x) * 4
            return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
        }
        #expect(at(160, 30).0 > at(160, 30).1 + 10)
        #expect((0..<320).map { at($0, 2) }.contains { $0.0 > 200 && $0.1 > 120 && $0.2 < 90 })
        let middle = stride(from: 70, to: 150, by: 1).flatMap { y in stride(from: 40, to: 280, by: 2).map { at($0, y) } }
        #expect(middle.filter { $0.0 > 230 && $0.1 > 220 && $0.2 > 200 }.count > 20)
        #expect(throws: (any Error).self) { try WallpaperSwapper.alarmPreviewPNG(width: 0, height: 200) }
    }

    @MainActor @Test("pixel sizes are clamped; zero means the 13-inch panel")
    func clamping() {
        #expect(WallpaperSwapper.clampedPixelSize(.zero) == (2560, 1664))
        #expect(WallpaperSwapper.clampedPixelSize(CGSize(width: 20_000, height: 10)) == (8192, 320))
        #expect(WallpaperSwapper.clampedPixelSize(CGSize(width: CGFloat.nan, height: 1117.6)) == (2560, 1118))
    }
}

private func rgba(_ image: CGImage) throws -> [UInt8] {
    var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let ok = data.withUnsafeMutableBytes { buf -> Bool in
        guard let ctx = CGContext(data: buf.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: image.width * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return true
    }
    #expect(ok)
    return data
}
