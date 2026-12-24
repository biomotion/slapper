// FixVerifyTests.swift — app-level checks of the Phase A review fixes (SlapperModel, SlapPipeline with
// a fake sound output and a fake clock, offscreen SwiftUI). Nothing is played, no window is ordered front.
import Foundation
import Testing
import AVFoundation
import AppKit
import SwiftUI
@testable import Slapper
@testable import SlapAudio
import SlapCore
@preconcurrency import SlapHardware

private let packsRoot = TestPaths.builtInPacks
private func library() -> PackLibrary { PackLibrary(roots: [PackRoot(url: packsRoot, source: .builtIn)]) }
private func seconds(_ url: URL) -> Double {
    guard let f = try? AVAudioFile(forReading: url) else { return 0 }
    return Double(f.length) / f.processingFormat.sampleRate
}

// MARK: - Fakes

final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = 1000.0
    var now: Double {
        get { lock.withLock { t } }
        set { lock.withLock { t = newValue } }
    }
}

final class FakeSound: SoundOutput, @unchecked Sendable {
    struct Play { var file: String; var delay: Double; var channel: SoundChannel?; var at: Double; var url: URL }
    private let lock = NSLock()
    private var _plays: [Play] = []
    private var _cancels: [(SoundChannel?, Double)] = []
    let clock: FakeClock
    var durations: [URL: Double] = [:]
    init(clock: FakeClock) { self.clock = clock }
    var plays: [Play] { lock.withLock { _plays } }
    var cancels: [(SoundChannel?, Double)] { lock.withLock { _cancels } }
    var busyUntil: Double { 0 }
    func play(_ r: SoundRequest) {
        let t = clock.now
        lock.withLock { _plays.append(Play(file: r.url.lastPathComponent, delay: 0, channel: nil, at: t, url: r.url)) }
    }
    func play(_ r: SoundRequest, after delay: Double, channel: SoundChannel) {
        let t = clock.now
        lock.withLock { _plays.append(Play(file: r.url.lastPathComponent, delay: delay, channel: channel, at: t, url: r.url)) }
    }
    func cancelDelayed(channel: SoundChannel?) {
        let t = clock.now
        lock.withLock { _cancels.append((channel, t)) }
    }
    func clipDuration(_ url: URL) -> Double? { durations[url] }
    var loopsAudibleUntil: Double { 0 }
    func startLoop(_ id: LoopID, url: URL, gain: Float, rate: Float, fadeIn: Double) {}
    func updateLoop(_ id: LoopID, gain: Float, rate: Float, ramp: Double) {}
    func stopLoop(_ id: LoopID, fadeOut: Double) {}
    func duckLoop(_ id: LoopID, factor: Float, duration: Double) {}
    func warmUp() {}
}

final class Outcomes: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [PipelineOutcome] = []
    func add(_ o: PipelineOutcome) { lock.withLock { list.append(o) } }
    var all: [PipelineOutcome] { lock.withLock { list } }
}

private struct Rig {
    let queue = DispatchQueue(label: "verify.pipeline")
    let clock = FakeClock()
    let sound: FakeSound
    let outcomes = Outcomes()
    let pipeline: SlapPipeline
    let logURL: URL

    init(settings: SlapperSettings, muted: Bool = false, name: String) {
        sound = FakeSound(clock: clock)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fixverify-\(name)-\(UUID().uuidString)")
        let log = LineLogger(directory: dir)
        logURL = log.fileURL
        let clock = self.clock
        let outcomes = self.outcomes
        pipeline = SlapPipeline(queue: queue, sound: sound, config: PipelineConfig(settings: settings, muted: muted), log: log,
                                hidIdle: { nil }, clock: { clock.now },
                                onOutcome: { outcomes.add($0) }, onFlash: { _ in })
    }

    func load(_ id: String, settings: SlapperSettings) throws {
        let pack = try library().pack(id: id)
        for url in pack.allURLs { sound.durations[url] = seconds(url) }
        pipeline.setPlanner(pack: pack, packID: id, options: SlapPlannerOptions(settings: settings, packID: id, pack: pack))
        queue.sync {}
    }

    func inject(at t: Double, intensity: Double = 0.5) {
        clock.now = t
        pipeline.inject(ImpactEvent(time: t, peakG: 0.3 + intensity, peakJerk: 60, tier: .slap, intensity: intensity))
        queue.sync {}
    }

    var log: String { (try? String(contentsOf: logURL, encoding: .utf8)) ?? "" }
}

// MARK: - Tests

@Suite("Fix verify (app level)", .serialized)
@MainActor
struct FixVerifyTests {
    @Test("finding 1: fresh install → 1 slap → relaunch is NOT an M1 install (welcome flow, cooldown 1 s)")
    func freshInstallRelaunch() {
        let store = MemoryKeyValueStore()
        let first = SlapperModel(store: store, muted: true, logFileURL: URL(fileURLWithPath: "/dev/null"))
        print("FRESH launch1: v2 written=\(store.data(forKey: SettingsCodecV2.key) != nil) migrated=\(first.migratedFromV1) onboarding=\(first.settings.general.onboardingCompletedVersion)")
        first.apply(.accepted(ImpactSummary(peakG: 1, peakJerk: 50, tier: .slap, intensity: 0.5, volume: 0.5, soundFile: nil, date: Date()),
                              SlapModeState()))
        #expect(store.integer(forKey: "slapCount") == 1)
        let second = SlapperModel(store: store, muted: true, logFileURL: URL(fileURLWithPath: "/dev/null"))
        print("FRESH launch2: migrated=\(second.migratedFromV1) fromM1Defaults=\(second.migratedFromM1Defaults) cooldown=\(second.settings.slap.cooldown) onboarding=\(second.settings.general.onboardingCompletedVersion) lifetime=\(second.lifetimeSlaps)")
        #expect(!second.migratedFromV1 && !second.migratedFromM1Defaults)
        #expect(second.settings.slap.cooldown == 1.0)
        #expect(OnboardingFlow.shouldShow(settings: second.settings, environment: [:]))
        // A real M1 install (only slapCount) still migrates.
        let m1 = MemoryKeyValueStore()
        m1.set(5, forKey: "slapCount")
        let migrated = SlapperModel(store: m1, muted: true, logFileURL: URL(fileURLWithPath: "/dev/null"))
        print("M1 launch: migrated=\(migrated.migratedFromV1) fromM1Defaults=\(migrated.migratedFromM1Defaults) cooldown=\(migrated.settings.slap.cooldown) onboarding=\(migrated.settings.general.onboardingCompletedVersion)")
        #expect(migrated.migratedFromM1Defaults && migrated.settings.slap.cooldown == 0.75)
        #expect(!OnboardingFlow.shouldShow(settings: migrated.settings, environment: [:]))
    }

    @Test("finding 2: Slap Mode off ends the combo silently: pending lines cancelled, no K.O. later")
    func slapModeOffCancels() async throws {
        var s = SlapperSettings()
        s.slap.packID = "combo"
        s.slap.cooldown = 0.3
        let rig = Rig(settings: s, name: "off")
        try rig.load("combo", settings: s)
        for i in 0..<9 { rig.inject(at: 1000 + Double(i) * 0.5) }
        let before = rig.sound.cancels.count
        var off = s
        off.slap.enabled = false
        rig.clock.now = 1004.1
        rig.pipeline.apply(PipelineConfig(settings: off, muted: false))
        rig.queue.sync {}
        let cancelsAfterOff = rig.sound.cancels.dropFirst(before).filter { $0.0 == .announcer }.count
        let playsBefore = rig.sound.plays.count
        // Let the (cancelled) chain timer's time pass in real time and on the fake clock.
        rig.clock.now = 1010
        try await Task.sleep(nanoseconds: 2_600_000_000)
        rig.queue.sync {}
        let ko = rig.sound.plays.dropFirst(playsBefore).filter { $0.file.hasPrefix("combo.ko") || $0.file.contains("ko") }
        let lastState = rig.outcomes.all.compactMap { o -> SlapModeState? in if case .modeState(let m) = o { m } else { nil } }.last
        print("SLAP OFF: announcer cancels at off=\(cancelsAfterOff) plays after off=\(rig.sound.plays.count - playsBefore) ko=\(ko.count) lastModeState=\(String(describing: lastState))")
        print(rig.log.split(separator: "\n").filter { $0.contains("Slap Mode off") || $0.contains("chain ended") }.joined(separator: "\n"))
        #expect(cancelsAfterOff >= 1)
        #expect(rig.sound.plays.count == playsBefore)
        #expect(lastState?.comboCount == 0)
        #expect(!rig.log.contains("combo chain ended count=0 tier=8 ko=true"))
    }

    @Test("finding 8: pipeline never lets two announcer lines overlap (1 s and 0.5 s between hits)")
    func pipelineAnnouncerNoOverlap() throws {
        for spacing in [1.0, 0.5] {
            var s = SlapperSettings()
            s.slap.packID = "combo"
            s.slap.cooldown = 0.3
            let rig = Rig(settings: s, name: "ann")
            try rig.load("combo", settings: s)
            for i in 0..<10 { rig.inject(at: 1000 + Double(i) * spacing) }
            // Chain end: the pipeline's chain timer runs on real time; drive it through the stream instead.
            let last = 1000 + 9 * spacing
            rig.clock.now = last + 2.5
            rig.queue.sync {
                rig.pipeline.handle(IMUSample(t: last + 2.3, x: 0, y: 0, z: -1, seq: 0))
            }
            rig.queue.sync {}
            // Lines that were started (not cancelled while waiting).
            var lines: [(start: Double, end: Double, file: String)] = []
            let cancels = rig.sound.cancels.filter { $0.0 == .announcer }.map(\.1)
            // Immediate plays carry no channel: announcer lines are the combo-tier* / combo-ko* clips.
            for p in rig.sound.plays where p.file.hasPrefix("combo-tier") || p.file.hasPrefix("combo-ko") {
                let start = p.at + p.delay
                let cancelled = cancels.contains { $0 > p.at && $0 < start }
                if !cancelled { lines.append((start, start + (rig.sound.durations[p.url] ?? 0), p.file)) }
            }
            var worst = 0
            for l in lines { worst = max(worst, lines.filter { $0.start <= l.start && l.start < $0.end }.count) }
            print(String(format: "PIPELINE ANNOUNCER spacing=%.1f: lines=%d max overlap=%d last=%@", spacing, lines.count, worst, lines.last?.file ?? "-"))
            print(rig.log.split(separator: "\n").filter { $0.contains("announcer") || $0.contains("chain ended") }.prefix(14).joined(separator: "\n"))
            #expect(worst == 1)
            #expect(lines.last?.file.hasPrefix("combo-ko") == true)
        }
    }

    @Test("finding 3: pipeline judges the chain end with the detection latency (hit 1.97 s later continues)")
    func pipelineChainLatency() throws {
        var s = SlapperSettings()
        s.slap.packID = "combo"
        s.slap.cooldown = 0.3
        let rig = Rig(settings: s, name: "lat")
        try rig.load("combo", settings: s)
        // 800 Hz samples: gravity + impulses at the hit times (damped 150 Hz, 1 g).
        var times = (0..<9).map { 1001.0 + Double($0) * 0.5 }
        times.append(times[8] + 1.97)
        var counts: [Int] = []
        var k = 0
        let end = times[9] + 3
        while 1000.0 + Double(k) / 800 < end {
            let t = 1000.0 + Double(k) / 800
            var a = SIMD3<Double>(0.075, 0.004, -1.006)
            for h in times where t >= h - 1e-9 && t - h < 0.25 {
                let r = t - h
                let amp: Double = exp(-r / 0.02) * cos(2 * Double.pi * 150 * r)
                let dir = SIMD3<Double>(0.2, 0.1, 0.975)
                a += dir * amp
            }
            rig.clock.now = t + 0.001
            let sample = IMUSample(t: t, x: a.x, y: a.y, z: a.z, seq: UInt16(truncatingIfNeeded: k))
            rig.queue.sync { rig.pipeline.handle(sample) }
            k += 1
        }
        rig.queue.sync {}
        for o in rig.outcomes.all { if case .accepted(_, let m) = o { counts.append(m.comboCount) } }
        let ends = rig.log.split(separator: "\n").filter { $0.contains("combo chain ended") }
        print("LATENCY counts=\(counts)\n" + ends.joined(separator: "\n"))
        #expect(counts == Array(1...10))
        #expect(ends.count == 1 && ends.first?.contains("ko=true") == true)
    }

    @Test("finding 7: picker rows have their own emoji and description; voice → effect → combo order")
    func pickerRows() {
        let packs = PackListLogic.slapPacks(library().summaries, settings: SlapperSettings())
        for p in packs { print("ROW id=\(p.id) cat=\(p.category) symbol=\(p.symbol ?? "-") name=\(p.name) desc=\(p.description ?? "-")") }
        #expect(packs.count == 10)
        #expect(packs.allSatisfy { $0.description != nil && $0.symbol != nil })
        #expect(Set(packs.compactMap(\.description)).count == packs.count)
        #expect(Set(packs.compactMap(\.symbol)).count == packs.count)
        let ranks = packs.map { [PackCategory.voice: 0, .effect: 1, .combo: 2][$0.category] ?? 9 }
        #expect(ranks == ranks.sorted())
    }

    @Test("finding 9: a combo override on a pack without combo clips shows what really plays")
    func comboOverrideShownAsTiered() throws {
        let lib = library()
        var s = SlapperSettings()
        PackListLogic.setPlayMode(.combo, packID: "whiny", in: &s)
        let summary = try #require(lib.summary(id: "whiny"))
        let pack = try lib.pack(id: "whiny")
        let planner = SlapPlanner(pack: pack, options: SlapPlannerOptions(settings: s, packID: "whiny", pack: pack), seed: 1)
        let ui = PackListLogic.effectivePlayMode(for: summary, settings: s)
        let note = PackListLogic.playModeFallbackNote(for: summary, settings: s)
        print("OVERRIDE whiny→combo: UI=\(ui) planner=\(planner.resolvedPlayMode) note=\(note ?? "-") supported=\(PackListLogic.supportedPlayModes(for: summary))")
        #expect(ui == planner.resolvedPlayMode)
        #expect(note != nil)
        #expect(!PackListLogic.supportedPlayModes(for: summary).contains(.combo))
        // Rendered 音效包 tab.
        let m = SlapperModel(store: MemoryKeyValueStore(), muted: true, logFileURL: URL(fileURLWithPath: "/dev/null"))
        m.packs = lib.summaries
        m.update { PackListLogic.setPlayMode(.combo, packID: "whiny", in: &$0) }
        SettingsNavigation.shared.tab = .packs
        let h = RenderHarness(SettingsRootView(model: m, loginItem: LoginItemController()), size: CGSize(width: 560, height: 2600))
        let text = h.allText()
        let fallback = "會改用「\(L10n.playMode(.tiered))」播放"
        let notCombo = "播報員和螢幕閃光只在「連擊」播放方式使用。"
        print("UI: notCombo caption=\(text.contains(notCombo)) fallback note=\(text.contains(fallback)) emoji row=\(text.contains("嘆氣、撒嬌"))")
        #expect(text.contains(notCombo))
        #expect(text.contains(fallback))
        #expect(!text.contains("連擊升級時喊出階級"))      // no 連擊 section for a pack that cannot play 連擊
        h.snapshot("packs-whiny-combo-override")
    }

    @Test("finding 10: 歸零 asks first (menu panel inline; 一般 tab alert)")
    func counterResetNeedsConfirmation() {
        let store = MemoryKeyValueStore()
        store.set(1234, forKey: "slapCount")
        let m = SlapperModel(store: store, muted: true, logFileURL: URL(fileURLWithPath: "/dev/null"))
        let h = RenderHarness(MenuPanelV2(model: m), size: CGSize(width: 320, height: 640))
        let first = h.press("歸零")
        let afterFirst = m.lifetimeSlaps
        let asked = h.allText().contains("這個動作無法復原")
        let confirmed = h.press("確定歸零")
        print("COUNTER menu: press1=\(first) after=\(afterFirst) asked=\(asked) confirm=\(confirmed) final=\(m.lifetimeSlaps) stored=\(store.integer(forKey: "slapCount"))")
        #expect(first && afterFirst == 1234 && asked)
        #expect(confirmed && m.lifetimeSlaps == 0 && store.integer(forKey: "slapCount") == 0)

        let store2 = MemoryKeyValueStore()
        store2.set(77, forKey: "slapCount")
        let m2 = SlapperModel(store: store2, muted: true, logFileURL: URL(fileURLWithPath: "/dev/null"))
        SettingsNavigation.shared.tab = .general
        let g = RenderHarness(SettingsRootView(model: m2, loginItem: LoginItemController()), size: CGSize(width: 560, height: 900))
        let pressed = g.press("歸零")
        print("COUNTER general: press=\(pressed) after=\(m2.lifetimeSlaps)")
        #expect(pressed && m2.lifetimeSlaps == 77)
    }

    @Test("finding 11: combo pack + cooldown > 2 s shows the warning and the fix button works")
    func cooldownWarning() {
        let m = SlapperModel(store: MemoryKeyValueStore(), muted: true, logFileURL: URL(fileURLWithPath: "/dev/null"))
        m.packs = library().summaries
        m.update { $0.slap.packID = "combo"; $0.slap.cooldown = 2.5 }
        SettingsNavigation.shared.tab = .packs
        let h = RenderHarness(SettingsRootView(model: m, loginItem: LoginItemController()), size: CGSize(width: 560, height: 2600))
        let shown = h.allText().contains("連擊不會累積")
        let pressed = h.press("改成 1.0 秒")
        print("COOLDOWN warning shown=\(shown) button=\(pressed) cooldown now=\(m.settings.slap.cooldown)")
        h.snapshot("packs-combo-cooldown-warning")
        #expect(shown && pressed && m.settings.slap.cooldown == 1.0)
        m.update { $0.slap.cooldown = 2.0 }
        h.settle()
        #expect(!h.allText().contains("連擊不會累積"))
    }

    @Test("finding 12: no 閃屏 left in the 音效包 tab")
    func terminology() {
        let m = SlapperModel(store: MemoryKeyValueStore(), muted: true, logFileURL: URL(fileURLWithPath: "/dev/null"))
        m.packs = library().summaries
        m.update { $0.slap.packID = "combo"; $0.slap.comboFlash = true }
        SettingsNavigation.shared.tab = .packs
        let h = RenderHarness(SettingsRootView(model: m, loginItem: LoginItemController()), size: CGSize(width: 560, height: 2600))
        let text = h.allText()
        print("TERMS: 閃屏=\(text.contains("閃屏")) 螢幕閃光=\(text.contains("螢幕閃光")) 閃光強度=\(text.contains("閃光強度")) 連擊（格鬥遊戲風）=\(text.contains("連擊（格鬥遊戲風）"))")
        #expect(!text.contains("閃屏") && text.contains("螢幕閃光") && text.contains("閃光強度"))
        h.snapshot("packs-real-library")
    }
}
