// SettingsV2Fixture.swift — shared helpers for the A-settings tests: a fully customised SlapperSettings and
// small JSON-tree utilities (paths through objects only; arrays and SoundRef values are leaves).
import Foundation
@testable import SlapCore

enum SettingsV2Fixture {
    typealias Object = [String: Any]

    static let ruleID1 = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    static let ruleID2 = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    static let chargerID1 = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

    /// Every section differs from the defaults; every value is in range (so `custom().sanitized() == custom()`),
    /// every optional is set and every SoundRef case appears.
    static func custom() -> SlapperSettings {
        var s = SlapperSettings()
        s.general.masterVolume = 0.35
        s.general.dynamicVolume = false
        s.general.menuBarDisplay = .lidAngle
        s.general.onboardingCompletedVersion = 1
        s.general.onboardingIntent = .both
        s.general.acknowledgedPackWarnings = ["scream", "fart"]

        s.slap.enabled = false
        s.slap.sensitivity = 1.0 / 3.0                    // not exactly representable in decimal
        s.slap.cooldown = 0.3
        s.slap.packID = "scream"
        s.slap.playModeOverride = .escalation
        s.slap.comboAnnouncer = false
        s.slap.comboFlash = true
        s.slap.comboFlashStrength = 0.4

        var whiny = PackOverride()
        whiny.gain = 1.5
        whiny.playMode = .forceOrdered
        var custom = PackOverride()
        custom.gain = 0.25
        s.packs.overrides = ["whiny": whiny, "custom-x": custom]
        s.packs.hiddenPackIDs = ["goat"]

        s.usb.enabled = true
        s.usb.packID = "man"
        s.usb.useVoiceClips = false
        s.usb.playForUnlistedDevices = false
        s.usb.playOnAttach = false
        s.usb.playOnDetach = false
        s.usb.volume = 0.7
        var r1 = USBDeviceRule()
        r1.id = ruleID1
        r1.name = "隨身碟"
        r1.match.vendorID = 0x0781
        r1.match.productID = 0x5581
        r1.match.serial = "4C530001"
        r1.match.productName = "Ultra"
        r1.match.category = .storage
        r1.attach = .file(packID: "custom-x", file: "a.caf")
        r1.detach = .none
        r1.volume = 0.5
        r1.enabled = false
        var r2 = USBDeviceRule()
        r2.id = ruleID2
        r2.name = "滑鼠"
        r2.match.vendorID = 1133
        r2.attach = .pack(id: "usb", key: nil)
        r2.detach = .pack(id: "lid", key: EventKey.lidClose)
        s.usb.rules = [r1, r2]

        s.lid.creakEnabled = true
        s.lid.creakPackID = "creak-soft"
        s.lid.creakVolume = 0.5
        s.lid.openCloseEnabled = true
        s.lid.openSound = .pack(id: "custom-x", key: nil)
        s.lid.closeSound = .none
        s.lid.openCloseVolume = 0.6
        s.lid.closeTriggerAngle = 40
        s.lid.openTriggerAngle = 12
        s.lid.duckCreakDuringOpenClose = false

        s.lidEffects.enabled = true
        s.lidEffects.style = .mist
        s.lidEffects.customization = .custom
        s.lidEffects.custom.tilt = 1.5
        s.lidEffects.custom.blur = 0.5
        s.lidEffects.custom.shade = 0.75
        s.lidEffects.engageAngle = 100

        s.power.enabled = true
        s.power.connectSound = .file(packID: "custom-x", file: "plug.caf")
        s.power.disconnectSound = .packDefault
        s.power.volume = 0.9
        var c1 = ChargerRule()
        c1.id = chargerID1
        c1.name = "MagSafe"
        c1.match.minWatts = 60
        c1.match.maxWatts = 140
        c1.match.nameContains = "MagSafe"
        c1.match.familyCode = 7
        c1.connect = .none
        c1.disconnect = .pack(id: "usb", key: EventKey.powerDisconnect)
        c1.volume = 0.3
        c1.enabled = false
        s.power.chargerRules = [c1]

        s.antiTheft.enabled = true
        s.antiTheft.armOnLock = false
        s.antiTheft.armingDelay = 30
        s.antiTheft.sensitivity = 0.9
        s.antiTheft.motionTriggers = false
        s.antiTheft.lidTriggers = false
        s.antiTheft.powerUnplugTriggers = true
        s.antiTheft.usbTriggers = true
        s.antiTheft.siren = .voicePack
        s.antiTheft.sirenPackID = "alarm-x"
        s.antiTheft.sirenVoicePackID = "scream"
        s.antiTheft.overrideSystemVolume = false
        s.antiTheft.playArmCues = false
        s.antiTheft.escalateOnTouch = false
        s.antiTheft.maxAlarmSeconds = 300
        s.antiTheft.swapWallpaper = false
        s.antiTheft.customWallpaperPath = "/Users/x/Pictures/alarm.png"
        s.antiTheft.selfieEnabled = true
        s.antiTheft.selfieCount = 5
        s.antiTheft.selfieInterval = 2.5
        s.antiTheft.copySelfiesToICloud = true
        s.antiTheft.keepAwakeLidClosed = true

        s.motionCues.enabled = true
        s.motionCues.look = .ice
        s.motionCues.size = 20
        s.motionCues.spread = 0.3
        s.motionCues.visibility = 0.4
        s.motionCues.dotsPerSide = 12
        s.motionCues.sensitivity = .responsive
        s.motionCues.reverseHorizontal = true
        s.motionCues.reverseVertical = true

        s.advanced.reportIntervalUS = 2500
        s.advanced.detectorEngine = .vote
        s.advanced.typingGuard = false
        s.advanced.lidMotionGuard = false
        s.advanced.plugImpactSuppression = 2.5
        s.advanced.impactLookahead = 0.1
        s.advanced.arbiterWindow = 2
        s.advanced.audioIdleSuspendOnBattery = 60
        s.advanced.audioIdleSuspendOnAC = 600
        return s
    }

    // MARK: JSON trees

    static func tree<E: Encodable>(_ value: E) -> Object {
        let data = try! JSONEncoder().encode(value)
        return try! JSONSerialization.jsonObject(with: data) as! Object
    }

    static func data(_ tree: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: tree, options: [.sortedKeys])
    }

    static func data(_ json: String) -> Data { Data(json.utf8) }

    /// Strict decode (plain JSONDecoder): the reference for "what the document means".
    static func exact(_ tree: Object) throws -> SlapperSettings {
        try JSONDecoder().decode(SlapperSettings.self, from: data(tree))
    }

    static func value(at path: [String], in tree: Object) -> Any? {
        var node: Any? = tree
        for key in path { node = (node as? Object)?[key] }
        return node
    }

    /// `tree` with `value` at `path` (nil removes the key). Intermediate objects are created as needed.
    static func setting(_ value: Any?, at path: [String], in tree: Object) -> Object {
        guard let key = path.first else { return tree }
        var out = tree
        if path.count == 1 {
            out[key] = value
        } else {
            out[key] = setting(value, at: Array(path.dropFirst()), in: out[key] as? Object ?? [:])
        }
        return out
    }

    static func isSoundRef(_ node: Any) -> Bool {
        guard let object = node as? Object, object.count == 1,
              let d = try? JSONSerialization.data(withJSONObject: object) else { return false }
        return (try? JSONDecoder().decode(SoundRef.self, from: d)) != nil
    }

    /// Paths of every leaf (scalar, array, SoundRef) reachable through objects.
    static func leafPaths(_ tree: Object, prefix: [String] = []) -> [[String]] {
        tree.keys.sorted().flatMap { key -> [[String]] in
            let node = tree[key]!
            if let object = node as? Object, !isSoundRef(object), !object.isEmpty {
                return leafPaths(object, prefix: prefix + [key])
            }
            return [prefix + [key]]
        }
    }

    /// Paths of every struct/map object (not SoundRef) below the root.
    static func objectPaths(_ tree: Object, prefix: [String] = []) -> [[String]] {
        tree.keys.sorted().flatMap { key -> [[String]] in
            guard let object = tree[key] as? Object, !isSoundRef(object) else { return [] }
            return [prefix + [key]] + objectPaths(object, prefix: prefix + [key])
        }
    }

    static func jsonEqual(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case let (a?, b?): (a as AnyObject).isEqual(b as AnyObject)
        default: false
        }
    }

    static func isBool(_ node: Any) -> Bool {
        guard let n = node as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    /// A value of the wrong JSON type for the leaf `node`.
    static func wrongType(for node: Any) -> Any {
        if node is String { return 12345 }
        if isBool(node) { return "yes" }
        if node is NSNumber { return "fast" }
        if node is [Any] { return "not an array" }
        return 7                                           // objects (SoundRef, maps, structs)
    }

    // MARK: Reflection

    /// Every Double stored anywhere in `value` (fields, optionals, arrays, dictionaries, enum payloads).
    static func doubles(in value: Any) -> [Double] {
        if let d = value as? Double { return [d] }
        return Mirror(reflecting: value).children.flatMap { doubles(in: $0.value) }
    }
}
