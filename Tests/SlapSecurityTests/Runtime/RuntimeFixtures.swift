// RuntimeFixtures.swift — fakes for the C-security-runtime tests. Nothing here changes system state: no volume,
// no wallpaper, no camera, no pmset, no LocalAuthentication, no system-wide notifications. Journals live in a
// temporary folder that is removed afterwards.
import AppKit
import Foundation
import SlapCore
@testable import SlapSecurity

/// A temporary folder removed when the instance is released.
final class RuntimeTempFolder {
    let url: URL

    init(_ name: String = "SlapSecurityRuntime") {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func path(_ relative: String) -> URL { url.appendingPathComponent(relative) }

    /// A small real file (stands for an original wallpaper picture).
    @discardableResult
    func file(_ relative: String, _ contents: String = "x") -> URL {
        let u = path(relative)
        try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(contents.utf8).write(to: u)
        return u
    }

    var entries: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }
}

/// A pid that is certainly dead: a child that exited and was reaped (the "kill -9" owner of a stale journal).
func exitedChildPID() throws -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try p.run()
    p.waitUntilExit()
    return p.processIdentifier
}

/// Above PID_MAX: kill() always says ESRCH.
let pidAboveMax: Int32 = 0x7FFF_FFF0

/// Shared event log across fakes (global ordering assertions).
final class RuntimeEventLog {
    var events: [String] = []
    func add(_ e: String) { events.append(e) }
    func count(_ prefix: String) -> Int { events.filter { $0.hasPrefix(prefix) }.count }
}

final class FakeAlarmSound: AlarmSoundOutput {
    let log: RuntimeEventLog
    init(_ log: RuntimeEventLog) { self.log = log }
    func startSiren(level: Int) { log.add("siren.start(\(level))") }
    func setSirenLevel(_ level: Int) { log.add("siren.level(\(level))") }
    func stopSiren() { log.add("siren.stop") }
    func playCue(_ key: String) { log.add("cue(\(key))") }
}

/// Simulated output device. `override()` checks that the original is already in the journal on disk.
final class FakeSystemVolume: SystemVolumeOverriding {
    let log: RuntimeEventLog
    let journalURL: URL
    var device: VolumeRecord?
    var overrideError: Error?
    var restoreError: Error?
    var journaledAtOverride: [VolumeRecord?] = []
    var restored: [VolumeRecord] = []

    init(_ log: RuntimeEventLog, journalURL: URL, device: VolumeRecord? = VolumeRecord(deviceUID: "BuiltInSpeakerDevice", volume: 0.3, muted: true)) {
        self.log = log; self.journalURL = journalURL; self.device = device
    }

    func snapshot() -> VolumeRecord? { log.add("volume.snapshot"); return device }

    func override() throws {
        journaledAtOverride.append(RestoreJournalStore.load(from: journalURL)?.volume)
        log.add("volume.override")
        if let overrideError { throw overrideError }
        if var d = device {
            d.volume = max(d.volume, 0.75)
            d.muted = false
            device = d
        }
    }

    func restore(_ record: VolumeRecord) throws {
        log.add("volume.restore(\(record.deviceUID))")
        if let restoreError { throw restoreError }
        restored.append(record)
        if device?.deviceUID == record.deviceUID { device = record }
    }
}

struct RuntimeFakeError: Error, Equatable, CustomStringConvertible {
    var description: String { "fake error" }
}

/// Fake NSWorkspace / NSScreen. `onSet` runs before a picture is applied (journal-ordering checks).
@MainActor
final class FakeDesktopBackend: DesktopPictureBackend {
    var screenList: [DesktopScreen]
    var pictures: [String: DesktopPicture] = [:]
    var sets: [(screen: String, url: URL)] = []
    var failSet: Set<String> = []
    /// What fallbackPicture() returns (the system default desktop stand-in); nil = none.
    var fallback: URL? = URL(fileURLWithPath: "/fake/System/DefaultDesktop.heic")
    var onSet: ((String, DesktopPicture) -> Void)?
    let log: RuntimeEventLog?

    init(screens: [DesktopScreen], log: RuntimeEventLog? = nil) {
        screenList = screens
        self.log = log
    }

    func screens() -> [DesktopScreen] { screenList }
    func picture(for screenID: String) -> DesktopPicture? { pictures[screenID] }
    func fallbackPicture() -> URL? { fallback }

    func setPicture(_ picture: DesktopPicture, for screenID: String) throws {
        onSet?(screenID, picture)
        guard screenList.contains(where: { $0.id == screenID }) else { throw WallpaperSwapError.screenNotFound(screenID) }
        if failSet.contains(screenID) { throw RuntimeFakeError() }
        log?.add("wallpaper.set(\(screenID))")
        sets.append((screenID, picture.url))
        pictures[screenID] = picture
    }
}

let fakeScreenA = DesktopScreen(id: "AAAAAAAA-1111-2222-3333-444444444444", pixelSize: CGSize(width: 640, height: 400))
let fakeScreenB = DesktopScreen(id: "BBBBBBBB-1111-2222-3333-444444444444", pixelSize: CGSize(width: 800, height: 450))
let fakeScreenC = DesktopScreen(id: "CCCCCCCC-1111-2222-3333-444444444444", pixelSize: CGSize(width: 640, height: 480))

/// Manual stand-in for the main-queue deadline timer.
@MainActor
final class ManualAntiTheftTimer: AntiTheftTimer {
    var delay: Double?
    var scheduled = 0
    private var fire: (@MainActor @Sendable () -> Void)?

    func schedule(after seconds: Double, _ fire: @escaping @MainActor @Sendable () -> Void) {
        delay = seconds
        scheduled += 1
        self.fire = fire
    }

    func cancel() {
        delay = nil
        fire = nil
    }

    /// Advances `clock` to the deadline and fires.
    func fireNow(clock: RuntimeClock) {
        guard let delay, let fire else { return }
        clock.now += delay
        self.delay = nil
        self.fire = nil
        fire()
    }
}

final class RuntimeClock {
    var now: Double = 1000
}

/// The transition table of docs/ARCHITECTURE.md §5.7 / AntiTheftMachine's doc comment, as a test double (the real
/// machine belongs to C-security-core). `dropRestores` emits no restore actions on disarm/disable (safety-net
/// tests).
struct ReferenceAntiTheftMachine: AntiTheftStateMachine {
    var config: AntiTheftConfig
    var phase: AntiTheftPhase
    var level = 0
    var dropRestores = false
    private var armingDeadline: Double?
    private var armedAt: Double?
    private var lastTamper: Double?
    private var lastStep: Double?

    init(config: AntiTheftConfig, enabled: Bool, dropRestores: Bool = false) {
        self.config = config
        phase = enabled ? .idle : .disabled
        self.dropRestores = dropRestores
    }

    var nextDeadline: Double? {
        switch phase {
        case .arming: return armingDeadline
        case .alarming: return lastTamper.map { $0 + config.maxAlarmSeconds }
        default: return nil
        }
    }

    mutating func reconfigure(_ config: AntiTheftConfig) { self.config = config }

    mutating func handle(_ input: AntiTheftInput, at now: Double) -> [AntiTheftAction] {
        switch input {
        case .enable(true):
            if phase == .disabled { phase = .idle }
            return []
        case .enable(false):
            guard phase != .disabled else { return [] }
            let actions = restores()
            phase = .disabled
            level = 0
            return actions
        case .screenLocked:
            guard phase == .idle, config.armOnLock else { return [] }
            arm(now)
            return []
        case .armNow:
            guard phase == .idle else { return [] }
            arm(now)
            return []
        case .screenUnlocked, .ownerAuthenticated:
            guard phase == .arming || phase == .armed || phase == .alarming else { return [] }
            // As AntiTheftMachine: the disarm cue only after a real watch (never from the countdown).
            let actions = phase == .arming ? [] : restores() + [.playCue(EventKey.alarmDisarmed)]
            phase = .idle
            level = 0
            return actions
        case .tick:
            if phase == .arming, let d = armingDeadline, now >= d {
                phase = .armed
                armedAt = now
                var a: [AntiTheftAction] = [.monitorTamper(true)]
                if config.swapWallpaper { a.append(.swapWallpaper) }
                if config.keepAwake { a.append(.keepAwake(true)) }
                a.append(.playCue(EventKey.alarmArmed))
                return a
            }
            if phase == .alarming, let t = lastTamper, now >= t + config.maxAlarmSeconds {
                phase = .armed
                level = 0
                return [.stopSiren, .restoreSystemVolume]
            }
            return []
        case .tamper:
            if phase == .armed {
                guard let armedAt, now - armedAt >= 2 else { return [] }
                phase = .alarming
                level = 1
                lastTamper = now
                lastStep = now
                var a: [AntiTheftAction] = []
                if config.overrideVolume { a.append(.overrideSystemVolume) }
                a.append(.startSiren(level: 1))
                if config.selfie { a.append(.takeSelfies(count: config.selfieCount, interval: config.selfieInterval)) }
                return a
            }
            if phase == .alarming {
                lastTamper = now
                guard config.escalateOnTouch, let lastStep, now - lastStep >= config.retriggerSpacing,
                      level < config.maxLevel else { return [] }
                level += 1
                self.lastStep = now
                return [.setSirenLevel(level)]
            }
            return []
        }
    }

    private mutating func arm(_ now: Double) {
        phase = .arming
        armingDeadline = now + config.armingDelay
    }

    private func restores() -> [AntiTheftAction] {
        dropRestores ? [] : [.stopSiren, .restoreSystemVolume, .restoreWallpaper, .keepAwake(false), .monitorTamper(false)]
    }
}

func antiTheftOn(_ edit: (inout AntiTheftSettings) -> Void = { _ in }) -> AntiTheftSettings {
    var s = AntiTheftSettings()
    s.enabled = true
    edit(&s)
    return s
}

/// A controller wired to fakes: reference machine, manual timer and clock, fake sound/volume/desktop, temp journal.
@MainActor
final class ControllerHarness {
    let folder = RuntimeTempFolder("SlapSecurityController")
    let events = RuntimeEventLog()
    let clock = RuntimeClock()
    let timer = ManualAntiTheftTimer()
    let journalURL: URL
    let sound: FakeAlarmSound
    let volume: FakeSystemVolume
    let desktop: FakeDesktopBackend
    let swapper: WallpaperSwapper
    var logs: [String] = []
    var tamperMonitor: [Bool] = []
    var selfies: [(Int, Double)] = []
    var keepAwake: [Bool] = []
    var phases: [AntiTheftPhase] = []
    var onKeepAwake: ((Bool) -> Void)?
    private(set) var controller: AntiTheftController!
    let originals: [String: URL]

    init(settings: AntiTheftSettings = antiTheftOn(), disabledReason: String? = nil, dropRestores: Bool = false,
         journalURL: URL? = nil, withVolume: Bool = true, screens: [DesktopScreen] = [fakeScreenA, fakeScreenB],
         volumeEffector: ((URL, RuntimeEventLog) -> SystemVolumeOverriding)? = nil) {
        self.journalURL = journalURL ?? folder.path("support/Slapper/restore-journal.json")
        sound = FakeAlarmSound(events)
        volume = FakeSystemVolume(events, journalURL: self.journalURL)
        desktop = FakeDesktopBackend(screens: screens, log: events)
        var originals: [String: URL] = [:]
        for s in screens {
            let u = folder.file("Pictures/original-\(s.id.prefix(4)).heic")
            originals[s.id] = u
            desktop.pictures[s.id] = DesktopPicture(url: u, scaling: 2, allowClipping: false, fillColorRGBA: [0.1, 0.2, 0.3, 1])
        }
        self.originals = originals
        swapper = WallpaperSwapper(journalURL: self.journalURL, backend: desktop, disabledReason: disabledReason,
                                   notificationCenter: NotificationCenter(), notificationQueue: nil)
        let custom = volumeEffector?(self.journalURL, events)
        let effectors = AntiTheftEffectors(
            sound: sound, volume: custom ?? (withVolume ? volume : nil),
            monitorTamper: { [unowned self] on in self.tamperMonitor.append(on); self.events.add("tamper.monitor(\(on))") },
            takeSelfies: { [unowned self] count, interval in
                self.selfies.append((count, interval)); self.events.add("selfies(\(count))")
            },
            keepAwake: { [unowned self] on in self.keepAwake.append(on); self.events.add("keepAwake(\(on))"); self.onKeepAwake?(on) },
            log: { [unowned self] line in self.logs.append(line) })
        controller = AntiTheftController(
            settings: settings, effectors: effectors, wallpaper: swapper, journalURL: self.journalURL,
            machine: ReferenceAntiTheftMachine(config: AntiTheftConfig(settings: settings), enabled: settings.enabled,
                                      dropRestores: dropRestores),
            timer: timer, clock: { [unowned clock] in clock.now }, disabledReason: disabledReason)
        controller.onPhaseChange = { [unowned self] p in self.phases.append(p) }
    }

    var journal: RestoreJournal? { RestoreJournalStore.load(from: journalURL) }
    var journalExists: Bool { FileManager.default.fileExists(atPath: journalURL.path) }

    /// Lock, wait out the arming delay, then the 2 s settling period.
    func lockAndArm(settle: Bool = true) {
        controller.handle(.screenLocked)
        timer.fireNow(clock: clock)
        if settle { clock.now += 2.5 }
    }

    func tamper(after seconds: Double = 0, _ reason: TamperReason = .motion(peakG: 0.2, tiltDegrees: 1)) {
        clock.now += seconds
        controller.handle(.tamper(reason))
    }

    func logged(_ fragment: String) -> Bool { logs.contains { $0.contains(fragment) } }
}
