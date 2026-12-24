// SecurityContractTests.swift — compile-time signatures of the SlapSecurity API (closures never run: the bodies
// are stubs) plus the real journal data type. Tests added by the implementers must never change system state
// (no wallpaper, volume, camera, pmset): use fakes for the effectors and a temporary journal URL.
import Foundation
import Testing
import SlapCore
import SlapSecurity

@Suite("SlapSecurity contract")
struct SecurityContractTests {
    @MainActor
    @Test("stubbed security APIs keep their signatures")
    func signatures() {
        _ = { () -> (ScreenLockMonitor, Bool, Bool) in
            let m = ScreenLockMonitor(); m.onChange = { _ in }; m.start(); m.stop()
            return (m, m.isLocked, ScreenLockMonitor.isLockedNow())
        }
        let _: () -> URL = RestoreJournalStore.defaultURL
        let _: (URL) -> RestoreJournal? = RestoreJournalStore.load(from:)
        let _: (RestoreJournal, URL) throws -> Void = RestoreJournalStore.save(_:to:)
        let _: (URL) -> Bool = RestoreJournalStore.remove(at:)
        let _: (Int32) -> Bool = RestoreJournalStore.isAlive
        _ = { (u: URL) throws -> ([WallpaperRecord], [String], Bool, URL) in
            let w = WallpaperSwapper(journalURL: u)
            return (try w.swapAll(to: u), w.restoreAll(), w.isSwapped, try WallpaperSwapper.alarmImage(pixelSize: .zero, in: u))
        }
        _ = { (u: URL) async -> (CameraAuthorization, Bool, URL, URL?, [URL]) in
            let c = IntruderCamera(directory: u, iCloudCopy: nil)
            return (IntruderCamera.authorization, await IntruderCamera.requestAccess(), IntruderCamera.defaultDirectory(),
                    IntruderCamera.iCloudDirectory(), await c.capture(count: 3, interval: 1.5))
        }
        _ = { () async throws -> Bool in
            try await KeepAwakeGuard.enable(); KeepAwakeGuard.disable(); try await KeepAwakeGuard.repairAfterReboot()
            return KeepAwakeGuard.isActive
        }
        _ = { () async -> (Bool, Bool) in (await OwnerAuthenticator.authenticate(reason: "解除防盜"), OwnerAuthenticator.biometryAvailable) }
        _ = { (s: AntiTheftSettings, e: AntiTheftEffectors, u: URL) -> (AntiTheftPhase, Int, [String]) in
            let c = AntiTheftController(settings: s, effectors: e, wallpaper: nil, journalURL: u)
            c.onPhaseChange = { _ in }; c.apply(s); c.handle(.screenLocked); c.shutdown()
            return (c.phase, c.level, AntiTheftController.recoverStaleJournal(at: u, volume: nil, wallpaper: nil))
        }
    }

    @Test("guard-mode argument is only honoured as argv[1]")
    func guardArgument() {
        #expect(KeepAwakeGuard.argument == "--slapper-keepawake-guard")
        KeepAwakeGuard.runIfRequested(arguments: ["Slapper"])                 // returns: not guard mode
        KeepAwakeGuard.runIfRequested(arguments: ["Slapper", "--other", KeepAwakeGuard.argument])
    }

    @Test("restore journal round-trips and knows when it is empty")
    func journal() throws {
        var j = RestoreJournal(ownerPID: 123, createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(j.isEmpty)
        j.volume = VolumeRecord(deviceUID: "BuiltInSpeakerDevice", volume: 0.5, muted: false)
        j.wallpapers = [WallpaperRecord(screenID: "37D8832A-2D66-02CA-B9F7-8F30A301B230",
                                        imageURL: URL(fileURLWithPath: "/System/Library/Desktop Pictures/x.heic"),
                                        scaling: 3, allowClipping: true, fillColorRGBA: [0, 0, 0, 1])]
        j.keepAwakeActive = true
        #expect(!j.isEmpty)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        #expect(try dec.decode(RestoreJournal.self, from: enc.encode(j)) == j)
    }
}
