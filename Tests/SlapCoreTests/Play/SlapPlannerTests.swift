import Foundation
import Testing
@testable import SlapCore

private let tieredGroups: [String: Int] = ["slap": 6, "slap.tap": 3, "slap.slap": 3, "slap.punch": 3]
private let tieredGains: [String: Double] = ["slap": 0.9, "slap.tap": 0.85, "slap.punch": 1.0]
private let tieredJitter: [String: Double] = ["slap": 0.05, "slap.tap": 0.03, "slap.slap": 0.04]

private func near(_ a: Float, _ b: Float, _ tol: Float = 1e-6) -> Bool { abs(a - b) <= tol }

@Suite("SlapPlanner: random / tiered / forceOrdered / escalation")
struct SlapPlannerBasicTests {
    @Test("tiered reproduces M1 SoundSelector with the same seed (clips, rates, volumes)")
    func tieredMatchesM1() throws {
        let p = try PlayPack(tieredGroups, gains: tieredGains, jitter: tieredJitter); defer { p.cleanup() }
        for seed: UInt64 in [0, 7, 42, 0xDEAD_BEEF] {
            var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(.tiered, master: 0.8), seed: seed)
            var m1 = SoundSelector(pack: p.pack, seed: seed)
            for event in PlayFix.script(90) {
                let plan = planner.plan(for: event)
                let m1Request = m1.request(for: EventKey.slap(event.tier), intensity: event.intensity, masterVolume: 0.8)
                let expected = try #require(m1Request)
                #expect(plan.sounds.count == 1 && plan.flash == nil && plan.combo == nil)
                let s = try #require(plan.sounds.first)
                #expect(s.request == expected, "seed \(seed) t \(event.time)")
                #expect(s.key == EventKey.slap(event.tier) && s.delay == 0 && s.channel == .slap && s.priority == .impact)
            }
        }
        // Missing tier groups fall back to "slap" exactly like M1 (shared bag per resolved group).
        let only = try PlayPack(["slap": 5]); defer { only.cleanup() }
        var planner = SlapPlanner(pack: only.pack, options: PlayFix.options(.tiered), seed: 3)
        var m1 = SoundSelector(pack: only.pack, seed: 3)
        for event in PlayFix.script(30) {
            let s = try #require(planner.plan(for: event).sounds.first)
            #expect(s.key == "slap")
            #expect(s.request == m1.request(for: EventKey.slap(event.tier), intensity: event.intensity, masterVolume: 0.8))
        }
    }

    @Test("random: shuffle bag over \"slap\" — every clip once per round, no immediate repeat, force only changes volume")
    func random() throws {
        let p = try PlayPack(tieredGroups, gains: tieredGains); defer { p.cleanup() }
        var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(.random), seed: 11)
        let sounds = try PlayFix.script(60).map { try #require(planner.plan(for: $0).sounds.first) }
        #expect(sounds.allSatisfy { $0.key == "slap" })
        for round in 0..<10 {
            #expect(Set(sounds[(round * 6)..<(round * 6 + 6)].map(PlayFix.index)) == Set(0..<6), "round \(round)")
        }
        #expect(zip(sounds, sounds.dropFirst()).allSatisfy { $0.request.url != $1.request.url })

        var soft = SlapPlanner(pack: p.pack, options: PlayFix.options(.random), seed: 5)
        var hard = SlapPlanner(pack: p.pack, options: PlayFix.options(.random), seed: 5)
        for i in 0..<24 {
            let a = try #require(soft.plan(for: PlayFix.hit(Double(i), 0.05)).sounds.first)
            let b = try #require(hard.plan(for: PlayFix.hit(Double(i), 0.95)).sounds.first)
            #expect(a.request.url == b.request.url && a.request.rate == b.request.rate)
            #expect(a.request.volume < b.request.volume)
        }
    }

    @Test("forceOrdered: intensity picks round(i·(N−1)) ± 1, no immediate repeat")
    func forceOrdered() throws {
        let p = try PlayPack(["slap": 10]); defer { p.cleanup() }
        var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(.forceOrdered), seed: 9)
        for (intensity, window) in [(0.0, 0...1), (1.0, 8...9), (0.5, 4...6), (0.25, 1...3), (-3, 0...1), (.nan, 0...1), (7, 8...9)] {
            var seen = Set<Int>()
            var previous: Int?
            for i in 0..<60 {
                let s = try #require(planner.plan(for: PlayFix.hit(Double(i), intensity)).sounds.first)
                let idx = PlayFix.index(s)
                #expect(window.contains(idx), "intensity \(intensity) → \(idx)")
                #expect(idx != previous)
                #expect(s.key == "slap" && s.channel == .slap && s.delay == 0)
                previous = idx
                seen.insert(idx)
            }
            #expect(seen == Set(window), "intensity \(intensity)")
        }
        // A one-clip group repeats (nothing else to play).
        let one = try PlayPack(["slap": 1]); defer { one.cleanup() }
        var single = SlapPlanner(pack: one.pack, options: PlayFix.options(.forceOrdered), seed: 1)
        #expect((0..<5).allSatisfy { single.plan(for: PlayFix.hit(Double($0), 0.7)).sounds.count == 1 })
    }

    @Test("escalation: one hit per cooldown walks up the ordered group; the spank level picks the clip")
    func escalation() throws {
        let p = try PlayPack(["slap": 10, "slap.punch": 2]); defer { p.cleanup() }
        var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(.escalation, cooldown: 1), seed: 2)
        // Independent spank formula: score_k = Σ 0.5^(j/30), level = ⌊10·(1 − e^(−(s−1)/scale))⌋.
        let r = pow(0.5, 1.0 / 30), ssMax = 1 / (1 - r), scale = (ssMax - 1) / log(11.0)
        var score = 0.0
        var indices: [Int] = []
        for k in 0..<300 {
            score = k == 0 ? 1 : score * r + 1
            let expected = min(Int((10 * (1 - exp(-(score - 1) / scale))).rounded(.down)), 9)
            let s = try #require(planner.plan(for: PlayFix.hit(Double(k), 0.5)).sounds.first)
            #expect(PlayFix.index(s) == expected, "hit \(k + 1)")
            #expect(s.key == "slap")
            indices.append(PlayFix.index(s))
        }
        #expect(indices.first == 0 && indices.last == 9)
        #expect(zip(indices, indices.dropFirst()).allSatisfy { $0 <= $1 })
        let heatHot = try #require(planner.escalationHeat(at: 299))
        // Two minutes of rest cool it down: the next hit plays a milder clip.
        let heatRested = try #require(planner.escalationHeat(at: 299 + 120))
        #expect(heatRested < heatHot && heatHot > 0.9 && heatRested >= 0)
        let rested = try #require(planner.plan(for: PlayFix.hit(299 + 120, 0.5)).sounds.first)
        #expect(PlayFix.index(rested) < 9)
        #expect(planner.escalationState.lastHit == 419)
    }

    @Test("escalation with fewer levels than clips draws inside the level's bucket")
    func escalationBuckets() throws {
        let p = try PlayPack(["slap": 10]) { m in
            var e = EscalationConfig(); e.levels = 5; m.escalation = e
        }
        defer { p.cleanup() }
        var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(.escalation, cooldown: 1), seed: 4)
        var tracker = EscalationTracker(config: p.pack.manifest.escalation!)
        var levelsSeen = Set<Int>()
        for k in 0..<400 {
            tracker.registerHit(at: Double(k))
            let level = tracker.level(count: 10, cooldown: 1)
            levelsSeen.insert(level)
            let idx = PlayFix.index(try #require(planner.plan(for: PlayFix.hit(Double(k))).sounds.first))
            #expect((2 * level)..<(2 * level + 2) ~= idx, "level \(level) idx \(idx)")
        }
        #expect(levelsSeen == Set(0..<5))
        #expect(SlapPlanner.bucket(level: 0, levels: 5, count: 19) == 0..<3)
        #expect(SlapPlanner.bucket(level: 4, levels: 5, count: 19) == 15..<19)
        #expect(SlapPlanner.bucket(level: 1, levels: 6, count: 3) == 0..<1)       // more levels than clips
        #expect(SlapPlanner.bucket(level: 5, levels: 6, count: 3) == 2..<3)
        #expect(SlapPlanner.bucket(level: 9, levels: 6, count: 3) == 2..<3)       // out of range → last bucket
    }

    @Test("real Resources/Packs/scream as escalation: 20 hits one cooldown apart never step back")
    func realScreamEscalation() throws {
        let dir = playPackageRoot.appendingPathComponent("Resources/Packs/scream")
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("manifest.json").path) else { return }
        let pack = try SoundPack(directory: dir)
        let files = try #require(pack.manifest.groups[EventKey.slap]?.files)
        var planner = SlapPlanner(pack: pack, options: PlayFix.options(.escalation, cooldown: 1), seed: 5)
        #expect(planner.resolvedPlayMode == .escalation)
        let indices = try (0..<20).map { k -> Int in
            let s = try #require(planner.plan(for: PlayFix.hit(Double(k), 0.5)).sounds.first)
            #expect(FileManager.default.fileExists(atPath: s.request.url.path))
            return try #require(files.firstIndex(of: s.request.url.lastPathComponent))
        }
        #expect(indices.first == 0)
        #expect(zip(indices, indices.dropFirst()).allSatisfy { $0 <= $1 }, "\(indices)")
        #expect(indices.last! > indices.first!)
    }

    @Test("modes that need a \"slap\" group fall back to tiered without one")
    func slapGroupFallback() throws {
        let p = try PlayPack(["slap.tap": 2, "slap.slap": 2, "slap.punch": 2]); defer { p.cleanup() }
        for mode in [PlayMode.random, .forceOrdered, .escalation, .tiered] {
            var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(mode), seed: 1)
            #expect(planner.resolvedPlayMode == .tiered)
            #expect(planner.escalationHeat(at: 0) == nil)
            let s = try #require(planner.plan(for: PlayFix.hit(0, 0.9)).sounds.first)
            #expect(s.key == "slap.punch")
        }
        // A pack that only has combo hits still makes noise in tiered mode (no combo counting).
        let hits = try PlayPack([EventKey.comboHitLight: 2, EventKey.comboHitHeavy: 2]); defer { hits.cleanup() }
        var planner = SlapPlanner(pack: hits.pack, options: PlayFix.options(.tiered), seed: 1)
        let plan = planner.plan(for: PlayFix.hit(0, 0.5, tier: .slap))
        #expect(plan.sounds.map(\.key) == [EventKey.comboHitLight] && plan.combo == nil)
        // An event-only pack plays nothing (and never traps).
        let usb = try PlayPack([EventKey.usbAttach: 1]); defer { usb.cleanup() }
        for mode in PlayMode.allCases {
            var silent = SlapPlanner(pack: usb.pack, options: PlayFix.options(mode), seed: 1)
            #expect(silent.plan(for: PlayFix.hit(0)).sounds.isEmpty)
            #expect(silent.preview().sounds.isEmpty)
            #expect(silent.tick(now: 10) == nil)
        }
    }
}

@Suite("SlapPlanner: combo")
struct SlapPlannerComboTests {
    @Test("hit key by force, heavy forced from the 9th hit, combo.tier<k> at +announcerDelay on the right hit")
    func hitsAndTiers() throws {
        let p = try PlayPack.combo(gains: [EventKey.comboTier(3): 0.5, EventKey.comboHitMedium: 0.9]); defer { p.cleanup() }
        var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(.combo, master: 0.8), seed: 21)
        #expect(planner.resolvedPlayMode == .combo)
        let events = PlayFix.script(12)
        for (i, event) in events.enumerated() {
            let n = i + 1
            let plan = planner.plan(for: event)
            let step = try #require(plan.combo)
            #expect(step.count == n && step.tier == min(max(n - 1, 0), 8))
            let hit = try #require(plan.sounds.first)
            let hitKey = n >= 9 ? EventKey.comboHitHeavy : EventKey.comboHit(event.tier)
            #expect(hit.key == hitKey, "hit \(n)")
            #expect(hit.delay == 0 && hit.channel == .slap && hit.priority == .impact)
            let hitGain: Double? = hitKey == EventKey.comboHitMedium ? 0.9 : nil
            #expect(near(hit.request.volume, PlayFix.expectedVolume(intensity: event.intensity, gain: hitGain)))
            if (2...9).contains(n) {
                #expect(plan.sounds.count == 2, "hit \(n)")
                let line = try #require(plan.sounds.last)
                #expect(line.key == EventKey.comboTier(n - 1))
                #expect(line.delay == 0.2 && line.channel == .announcer && line.priority == .impact)
                let gain: Double? = n - 1 == 3 ? 0.5 : nil
                // Announcer lines keep one level whatever the hit's force (announcerGain × gains × master).
                #expect(near(line.request.volume, PlayFix.expectedVolume(intensity: 1, gain: gain, dynamic: false, extra: 0.7)))
                #expect(line.request.url.lastPathComponent.hasPrefix(EventKey.comboTier(n - 1) + "-"))
            } else {
                #expect(plan.sounds.count == 1, "hit \(n)")
            }
        }
        #expect(planner.comboState.count == 12 && planner.comboState.tier == 8)
    }

    @Test("chain-end K.O. comes from tick after chainWindow, once, at the fixed announcer level")
    func koFromTick() throws {
        let p = try PlayPack.combo(); defer { p.cleanup() }
        var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(.combo), seed: 8)
        let events = (0..<9).map { PlayFix.hit(Double($0) * 0.5, $0 == 4 ? 0.9 : 0.3) }
        for e in events { _ = planner.plan(for: e) }
        #expect(planner.tick(now: 4.0) == nil)
        #expect(planner.tick(now: 5.5) == nil)
        #expect(planner.tick(now: 6.0) == nil)                   // gap == chainWindow: alive
        let ended = planner.tick(now: 6.1)
        let ko = try #require(ended)
        #expect(ko.sounds.count == 1 && ko.flash == nil)
        let s = try #require(ko.sounds.first)
        #expect(s.key == EventKey.comboKO && s.delay == 0 && s.channel == .announcer)
        #expect(near(s.request.volume, PlayFix.expectedVolume(intensity: 1, dynamic: false, extra: 0.7)))
        #expect(ko.combo == ComboStep(count: 0, tier: 8, newTier: false, heavy: false, ko: true))
        #expect(planner.tick(now: 7) == nil)
        #expect(planner.comboState.count == 0)
        // A short chain ends silently.
        for i in 0..<5 { _ = planner.plan(for: PlayFix.hit(20 + Double(i) * 0.5)) }
        #expect(planner.tick(now: 30) == nil)
        #expect(planner.comboState.count == 0)
        #expect(planner.plan(for: PlayFix.hit(31)).combo?.count == 1)
    }

    @Test("maxTier K.O. plays on the 10th hit at +announcerDelay and restarts the chain")
    func koMaxTier() throws {
        let p = try PlayPack.combo { m in
            var c = ComboConfig(); c.ko = .maxTier; c.announcerDelay = 0.25; m.combo = c
        }
        defer { p.cleanup() }
        var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(.combo), seed: 8)
        var plans = (0..<10).map { planner.plan(for: PlayFix.hit(Double($0) * 0.5)) }
        #expect(plans[8].sounds.map(\.key) == [EventKey.comboHitHeavy, EventKey.comboTier(8)])
        #expect(plans[8].sounds.last?.delay == 0.25)
        #expect(plans[9].sounds.map(\.key) == [EventKey.comboHitHeavy, EventKey.comboKO])
        #expect(plans[9].sounds.map(\.delay) == [0, 0.25])
        #expect(plans[9].combo?.ko == true)
        #expect(planner.tick(now: 100) == nil)
        plans.append(planner.plan(for: PlayFix.hit(5.0)))
        #expect(plans[10].combo?.count == 1 && plans[10].sounds.count == 1)
    }

    @Test("announcer lines: one level for light and hard hits, with or without dynamic volume (≈ 0.7 × master)")
    func announcerLevelIgnoresForce() throws {
        let p = try PlayPack.combo(); defer { p.cleanup() }
        for dynamic in [true, false] {
            var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(.combo, master: 0.8, dynamic: dynamic), seed: 5)
            var lineVolumes: [Float] = []
            var hitVolumes: [Float] = []
            for (i, x) in [0.1, 0.05, 1.0, 0.2, 0.9, 0.0, 0.6, 0.3, 1.0].enumerated() {
                let plan = planner.plan(for: PlayFix.hit(Double(i) * 0.5, x))
                hitVolumes += plan.sounds.filter { $0.channel == .slap }.map(\.request.volume)
                lineVolumes += plan.sounds.filter { $0.channel == .announcer }.map(\.request.volume)
            }
            let ko = try #require(planner.tick(now: 100)?.sounds.first)
            #expect(lineVolumes.count == 8)
            #expect((lineVolumes + [ko.request.volume]).allSatisfy { near($0, Float(0.7 * 0.8)) }, "dynamic \(dynamic)")
            #expect(dynamic ? Set(hitVolumes).count > 1 : Set(hitVolumes).count == 1, "hits still follow the force when dynamic")
        }
    }

    @Test("announcer off: no tier lines and no K.O.")
    func announcerOff() throws {
        let p = try PlayPack.combo(); defer { p.cleanup() }
        var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(.combo, announcer: false), seed: 8)
        for e in PlayFix.script(12) {
            let plan = planner.plan(for: e)
            #expect(plan.sounds.count == 1 && plan.sounds[0].channel == .slap)
        }
        #expect(planner.comboState.tier == 8)
        #expect(planner.tick(now: 1_000) == nil)
        #expect(planner.preview().sounds.map(\.key) == [EventKey.comboHitMedium])
    }

    @Test("flash: every hit when options.flash && pack flash; strength grows with the tier")
    func flash() throws {
        let p = try PlayPack.combo(); defer { p.cleanup() }
        var off = SlapPlanner(pack: p.pack, options: PlayFix.options(.combo, flash: false), seed: 1)
        #expect(PlayFix.script(10).allSatisfy { off.plan(for: $0).flash == nil })

        var on = SlapPlanner(pack: p.pack, options: PlayFix.options(.combo, flash: true), seed: 1)
        let plans = PlayFix.script(12).map { on.plan(for: $0) }
        let flashes = plans.compactMap(\.flash)
        #expect(flashes.count == 12)
        #expect(zip(plans, flashes).allSatisfy { $0.combo?.tier == $1.tier })
        #expect(flashes.first == FlashIntent(strength: 0.5, tier: 0))
        #expect(flashes[8] == FlashIntent(strength: 1, tier: 8))
        #expect(zip(flashes, flashes.dropFirst()).allSatisfy { $0.strength <= $1.strength })
        #expect(flashes.allSatisfy { (0...1).contains($0.strength) })
        // Only hits flash: the chain-end K.O. does not.
        #expect(on.tick(now: 1_000)?.flash == nil)

        let quiet = try PlayPack.combo { m in var c = ComboConfig(); c.flash = false; m.combo = c }
        defer { quiet.cleanup() }
        var noPackFlash = SlapPlanner(pack: quiet.pack, options: PlayFix.options(.combo, flash: true), seed: 1)
        #expect(PlayFix.script(10).allSatisfy { noPackFlash.plan(for: $0).flash == nil })
        #expect(SlapPlanner.flashStrength(tier: 4, tierCount: 8) == 0.75)
        #expect(SlapPlanner.flashStrength(tier: 20, tierCount: 8) == 1)
        #expect(SlapPlanner.flashStrength(tier: 3, tierCount: 0) == 0.5)
    }

    @Test("combo falls back to tiered on packs without combo.hit groups")
    func comboFallback() throws {
        let p = try PlayPack(tieredGroups, gains: tieredGains, jitter: tieredJitter); defer { p.cleanup() }
        var combo = SlapPlanner(pack: p.pack, options: PlayFix.options(.combo, flash: true), seed: 6)
        var m1 = SoundSelector(pack: p.pack, seed: 6)
        #expect(combo.resolvedPlayMode == .tiered)
        for e in PlayFix.script(20) {
            let plan = combo.plan(for: e)
            #expect(plan.combo == nil && plan.flash == nil)
            #expect(plan.sounds.map(\.request) == [m1.request(for: EventKey.slap(e.tier), intensity: e.intensity, masterVolume: 0.8)!])
        }
        #expect(combo.tick(now: 1_000) == nil)
    }

    @Test("missing hit or tier groups fall back to siblings / the highest lower tier line")
    func comboSiblingFallbacks() throws {
        var groups: [String: Int] = [EventKey.comboHitHeavy: 2, EventKey.comboKO: 1]
        for k in 1...3 { groups[EventKey.comboTier(k)] = 1 }
        let p = try PlayPack(groups); defer { p.cleanup() }
        var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(.combo), seed: 3)
        let plans = (0..<8).map { planner.plan(for: PlayFix.hit(Double($0) * 0.5, 0.1, tier: .tap)) }
        #expect(plans.allSatisfy { $0.sounds.first?.key == EventKey.comboHitHeavy })
        #expect(plans.map { $0.sounds.dropFirst().first?.key } ==
                [nil, "combo.tier1", "combo.tier2", "combo.tier3", "combo.tier3", "combo.tier3", "combo.tier3", "combo.tier3"])
    }

    @Test("real Resources/Packs/combo: tier1…8 on hits 2…9, heavy from hit 9, K.O. 2 s after the chain")
    func realComboPack() throws {
        let dir = playPackageRoot.appendingPathComponent("Resources/Packs/combo")
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("manifest.json").path) else { return }
        let pack = try SoundPack(directory: dir)
        var planner = SlapPlanner(pack: pack, options: PlayFix.options(.combo, cooldown: 0.3), seed: 99)
        var log: [String] = []
        for i in 0..<10 {
            let plan = planner.plan(for: PlayFix.hit(Double(i) * 0.5, 0.4, tier: .slap))
            for s in plan.sounds {
                #expect(FileManager.default.fileExists(atPath: s.request.url.path), "\(s.request.url.lastPathComponent)")
                log.append("\(i + 1):\(s.key)@\(s.delay)")
            }
        }
        let ended = planner.tick(now: 4.5 + 2.05)
        let ko = try #require(ended)
        log += ko.sounds.map { "end:\($0.key)@\($0.delay)" }
        var expected = ["1:combo.hit.medium@0.0"]
        for n in 2...8 { expected += ["\(n):combo.hit.medium@0.0", "\(n):combo.tier\(n - 1)@0.2"] }
        expected += ["9:combo.hit.heavy@0.0", "9:combo.tier8@0.2", "10:combo.hit.heavy@0.0", "end:combo.ko@0.0"]
        #expect(log == expected)
    }
}

@Suite("SlapPlanner: volume, determinism, preview, reset")
struct SlapPlannerVolumeTests {
    @Test("dynamic volume: monotonic in intensity when on, constant (gain × packGain × master) when off")
    func dynamicVolume() throws {
        let p = try PlayPack(["slap": 3], gains: ["slap": 0.9]); defer { p.cleanup() }
        let intensities = stride(from: 0.0, through: 1.0, by: 0.1).map { $0 }
        for mode in [PlayMode.random, .tiered, .forceOrdered, .escalation] {
            var dyn = SlapPlanner(pack: p.pack, options: PlayFix.options(mode, master: 0.7), seed: 1)
            let vols = try intensities.enumerated().map { i, x in
                try #require(dyn.plan(for: PlayFix.hit(Double(i) * 5, x)).sounds.first).request.volume
            }
            #expect(zip(vols, vols.dropFirst()).allSatisfy { $0 < $1 }, "\(mode)")
            #expect(zip(vols, intensities).allSatisfy { near($0, PlayFix.expectedVolume(intensity: $1, gain: 0.9, master: 0.7)) })
            #expect(near(vols[0], Float(0.125 * 0.9 * 0.7)))

            var flat = SlapPlanner(pack: p.pack, options: PlayFix.options(mode, master: 0.7, dynamic: false), seed: 1)
            let flatVols = try intensities.enumerated().map { i, x in
                try #require(flat.plan(for: PlayFix.hit(Double(i) * 5, x)).sounds.first).request.volume
            }
            #expect(flatVols.allSatisfy { $0 == Float(1 * 0.9 * 1 * 0.7) }, "\(mode)")
        }
    }

    @Test("packGain scales every sound, announcer included; the result is clamped to 1")
    func packGain() throws {
        let p = try PlayPack.combo(); defer { p.cleanup() }
        var half = SlapPlanner(pack: p.pack, options: PlayFix.options(.combo, master: 0.8, packGain: 0.5), seed: 2)
        _ = half.plan(for: PlayFix.hit(0, 0.6))
        let plan = half.plan(for: PlayFix.hit(0.5, 0.6))
        #expect(near(plan.sounds[0].request.volume, PlayFix.expectedVolume(intensity: 0.6, packGain: 0.5)))
        #expect(near(plan.sounds[1].request.volume, PlayFix.expectedVolume(intensity: 1, packGain: 0.5, dynamic: false, extra: 0.7)))
        var loud = SlapPlanner(pack: p.pack, options: PlayFix.options(.random, master: 1, packGain: 2), seed: 2)
        #expect(loud.plan(for: PlayFix.hit(0, 1)).sounds.first?.request.volume == 1)
        #expect(loud.plan(for: PlayFix.hit(1, 0.0)).sounds.first?.request.volume == 0.25)   // 0.125 × 2
    }

    @Test("volume-0 sounds are omitted; the trackers keep counting")
    func zeroVolumeOmitted() throws {
        let p = try PlayPack.combo(gains: [EventKey.comboTier(2): 0]); defer { p.cleanup() }
        for mode in PlayMode.allCases {
            for opts in [PlayFix.options(mode, master: 0), PlayFix.options(mode, packGain: 0)] {
                var mute = SlapPlanner(pack: p.pack, options: opts, seed: 1)
                let plans = PlayFix.script(12).map { mute.plan(for: $0) }
                #expect(plans.allSatisfy { $0.sounds.isEmpty }, "\(mode)")
                #expect(mute.preview().sounds.isEmpty)
                if mode == .combo {
                    #expect(mute.comboState.count == 12)
                    #expect(mute.tick(now: 1_000) == nil)            // the K.O. is due but silent
                }
            }
        }
        // Group gain 0 drops only that line.
        var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(.combo), seed: 1)
        let keys = (0..<4).map { planner.plan(for: PlayFix.hit(Double($0) * 0.5)).sounds.map(\.key) }
        #expect(keys[1] == [EventKey.comboHitMedium, "combo.tier1"])
        #expect(keys[2] == [EventKey.comboHitMedium])            // combo.tier2 has gain 0
        #expect(keys[3] == [EventKey.comboHitMedium, "combo.tier3"])
        // announcerGain 0 silences every line but not the hits.
        let mutedLines = try PlayPack.combo { m in var c = ComboConfig(); c.announcerGain = 0; m.combo = c }
        defer { mutedLines.cleanup() }
        var lines = SlapPlanner(pack: mutedLines.pack, options: PlayFix.options(.combo), seed: 1)
        #expect(PlayFix.script(12).allSatisfy { lines.plan(for: $0).sounds.map(\.channel) == [.slap] })
        #expect(lines.tick(now: 1_000) == nil)
    }

    @Test("same seed → identical plans in every mode; different seeds differ")
    func determinism() throws {
        let p = try PlayPack.combo(); defer { p.cleanup() }
        let t = try PlayPack(["slap": 8, "slap.tap": 3, "slap.slap": 3, "slap.punch": 3], jitter: ["slap": 0.05, "slap.punch": 0.04])
        defer { t.cleanup() }
        func run(_ pack: SoundPack, _ mode: PlayMode, seed: UInt64) -> [SlapPlan?] {
            var planner = SlapPlanner(pack: pack, options: PlayFix.options(mode, flash: true), seed: seed)
            var out: [SlapPlan?] = []
            for (i, e) in PlayFix.script(40, spacing: 0.7).enumerated() {
                out.append(planner.plan(for: e))
                out.append(planner.tick(now: e.time + 0.3))
                if i % 13 == 12 { out.append(planner.preview()) }
                if i == 25 { out.append(planner.tick(now: e.time + 2.5)) }
            }
            return out
        }
        for mode in PlayMode.allCases {
            for pack in [p.pack, t.pack] {
                #expect(run(pack, mode, seed: 1234) == run(pack, mode, seed: 1234), "\(mode)")
            }
        }
        #expect(run(t.pack, .random, seed: 1) != run(t.pack, .random, seed: 2))
        #expect(run(t.pack, .forceOrdered, seed: 1) != run(t.pack, .forceOrdered, seed: 2))
    }

    @Test("preview: one mid-intensity clip on the preview channel; combo adds the tier-1 line; state untouched")
    func preview() throws {
        let p = try PlayPack(tieredGroups, gains: tieredGains); defer { p.cleanup() }
        var tiered = SlapPlanner(pack: p.pack, options: PlayFix.options(.tiered, master: 0.6), seed: 1)
        let plan = tiered.preview()
        #expect(plan.sounds.count == 1 && plan.flash == nil && plan.combo == nil)
        let s = try #require(plan.sounds.first)
        #expect(s.key == "slap.slap" && s.channel == .preview && s.priority == .preview && s.delay == 0)
        #expect(near(s.request.volume, PlayFix.expectedVolume(intensity: 0.5, master: 0.6)))
        var random = SlapPlanner(pack: p.pack, options: PlayFix.options(.random), seed: 1)
        #expect(random.preview().sounds.map(\.key) == ["slap"])
        var ordered = SlapPlanner(pack: p.pack, options: PlayFix.options(.forceOrdered), seed: 1)
        // N = 6: centre round(0.5·5) = 3, window 2...4.
        #expect((0..<20).allSatisfy { _ in (2...4).contains(PlayFix.index(ordered.preview().sounds[0])) })

        let c = try PlayPack.combo(); defer { c.cleanup() }
        var combo = SlapPlanner(pack: c.pack, options: PlayFix.options(.combo, flash: true), seed: 1)
        for i in 0..<3 { _ = combo.plan(for: PlayFix.hit(Double(i) * 0.5)) }
        let before = combo.comboState
        let pv = combo.preview()
        #expect(pv.sounds.map(\.key) == [EventKey.comboHitMedium, "combo.tier1"])
        #expect(pv.sounds.map(\.delay) == [0, 0.2])
        #expect(pv.sounds.allSatisfy { $0.channel == .preview && $0.priority == .preview })
        #expect(near(pv.sounds[1].request.volume, PlayFix.expectedVolume(intensity: 1, dynamic: false, extra: 0.7)))
        #expect(pv.flash == nil && pv.combo == nil)
        #expect(combo.comboState == before)
        #expect(combo.plan(for: PlayFix.hit(1.5)).combo?.count == 4)

        var esc = SlapPlanner(pack: p.pack, options: PlayFix.options(.escalation), seed: 1)
        for i in 0..<30 { _ = esc.plan(for: PlayFix.hit(Double(i))) }
        let heat = esc.escalationState
        _ = esc.preview()
        #expect(esc.escalationState == heat)
    }

    @Test("reset forgets combo state, heat and the ordered history")
    func reset() throws {
        let c = try PlayPack.combo(); defer { c.cleanup() }
        var combo = SlapPlanner(pack: c.pack, options: PlayFix.options(.combo), seed: 1)
        for i in 0..<6 { _ = combo.plan(for: PlayFix.hit(Double(i) * 0.5)) }
        combo.reset()
        #expect(combo.comboState == ComboTracker(config: ComboConfig()))
        #expect(combo.tick(now: 100) == nil)
        #expect(combo.plan(for: PlayFix.hit(3.0)).combo?.count == 1)

        let p = try PlayPack(["slap": 10]); defer { p.cleanup() }
        var esc = SlapPlanner(pack: p.pack, options: PlayFix.options(.escalation), seed: 1)
        for i in 0..<100 { _ = esc.plan(for: PlayFix.hit(Double(i))) }
        #expect(esc.escalationState.score > 20)
        esc.reset()
        #expect(esc.escalationState == EscalationTracker())
        #expect(PlayFix.index(esc.plan(for: PlayFix.hit(100)).sounds[0]) == 0)
        #expect(esc.escalationHeat(at: 100) == 0)
    }

    @Test("options can change between hits (mode switch, volume, cooldown)")
    func optionsChange() throws {
        let p = try PlayPack.combo(); defer { p.cleanup() }
        var planner = SlapPlanner(pack: p.pack, options: PlayFix.options(.combo), seed: 1)
        for i in 0..<9 { _ = planner.plan(for: PlayFix.hit(Double(i) * 0.5)) }
        planner.options.playMode = .tiered
        #expect(planner.resolvedPlayMode == .tiered)
        #expect(planner.tick(now: 100) == nil)                   // no K.O. once the user left combo mode
        #expect(planner.plan(for: PlayFix.hit(101, 0.9)).sounds.map(\.key) == ["slap"])   // combo pack has no slap.punch
        planner.options.masterVolume = 0.4
        #expect(near(planner.plan(for: PlayFix.hit(102, 0.9)).sounds[0].request.volume,
                     PlayFix.expectedVolume(intensity: 0.9, master: 0.4)))
    }
}
