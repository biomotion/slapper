// PlayFixtures.swift — throwaway packs and impacts for the play-mode tests (A-play's own helpers; the M1
// TempPack in SoundPackTests belongs to another package).
import Foundation
import Testing
@testable import SlapCore

/// A temporary pack folder whose groups hold `count` placeholder files named "<key>-<NN>.caf" (NN = position,
/// 00 = mildest). Remove it with `cleanup()`.
struct PlayPack {
    let dir: URL
    let pack: SoundPack

    init(_ groups: [String: Int], gains: [String: Double] = [:], jitter: [String: Double] = [:],
         configure: (inout SoundPackManifest) -> Void = { _ in }) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("slapcore-play-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var built: [String: SoundGroup] = [:]
        for (key, count) in groups {
            let files = (0..<count).map { "\(key)-\(String(format: "%02d", $0)).caf" }
            for name in files { try Data("RIFF".utf8).write(to: dir.appendingPathComponent(name)) }
            built[key] = SoundGroup(files: files, gain: gains[key], rateJitter: jitter[key])
        }
        var manifest = SoundPackManifest(id: "play-test", name: "播放模式測試", groups: built)
        configure(&manifest)
        pack = try SoundPack(directory: dir, manifest: manifest)
    }

    func cleanup() { try? FileManager.default.removeItem(at: dir) }

    /// The default combo pack layout: hits, 8 tier lines, K.O. and a plain "slap" group.
    static func combo(gains: [String: Double] = [:], configure: (inout SoundPackManifest) -> Void = { _ in }) throws -> PlayPack {
        var groups: [String: Int] = [
            EventKey.comboHitLight: 3, EventKey.comboHitMedium: 3, EventKey.comboHitHeavy: 3,
            EventKey.comboKO: 2, EventKey.slap: 4,
        ]
        for k in 1...8 { groups[EventKey.comboTier(k)] = 2 }
        return try PlayPack(groups, gains: gains, configure: configure)
    }
}

enum PlayFix {
    /// An accepted impact; the tier follows the intensity unless given.
    static func hit(_ t: Double, _ intensity: Double = 0.5, tier: ImpactTier? = nil) -> ImpactEvent {
        let tier = tier ?? (intensity < 0.3 ? .tap : intensity < 0.75 ? .slap : .punch)
        return ImpactEvent(time: t, peakG: 0.2 + intensity, peakJerk: 40, tier: tier, intensity: intensity)
    }

    /// Position NN of a "<key>-<NN>.caf" fixture file.
    static func index(_ sound: PlannedSound) -> Int {
        let name = sound.request.url.deletingPathExtension().lastPathComponent
        return Int(name.split(separator: "-").last ?? "") ?? -1
    }

    static func options(_ mode: PlayMode, master: Double = 0.8, dynamic: Bool = true, cooldown: Double = 1,
                        packGain: Double = 1, announcer: Bool = true, flash: Bool = false) -> SlapPlannerOptions {
        SlapPlannerOptions(playMode: mode, masterVolume: master, dynamicVolume: dynamic, cooldown: cooldown,
                           packGain: packGain, announcer: announcer, flash: flash)
    }

    /// The documented v2 volume formula, computed independently of the planner.
    static func expectedVolume(intensity: Double, gain: Double? = nil, packGain: Double = 1, master: Double = 0.8,
                               dynamic: Bool = true, extra: Double = 1) -> Float {
        let v = (dynamic ? Loudness.volume(intensity: intensity) : 1) * (gain ?? 1) * packGain * master * extra
        return Float(min(max(v, 0), 1))
    }

    /// A fixed, varied impact script: 0.5 s apart, intensities cycling through light / medium / hard.
    static func script(_ n: Int, start: Double = 10, spacing: Double = 0.5) -> [ImpactEvent] {
        let intensities = [0.05, 0.4, 0.95, 0.2, 0.6, 1.0, 0.0, 0.8, 0.5, 0.33, 0.74, 0.76]
        return (0..<n).map { hit(start + Double($0) * spacing, intensities[$0 % intensities.count]) }
    }
}

/// Root of the package (for the read-only checks against Resources/Packs).
let playPackageRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
