// LogicTests.swift — A-ui: UI decisions (UI/UILogic.swift) on settings and pack summaries.
import AppKit
import Foundation
import Testing
@testable import Slapper
import SlapCore

func summary(_ id: String, category: PackCategory = .voice, mode: PlayMode = .random, keys: [String] = ["slap"],
             source: PackSource = .builtIn, warning: String? = nil, symbol: String? = nil, description: String? = nil,
             files: Int = 20) -> PackSummary {
    PackSummary(id: id, name: id.capitalized, description: description, symbol: symbol, category: category,
                playMode: mode, keys: keys, fileCount: files, source: source,
                directory: URL(fileURLWithPath: "/tmp/packs/\(id)", isDirectory: true), contentWarning: warning,
                formatVersion: 2)
}

@Suite("A-ui slider math")
struct SliderMathTests {
    @Test("quantize snaps, clamps and cleans")
    func quantize() {
        let c = SliderSpec.cooldown, step = SliderSpec.cooldownStep
        #expect(SliderMath.quantize(1.0, step: step, in: c) == 1.0)
        #expect(SliderMath.quantize(1.02, step: step, in: c) == 1.0)
        #expect(SliderMath.quantize(1.03, step: step, in: c) == 1.05)
        #expect(SliderMath.quantize(0.25000000000000006, step: step, in: c) == 0.25)
        #expect(SliderMath.quantize(0, step: step, in: c) == 0.1)
        #expect(SliderMath.quantize(9, step: step, in: c) == 3.0)
        #expect(SliderMath.quantize(.nan, step: step, in: c) == 0.1)
        #expect(SliderMath.quantize(-.infinity, step: step, in: c) == 0.1)
        #expect(SliderMath.quantize(0.333, step: 0, in: 0...1) == 0.333)
        // Sensitivity: every M1 anchor is reachable exactly.
        for p in SensitivityPreset.allCases {
            #expect(SliderMath.quantize(p.sliderPosition + 0.004, step: SliderSpec.sensitivityStep,
                                        in: SliderSpec.sensitivity) == p.sliderPosition)
        }
    }

    @Test("dragging across the cooldown range writes a bounded number of values")
    func boundedWrites() {
        var values = Set<Double>()
        for i in 0...10_000 {
            values.insert(SliderMath.quantize(0.1 + 2.9 * Double(i) / 10_000, step: SliderSpec.cooldownStep, in: SliderSpec.cooldown))
        }
        #expect(values.count == 59)        // 0.10, 0.15 … 3.00
        #expect(values.min() == 0.1 && values.max() == 3.0)
    }

    @Test("slider ranges contain the v2 defaults and match the settings contract")
    func ranges() {
        let d = SlapperSettings()
        #expect(SliderSpec.cooldown.contains(d.slap.cooldown))
        #expect(SliderSpec.cooldown == 0.1...3.0)
        #expect(SliderSpec.sensitivity.contains(d.slap.sensitivity))
        #expect(SliderSpec.volume.contains(d.general.masterVolume))
        #expect(SliderSpec.flashStrength.contains(d.slap.comboFlashStrength))
        #expect(SliderSpec.packGain == 0...2)
    }
}

@Suite("A-ui pack logic")
struct PackLogicTests {
    let packs = [
        summary("whiny", mode: .tiered, keys: ["slap", "slap.punch", "slap.slap", "slap.tap"]),
        summary("scream"),
        summary("combo", category: .combo, mode: .combo, keys: ["combo.hit.heavy", "combo.hit.light", "combo.tier1"]),
        summary("lid", category: .event, keys: ["lid.close", "lid.open"]),
        summary("creak", category: .event, keys: ["lid.creak"]),
        summary("alarm", category: .alarm, keys: ["alarm.siren1", "slap"]),
        summary("custom-mine", category: .custom, source: .user, warning: "大聲"),
        summary("custom-events", category: .custom, keys: ["usb.attach"], source: .user),
    ]

    @Test("slap picker lists slap-capable non-event packs, hidden ones only when selected")
    func slapPicker() {
        var s = SlapperSettings()
        // A-fix order: shipped before imported, voice → effect → combo → custom, then by name ("Scream" < "Whiny").
        #expect(PackListLogic.slapPacks(packs, settings: s).map(\.id) == ["scream", "whiny", "combo", "custom-mine"])
        #expect(PackListLogic.otherPacks(packs, settings: s).map(\.id) == ["lid", "creak", "alarm", "custom-events"])
        s.packs.hiddenPackIDs = ["scream", "whiny"]
        s.slap.packID = "whiny"
        #expect(PackListLogic.slapPacks(packs, settings: s).map(\.id) == ["whiny", "combo", "custom-mine"])
        #expect(PackListLogic.hiddenSlapPacks(packs, settings: s).map(\.id) == ["scream"])
    }

    @Test("effective play mode: global override > per-pack override > pack")
    func effectiveMode() {
        let scream = packs[1]
        var s = SlapperSettings()
        #expect(PackListLogic.effectivePlayMode(for: scream, settings: s) == .random)
        PackListLogic.setPlayMode(.escalation, packID: "scream", in: &s)
        #expect(PackListLogic.effectivePlayMode(for: scream, settings: s) == .escalation)
        #expect(PackListLogic.effectivePlayMode(for: packs[0], settings: s) == .tiered)
        s.slap.playModeOverride = .forceOrdered
        #expect(PackListLogic.effectivePlayMode(for: scream, settings: s) == .forceOrdered)
        #expect(PackListLogic.effectivePlayMode(for: packs[0], settings: s) == .forceOrdered)
    }

    @Test("override edits keep the dictionary clean")
    func overrides() {
        var s = SlapperSettings()
        PackListLogic.setPlayMode(.escalation, packID: "scream", in: &s)
        PackListLogic.setGain(1.5, packID: "scream", in: &s)
        #expect(s.packs.overrides["scream"]?.playMode == .escalation)
        #expect(s.packs.overrides["scream"]?.gain == 1.5)
        #expect(PackListLogic.gain(packID: "scream", settings: s) == 1.5)
        PackListLogic.setPlayMode(nil, packID: "scream", in: &s)
        #expect(s.packs.overrides["scream"]?.playMode == nil)
        #expect(s.packs.overrides["scream"]?.gain == 1.5)
        PackListLogic.setGain(1.0, packID: "scream", in: &s)        // 100 % = no override
        #expect(s.packs.overrides["scream"] == nil)
        #expect(s.packs.overrides.isEmpty)
        PackListLogic.setGain(9, packID: "whiny", in: &s)
        #expect(s.packs.overrides["whiny"]?.gain == 2)
        PackListLogic.setGain(.nan, packID: "whiny", in: &s)
        #expect(s.packs.overrides["whiny"] == nil)
        #expect(PackListLogic.gain(packID: "whiny", settings: s) == 1)
    }

    @Test("hide / unhide is idempotent")
    func hidden() {
        var s = SlapperSettings()
        PackListLogic.setHidden(true, packID: "goat", in: &s)
        PackListLogic.setHidden(true, packID: "goat", in: &s)
        #expect(s.packs.hiddenPackIDs == ["goat"])
        PackListLogic.setHidden(false, packID: "goat", in: &s)
        #expect(s.packs.hiddenPackIDs.isEmpty)
    }

    @Test("content warning needs one confirmation per pack")
    func warnings() {
        var s = SlapperSettings()
        let warned = packs[6]
        #expect(PackListLogic.needsWarning(warned, settings: s))
        #expect(!PackListLogic.needsWarning(packs[0], settings: s))
        #expect(!PackListLogic.needsWarning(summary("blank", warning: "  \n"), settings: s))
        s.general.acknowledgedPackWarnings = ["custom-mine"]
        #expect(!PackListLogic.needsWarning(warned, settings: s))
    }

    @Test("only imported packs can be removed")
    func removal() {
        #expect(PackListLogic.canRemove(packs[6]))
        #expect(!PackListLogic.canRemove(packs[0]))
        #expect(!PackListLogic.canRemove(summary("dev", source: .development)))
    }

    @Test("suggested import names")
    func importNames() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aui-import-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("我的貓", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = folder.appendingPathComponent("slap-punch_03.wav"), b = folder.appendingPathComponent("meow.mp3")
        try Data().write(to: a)
        try Data().write(to: b)
        // A folder URL without a trailing slash is still recognised as a folder.
        #expect(PackListLogic.suggestedImportName(for: [URL(fileURLWithPath: folder.path)]) == "我的貓")
        #expect(PackListLogic.suggestedImportName(for: [a]) == "slap-punch_03")
        #expect(PackListLogic.suggestedImportName(for: [a, b]) == "我的貓")
        #expect(PackListLogic.suggestedImportName(for: [a, root.appendingPathComponent("x.wav")]) == "自訂音效")
        #expect(PackListLogic.suggestedImportName(for: []) == "自訂音效")
    }

    @Test("pack symbols: emoji vs SF Symbol, category defaults exist")
    @MainActor
    func symbols() {
        #expect(PackListLogic.looksLikeSFSymbol("hand.raised.fill"))
        #expect(PackListLogic.looksLikeSFSymbol("figure.boxing"))
        #expect(!PackListLogic.looksLikeSFSymbol("🐐"))
        #expect(!PackListLogic.looksLikeSFSymbol("👊"))
        #expect(!PackListLogic.looksLikeSFSymbol(""))
        for c in PackCategory.allCases {
            let name = PackListLogic.defaultSymbol(for: c)
            #expect(Symbols.exists(name), "missing SF Symbol \(name)")
        }
        #expect(!Symbols.exists("definitely.not.a.symbol"))
        #expect(Symbols.resolved("definitely.not.a.symbol") == "hand.raised")
        #expect(Symbols.resolved("definitely.not.a.symbol", fallback: "circle") == "circle")
    }
}

@Suite("A-ui menu bar, onboarding flow, notices")
struct FlowTests {
    @Test("menu-bar display choices: count, angle (phase B) and icon only; no angle without a lid sensor")
    func menuBarChoices() {
        #expect(MenuBarDisplayChoices.including(.slapCount) == [.slapCount, .lidAngle, .iconOnly])
        #expect(MenuBarDisplayChoices.including(.iconOnly) == [.slapCount, .lidAngle, .iconOnly])
        #expect(MenuBarDisplayChoices.choices(current: .slapCount, lidSensorAvailable: false) == [.slapCount, .iconOnly])
        #expect(MenuBarDisplayChoices.choices(current: .lidAngle, lidSensorAvailable: false) == [.slapCount, .lidAngle, .iconOnly])
    }

    @Test("onboarding pages map to model steps and back")
    func pages() {
        #expect(OnboardingFlow.page(step: .welcome, reminderShown: false) == .welcome)
        #expect(OnboardingFlow.page(step: .welcome, reminderShown: true) == .reminder)
        #expect(OnboardingFlow.page(step: .intent, reminderShown: true) == .intent)
        #expect(OnboardingFlow.page(step: .slapTest, reminderShown: false) == .slapTest)
        #expect(OnboardingFlow.page(step: .done, reminderShown: false) == .done)
        for page in OnboardingPage.allCases {
            let step = OnboardingFlow.step(for: page)
            #expect(OnboardingFlow.page(step: step, reminderShown: page == .reminder) == page)
        }
        #expect(OnboardingFlow.next(after: .welcome) == .reminder)
        #expect(OnboardingFlow.next(after: .reminder) == .intent)
        #expect(OnboardingFlow.next(after: .intent) == .slapTest)
        #expect(OnboardingFlow.next(after: .slapTest) == .done)
        #expect(OnboardingFlow.next(after: .done) == nil)
        #expect(OnboardingFlow.previous(before: .welcome) == nil)
        #expect(OnboardingFlow.previous(before: .intent) == .reminder)
    }

    @Test("onboarding re-run: the intent follows the current switches; 防盜 skips the slap test")
    func intentFlow() {
        #expect(OnboardingFlow.intent(slapOn: true, antiTheftOn: true) == .both)
        #expect(OnboardingFlow.intent(slapOn: false, antiTheftOn: true) == .antiTheft)
        #expect(OnboardingFlow.intent(slapOn: true, antiTheftOn: false) == .slap)
        #expect(OnboardingFlow.intent(slapOn: false, antiTheftOn: false) == .slap)
        var s = SlapperSettings()
        #expect(!OnboardingFlow.isRerun(settings: s))
        #expect(OnboardingFlow.preselectedIntent(settings: s) == .slap)
        s.general.onboardingIntent = .both                  // first run: the stored intent (if any)
        #expect(OnboardingFlow.preselectedIntent(settings: s) == .both)
        s.general.onboardingCompletedVersion = 1            // re-run: the switches, not the stored intent
        s.slap.enabled = false
        s.antiTheft.enabled = true
        #expect(OnboardingFlow.isRerun(settings: s))
        #expect(OnboardingFlow.preselectedIntent(settings: s) == .antiTheft)
        s.slap.enabled = true
        #expect(OnboardingFlow.preselectedIntent(settings: s) == .both)
        #expect(OnboardingFlow.next(after: .intent, intent: .antiTheft) == .done)
        #expect(OnboardingFlow.next(after: .intent, intent: .both) == .slapTest)
        #expect(OnboardingFlow.next(after: .intent, intent: .slap) == .slapTest)
        #expect(OnboardingFlow.next(after: .reminder, intent: .antiTheft) == .intent)
        #expect(OnboardingFlow.next(after: .done, intent: .antiTheft) == nil)
    }

    @Test("content-warning line only when some pack has a warning")
    func contentWarningLine() {
        #expect(!OnboardingFlow.hasContentWarnings([summary("whiny"), summary("blank", warning: "  ")]))
        #expect(OnboardingFlow.hasContentWarnings([summary("whiny"), summary("loud", warning: "很大聲")]))
        #expect(!OnboardingFlow.hasContentWarnings([]))
    }

    @Test("onboarding shows on first launch unless SLAPPER_SKIP_ONBOARDING")
    func shouldShow() {
        var s = SlapperSettings()
        #expect(OnboardingFlow.shouldShow(settings: s, environment: [:]))
        #expect(!OnboardingFlow.shouldShow(settings: s, environment: ["SLAPPER_SKIP_ONBOARDING": "1"]))
        #expect(!OnboardingFlow.shouldShow(settings: s, environment: ["SLAPPER_SKIP_ONBOARDING": "YES"]))
        #expect(OnboardingFlow.shouldShow(settings: s, environment: ["SLAPPER_SKIP_ONBOARDING": "0"]))
        s.general.onboardingCompletedVersion = 1
        #expect(!OnboardingFlow.shouldShow(settings: s, environment: [:]))
        #expect(OnboardingFlow.currentVersion == 1)
    }

    @Test("slap test passes on the first hit; meter math")
    func slapTest() {
        var t = SlapTestState()
        #expect(!OnboardingFlow.slapTestPassed(t))
        t.detectedHits = 1
        #expect(OnboardingFlow.slapTestPassed(t))
        #expect(OnboardingFlow.meterFraction(0.75, fullScale: 1.5) == 0.5)
        #expect(OnboardingFlow.meterFraction(9, fullScale: 1.5) == 1)
        #expect(OnboardingFlow.meterFraction(-1, fullScale: 1.5) == 0)
        #expect(OnboardingFlow.meterFraction(.nan, fullScale: 1.5) == 0)
        #expect(OnboardingFlow.meterFraction(1, fullScale: 0) == 0)
        #expect(OnboardingFlow.meterFullScale(threshold: 0.25) == 1.5)
        #expect(OnboardingFlow.meterFullScale(threshold: 1.1) == 1.1 * 3)
        #expect(OnboardingFlow.meterFullScale(threshold: .nan) == 1.5)
    }

    @Test("notices: errors first, stable order, symbols exist")
    @MainActor
    func notices() {
        let n = [AppNotice(id: "a", kind: .info, text: "i1"), AppNotice(id: "b", kind: .error, text: "e1"),
                 AppNotice(id: "c", kind: .warning, text: "w1"), AppNotice(id: "d", kind: .info, text: "i2"),
                 AppNotice(id: "e", kind: .error, text: "e2")]
        #expect(NoticeStyle.sorted(n).map(\.id) == ["b", "e", "c", "a", "d"])
        for k in [AppNotice.Kind.info, .warning, .error] {
            #expect(Symbols.exists(NoticeStyle.symbol(k)))
        }
        for tab in SettingsTab.allCases { #expect(Symbols.exists(tab.symbol), "\(tab.symbol)") }
    }
}
