// V2ContractTests.swift — the v2 integration contract (docs/ARCHITECTURE.md). Two kinds of checks:
//   1. compile-time: every stubbed v2 API is referenced with its exact signature inside closures that are never
//      executed, so changing a signature breaks this file on purpose;
//   2. runtime: the parts of the contract that are real data (defaults, Codable, constants) behave as documented.
// Plain `import SlapCore` on purpose: only public declarations are visible here.
import Foundation
import Testing
import SlapCore

private func sendable<T: Sendable>(_: T.Type) {}
private func codable<T: Codable & Equatable>(_: T.Type) {}

@Suite("v2 contract")
struct V2ContractTests {
    // MARK: Compile-time signatures (closures are never called: the bodies are stubs until phases A–C)

    @Test("stubbed v2 APIs keep their signatures")
    func signatures() {
        // Settings
        let _: (SlapperSettings) -> Data? = SettingsCodecV2.encode
        let _: (Data?) -> SlapperSettings = SettingsCodecV2.decode
        let _: (Data?, AppSettings?) -> (settings: SlapperSettings, migrated: Bool) = SettingsCodecV2.load(v2Data:v1:)
        let _: (AppSettings) -> SlapperSettings = SettingsMigration.migrate
        _ = { (s: SlapperSettings) -> SlapperSettings in s.sanitized() }
        _ = { (s: SlapperSettings) -> SlapperSettings in s.resetAll() }

        // Detection
        let _: (Double) -> DetectorConfig = SensitivityScale.detectorConfig(slider:)
        let _: (Double) -> VotingConfig = SensitivityScale.votingConfig(slider:)
        let _: (Double, DetectorEngine) -> Double = SensitivityScale.thresholdG(slider:engine:)
        let _: (Double) -> SensitivityPreset = SensitivityScale.nearestPreset(slider:)
        let _: (VotingConfig) -> VotingImpactDetector = VotingImpactDetector.init(config:)
        _ = { (d: any ImpactDetecting, s: IMUSample) -> ImpactEvent? in d.process(s) }
        _ = { (d: VotingImpactDetector) -> [Bool] in d.lastVotes }

        // Packs
        let _: ([String: String], URL?, URL) -> [PackRoot] = PackLibrary.defaultRoots(environment:bundleResourceURL:applicationSupport:)
        let _: (URL) -> URL = PackLibrary.userPacksDirectory(applicationSupport:)
        let _: (String) -> Bool = PackLibrary.isValidPackID
        let _: ([PackRoot]) -> PackLibrary = PackLibrary.init(roots:)
        _ = { (l: inout PackLibrary) -> [PackLoadIssue] in l.rescan() }
        _ = { (l: PackLibrary) throws -> SoundPack in try l.pack(id: "x") }
        _ = { (l: PackLibrary) -> (PackSummary?, String?, [PackSummary]) in (l.summary(id: "x"), l.resolveSlapPackID("x"), l.summaries) }
        _ = { (p: SoundPack) throws -> (PlayMode, Int, Bool, [String]) in
            try p.validateV2(); return (p.effectivePlayMode, p.formatVersion, p.isLoop("lid.creak"), p.keys)
        }
        let _: ([String: SoundPack], [String]) -> SoundResolver = SoundResolver.init(packs:eventPackFallback:)
        _ = { (r: SoundResolver) -> SoundResolution? in
            r.resolve(.packDefault, defaultKey: EventKey.usbAttach, modePackID: "usb", allowVoiceClips: true)
        }
        let _: (String, Bool) -> [String] = SoundResolver.fallbackKeys(for:allowVoiceClips:)
        let _: (String) -> String? = PackImportPlanner.groupKey(forFileName:)
        let _: ([URL], String, Set<String>) -> PackImportPlan = PackImportPlanner.plan(items:suggestedName:existingIDs:)
        let _: (String, Set<String>) -> String = PackImportPlanner.makePackID(name:existing:)

        // Play modes
        let _: (EscalationConfig) -> EscalationTracker = EscalationTracker.init(config:)
        _ = { (e: inout EscalationTracker) -> (Double, Int, Double) in
            (e.registerHit(at: 0), e.level(count: 10, cooldown: 1), e.score(at: 1))
        }
        let _: (ComboConfig) -> ComboTracker = ComboTracker.init(config:)
        _ = { (c: inout ComboTracker) -> (ComboStep, ComboStep?) in (c.registerHit(at: 0), c.chainEnded(at: 3)) }
        let _: (SoundPack, SlapPlannerOptions, UInt64?) -> SlapPlanner = SlapPlanner.init(pack:options:seed:)
        _ = { (p: inout SlapPlanner, e: ImpactEvent) -> (SlapPlan, SlapPlan?, SlapPlan) in
            (p.plan(for: e), p.tick(now: 0), p.preview())
        }

        // Arbiter + energy
        let _: (ArbiterConfig, Double) -> EventArbiter = EventArbiter.init(config:launchedAt:)
        _ = { (a: inout EventArbiter, e: SlapEvent) -> (ArbiterVerdict, String?) in
            a.note(e, now: 0); a.setAlarmActive(false, now: 0)
            return (a.admit(e, priority: .impact, now: 0), a.impactSuppression(at: 0))
        }
        let _: (SlapperSettings, SystemContext) -> AccelRequirement = EnergyPolicy.accel
        let _: (SlapperSettings, SystemContext) -> LidRequirement = EnergyPolicy.lid
        let _: (SlapperSettings, Bool) -> Double = EnergyPolicy.audioIdleSuspend(_:onExternalPower:)
        let _: (SystemContext) -> Bool = EnergyPolicy.overlaysAllowed

        // Lid
        let _: (LidMotionConfig) -> LidMotionEstimator = LidMotionEstimator.init(config:)
        _ = { (m: inout LidMotionEstimator) -> (LidReading, Bool) in (m.ingest(angle: 100, at: 0), m.isMoving(at: 0)) }
        let _: (LidOpenCloseConfig, Double?) -> LidOpenCloseDetector = LidOpenCloseDetector.init(config:initialAngle:)
        _ = { (d: inout LidOpenCloseDetector, r: LidReading) -> [(LidTransition, LidTriggerSource)?] in
            [d.ingest(r), d.clamshell(closed: true, at: 0)]
        }
        let _: (CreakConfig) -> CreakModel = CreakModel.init(config:)
        _ = { (c: inout CreakModel, r: LidReading) -> CreakTarget in c.update(r, dt: 0.033) }

        // USB + power
        let _: (String?) -> Bool = USBIdentity.isPlausibleSerial
        let _: (USBDeviceInfo) -> String = USBIdentity.key
        let _: (USBDeviceInfo) -> USBMatch = USBIdentity.learnedMatch(for:)
        let _: (USBDeviceInfo) -> USBDeviceCategory? = USBCategorizer.categorize
        let _: (USBCoalescerConfig) -> USBBurstCoalescer = USBBurstCoalescer.init(config:)
        _ = { (c: inout USBBurstCoalescer, d: USBDeviceInfo) -> ([USBBurst], Double?) in
            c.add(.attached, d, at: 0); return (c.due(at: 1), c.nextDeadline)
        }
        let _: (USBMatch, USBDeviceInfo) -> Int? = USBRuleEngine.score
        let _: (USBBurst, USBModeSettings) -> USBRuleMatch? = USBRuleEngine.decide(_:settings:)
        _ = { (p: inout PowerEdgeDetector, s: PowerSourceSnapshot) -> (PowerEdge, PowerAdapterInfo?)? in p.ingest(s, at: 0) }
        let _: (ChargerMatch, PowerAdapterInfo?) -> Bool = ChargerRuleEngine.matches
        let _: (PowerEdge, PowerAdapterInfo?, PowerModeSettings) -> (SoundRef, Double) = ChargerRuleEngine.sound(for:adapter:settings:)

        // Anti-Theft
        let _: (AntiTheftConfig, Bool) -> AntiTheftMachine = AntiTheftMachine.init(config:enabled:)
        _ = { (m: inout AntiTheftMachine) -> ([AntiTheftAction], Double?) in (m.handle(.screenLocked, at: 0), m.nextDeadline) }
        let _: (Double) -> TamperConfig = TamperConfig.init(sensitivity:)
        _ = { (t: inout TamperDetector, s: IMUSample, r: LidReading) -> [TamperReason?] in
            t.rebaseline(at: 0); return [t.ingest(s), t.ingestLid(r)]
        }

        // Visual models
        let _: (MotionCuesSettings, UInt64) -> MotionCueModel = MotionCueModel.init(settings:seed:)
        _ = { (m: inout MotionCueModel, s: IMUSample) -> (MotionCueFrame, Bool, Bool) in
            m.ingest(s); m.recenter(); return (m.step(dt: 1.0 / 60), m.isSettled, m.isActive)
        }
        let _: (LidEffectsSettings, Double) -> LidEffectModel = LidEffectModel.init(settings:closedAngle:)
        let _: (Double, Double, Double) -> Double = LidEffectModel.progress(angle:engageAngle:closedAngle:)
        _ = { (m: inout LidEffectModel) -> (LidEffectFrame, Bool) in (m.update(angle: 40, dt: 1.0 / 60), m.isVisible) }

        // Debug
        let _: (String) -> DebugEventScript = DebugEventScript.parse
    }

    @Test("v2 contract types are Sendable / Codable")
    func conformances() {
        codable(SlapperSettings.self); sendable(SlapperSettings.self)
        codable(SoundRef.self); sendable(SoundRef.self)
        codable(EscalationConfig.self); codable(ComboConfig.self)
        codable(USBDeviceInfo.self); codable(USBDeviceRule.self); codable(ChargerRule.self)
        codable(PowerSourceSnapshot.self)
        sendable(SlapEvent.self); sendable(PlannedSound.self); sendable(SlapPlan.self); sendable(USBBurst.self)
        sendable(PackLibrary.self); sendable(SoundResolver.self); sendable(EventArbiter.self)
        sendable(AntiTheftMachine.self); sendable(MotionCueModel.self); sendable(LidEffectModel.self)
    }

    // MARK: Runtime: real data parts of the contract

    @Test("fresh-install defaults match docs/ARCHITECTURE.md §6")
    func defaults() {
        let s = SlapperSettings()
        #expect(s.schemaVersion == 2)
        #expect(s.slap.enabled && s.slap.sensitivity == 0.25 && s.slap.cooldown == 1.0)
        #expect(s.slap.packID == "whiny" && s.slap.comboFlash == false && s.slap.comboAnnouncer)
        #expect(s.general.masterVolume == 0.8 && s.general.dynamicVolume && s.general.menuBarDisplay == .slapCount)
        #expect(!s.usb.enabled && s.usb.packID == "usb")
        #expect(!s.lid.creakEnabled && !s.lid.openCloseEnabled && s.lid.closeTriggerAngle > s.lid.openTriggerAngle)
        #expect(!s.power.enabled && !s.antiTheft.enabled && !s.motionCues.enabled && !s.lidEffects.enabled)
        #expect(!s.antiTheft.keepAwakeLidClosed && !s.antiTheft.selfieEnabled)
        // UX pass: four added switches, all on by default (existing behaviour unchanged).
        #expect(s.antiTheft.playArmCues && s.antiTheft.motionTriggers && s.usb.playOnAttach && s.usb.playOnDetach)
        #expect(s.advanced.reportIntervalUS == 1250 && s.advanced.detectorEngine == .jerk)
    }

    @Test("settings round-trip through JSON (synthesized Codable)")
    func settingsRoundTrip() throws {
        var s = SlapperSettings()
        var rule = USBDeviceRule()
        rule.name = "隨身碟"
        rule.match.vendorID = 0x0781
        rule.attach = .file(packID: "custom-x", file: "a.caf")
        rule.detach = .none
        s.usb.rules = [rule]
        s.lid.openSound = .pack(id: "lid", key: nil)
        s.slap.playModeOverride = .escalation
        let data = try JSONEncoder().encode(s)
        #expect(try JSONDecoder().decode(SlapperSettings.self, from: data) == s)
    }

    @Test("rule elements decode leniently (missing fields keep defaults)")
    func lenientRules() throws {
        let json = #"{"name":"滑鼠","match":{"vendorID":1133}}"#
        let rule = try JSONDecoder().decode(USBDeviceRule.self, from: Data(json.utf8))
        #expect(rule.name == "滑鼠" && rule.match.vendorID == 1133 && rule.attach == .packDefault && rule.enabled)
        let charger = try JSONDecoder().decode(ChargerRule.self, from: Data(#"{"volume":0.5}"#.utf8))
        #expect(charger.volume == 0.5 && charger.connect == .packDefault)
    }

    @Test("M1 presets sit at fixed slider anchors")
    func sliderAnchors() {
        #expect(SensitivityPreset.allCases.map(\.sliderPosition) == [0, 0.25, 0.5, 0.75, 1])
    }

    @Test("pack format v2: optional fields decode, absent fields default, combo/escalation are lenient")
    func packFormat() throws {
        let v1 = #"{"id":"a","name":"A","groups":{"slap":{"files":["x.caf"]}}}"#
        let m1 = try JSONDecoder().decode(SoundPackManifest.self, from: Data(v1.utf8))
        #expect(m1.formatVersion == nil && m1.playMode == nil && m1.combo == nil && m1.groups["slap"]?.loop == nil)
        #expect(PlayMode.inferred(for: m1) == .random)

        let v2 = #"""
        {"formatVersion":2,"id":"c","name":"C","playMode":"combo","category":"combo",
         "combo":{"chainWindow":1.5,"heavyFromTier":null},"escalation":{},
         "groups":{"combo.hit.light":{"files":["h.caf"]},"lid.creak":{"files":["l.caf"],"loop":true}}}
        """#
        let m2 = try JSONDecoder().decode(SoundPackManifest.self, from: Data(v2.utf8))
        #expect(m2.playMode == .combo && m2.category == .combo && m2.groups["lid.creak"]?.loop == true)
        #expect(m2.combo?.chainWindow == 1.5 && m2.combo?.heavyFromTier == nil && m2.combo?.tierThresholds.count == 8)
        #expect(m2.escalation == EscalationConfig())
        #expect(PlayMode.inferred(for: m2) == .combo)

        var tiered = m1
        tiered.groups["slap.punch"] = SoundGroup(files: ["p.caf"])
        #expect(PlayMode.inferred(for: tiered) == .tiered)
    }

    @Test("a v2 manifest still loads through the M1 SoundPack validator")
    func v2ManifestLoadsInM1() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("v2contract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("RIFF".utf8).write(to: dir.appendingPathComponent("x.caf"))
        let json = #"{"formatVersion":2,"id":"e","name":"E","playMode":"escalation","escalation":{"halfLife":20},"groups":{"slap":{"files":["x.caf"],"loop":false}}}"#
        try Data(json.utf8).write(to: dir.appendingPathComponent("manifest.json"))
        let pack = try SoundPack(directory: dir)
        #expect(pack.manifest.escalation?.halfLife == 20 && pack.manifest.escalation?.resetAfter == 300)
        #expect(pack.urls(for: EventKey.slap(.tap)).count == 1)
    }

    @Test("v2 event keys match the built-in pack conventions")
    func eventKeys() {
        #expect([EventKey.comboHit(.tap), EventKey.comboHit(.slap), EventKey.comboHit(.punch)]
                == ["combo.hit.light", "combo.hit.medium", "combo.hit.heavy"])
        #expect(EventKey.comboTier(1) == "combo.tier1" && EventKey.comboTier(8) == "combo.tier8")
        #expect(EventKey.alarmSiren(3) == "alarm.siren3" && EventKey.lidCreak == "lid.creak")
        #expect(EventKey.powerConnect == "power.connect" && EventKey.comboKO == "combo.ko")
        #expect(SoundPriority.alarm > SoundPriority.usbRule && SoundPriority.usbRule > SoundPriority.impact)
    }

    @Test("Lid Effects built-in styles carry the demo constants")
    func lidStyles() {
        #expect(LidEffectStyleParams.builtIn(.none) == nil)
        #expect(LidEffectStyleParams.builtIn(.drift)?.maxTiltDegrees == 72)
        #expect(LidEffectStyleParams.builtIn(.dusk)?.maxShade == 0.95)
        #expect(LidEffectStyleParams.builtIn(.mist)?.blurStrength == 1.30)
        #expect(MotionCueSensitivity.allCases.map(\.multiplier) == [1.0, 1.7, 3.0])
    }

    @Test("USB device info: port group from locationID")
    func usbPortGroup() {
        let d = USBDeviceInfo(entryID: 1, vendorID: 0x05AC, productID: 0x12A8, locationID: 0x0110_0000)
        #expect(d.portGroup == 1 && d.id == 1)
        #expect(USBDeviceInfo(entryID: 2, vendorID: 1, productID: 2).portGroup == nil)
    }
}
