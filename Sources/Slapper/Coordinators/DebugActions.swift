// DebugActions.swift — SLAPPER_DEBUG_ACTIONS: scripted UI actions for silent automated checks (development only).
//
// Each item calls the same SlapperModel method the UI calls, at <t> seconds after launch (main queue):
//   import=<path>                 importPacks([path], suggestedName: like the drop zone)
//   select=<packID>               settings.slap.packID = packID
//   preview[=<packID>]            previewSlapPack (default: the selected pack)
//   slapTest.start / slapTest.stop
//   resetAll / resetAll=counter   resetAllSettings(includingCounter: false / true)
//   resetCount
//   finishOnboarding=<slap|antiTheft|both>
//   showOnboarding                showOnboardingAgain() and open the welcome window
//   rescan
//   settings[=<general|slap|packs|usb|lid|power|antiTheft|motionCues|lidEffects|about>]   open the Settings window
//                                 (on that tab; automated checks never open it)
//   usb.learn / usb.learn.cancel  learnNextUSBDevice = true / false (the USB tab's 學習下一個裝置 / 取消)
//   usb.learn.save                save the captured learnedRuleDraft as a rule (the rule editor's 建立規則)
//   previewSlot=<usb.attach|usb.detach|lid.open|lid.close|lid.creak|power.connect|power.disconnect>
//                                 preview a slot with the current settings, as its ▶ button does
// Phase C (the same SlapperModel calls as the buttons; under SLAPPER_SAFE_MODE nothing prompts):
//   antiTheft.arm                 armAntiTheftNow() (立即開始警戒)
//   antiTheft.disarm              disarmAntiTheft() (解除警戒…: Touch ID / password; refused without a sheet in SAFE_MODE)
//   keepAwake.on / keepAwake.off  setKeepAwake(true / false) (on: refused before KeepAwakeGuard in SAFE_MODE / MUTE)
//   keepAwake.repair              repairKeepAwake() (refused before KeepAwakeGuard in SAFE_MODE / MUTE)
//   testSiren                     testSiren() (a few seconds at level 1; muted runs log only)
//   testSelfie                    testSelfie() (測試拍照; SAFE_MODE never opens the camera, SLAPPER_SELFIE_DRY_RUN takes
//                                 a generated picture)
//   motionCues.recenter / motionCues.reset / lidEffects.preview
//   setting=<switch>:<on|off>     a switch, as its toggle: slap.enabled, usb.enabled, usb.followSlapPack,
//                                 antiTheft.enabled, antiTheft.usbTriggers, motionCues.enabled,
//                                 motionCues.runInLowPowerMode, lidEffects.enabled, lidEffects.runInLowPowerMode,
//                                 lid.creakEnabled, lid.openCloseEnabled, power.enabled, usb.playOnAttach,
//                                 usb.playOnDetach, antiTheft.playArmCues, antiTheft.motionTriggers
// Comma-separated, e.g. "import=/tmp/x@2,select=custom-x@6". Paths therefore cannot contain "," or "@".
import Foundation
import SlapCore

struct DebugAction: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case importPath(String)
        case select(String)
        case preview(String?)
        case slapTestStart, slapTestStop
        case resetAll(includingCounter: Bool)
        case resetCount
        case finishOnboarding(OnboardingIntent)
        case showOnboarding
        case rescan
        case settings(SettingsTab?)
        case usbLearn(Bool)
        case usbLearnSave
        case previewSlot(String)
        // Phase C
        case antiTheftArm, antiTheftDisarm
        case keepAwake(Bool)
        case keepAwakeRepair
        case testSiren
        case testSelfie
        case motionCuesRecenter, motionCuesReset, lidEffectsPreview
        case setting(String, Bool)
    }

    /// The switches `setting=` may flip.
    static let settingSwitches = ["slap.enabled", "usb.enabled", "usb.followSlapPack", "antiTheft.enabled",
                                  "antiTheft.usbTriggers", "motionCues.enabled", "motionCues.runInLowPowerMode",
                                  "lidEffects.enabled", "lidEffects.runInLowPowerMode", "lid.creakEnabled",
                                  "lid.openCloseEnabled", "power.enabled", "usb.playOnAttach", "usb.playOnDetach",
                                  "antiTheft.playArmCues", "antiTheft.motionTriggers"]

    static let previewSlots = [EventKey.usbAttach, EventKey.usbDetach, EventKey.lidOpen, EventKey.lidClose,
                               EventKey.lidCreak, EventKey.powerConnect, EventKey.powerDisconnect]

    var at: Double
    var kind: Kind
    var raw: String

    /// Items in time order (stable) and per-item errors.
    static func parse(_ spec: String) -> (actions: [DebugAction], errors: [String]) {
        var actions: [DebugAction] = []
        var errors: [String] = []
        for (index, part) in spec.split(separator: ",").enumerated() {
            let raw = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty { continue }
            guard let atIndex = raw.lastIndex(of: "@"),
                  let t = Double(raw[raw.index(after: atIndex)...].trimmingCharacters(in: .whitespaces)),
                  t.isFinite, t >= 0 else {
                errors.append("item \(index + 1) '\(raw)': missing or bad '@<seconds>'")
                continue
            }
            let body = String(raw[..<atIndex]).trimmingCharacters(in: .whitespaces)
            var name = body
            var value: String?
            if let eq = body.firstIndex(of: "=") {
                name = String(body[..<eq]).trimmingCharacters(in: .whitespaces)
                value = String(body[body.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            }
            let kind: Kind?
            switch (name, value) {
            case ("import", let v?) where !v.isEmpty: kind = .importPath((v as NSString).expandingTildeInPath)
            case ("select", let v?) where !v.isEmpty: kind = .select(v)
            case ("preview", let v): kind = .preview(v?.isEmpty == false ? v : nil)
            case ("slapTest.start", nil): kind = .slapTestStart
            case ("slapTest.stop", nil): kind = .slapTestStop
            case ("resetAll", nil): kind = .resetAll(includingCounter: false)
            case ("resetAll", "counter"?): kind = .resetAll(includingCounter: true)
            case ("resetCount", nil): kind = .resetCount
            case ("finishOnboarding", let v?): kind = OnboardingIntent(rawValue: v).map { .finishOnboarding($0) }
            case ("showOnboarding", nil): kind = .showOnboarding
            case ("rescan", nil): kind = .rescan
            case ("settings", nil): kind = .settings(nil)
            case ("settings", let v?): kind = SettingsTab(rawValue: v).map { .settings($0) }
            case ("usb.learn", nil): kind = .usbLearn(true)
            case ("usb.learn.cancel", nil): kind = .usbLearn(false)
            case ("usb.learn.save", nil): kind = .usbLearnSave
            case ("previewSlot", let v?) where previewSlots.contains(v): kind = .previewSlot(v)
            case ("antiTheft.arm", nil): kind = .antiTheftArm
            case ("antiTheft.disarm", nil): kind = .antiTheftDisarm
            case ("keepAwake.on", nil): kind = .keepAwake(true)
            case ("keepAwake.off", nil): kind = .keepAwake(false)
            case ("keepAwake.repair", nil): kind = .keepAwakeRepair
            case ("testSiren", nil): kind = .testSiren
            case ("testSelfie", nil): kind = .testSelfie
            case ("motionCues.recenter", nil): kind = .motionCuesRecenter
            case ("motionCues.reset", nil): kind = .motionCuesReset
            case ("lidEffects.preview", nil): kind = .lidEffectsPreview
            case ("setting", let v?):
                let parts = v.split(separator: ":").map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count == 2, settingSwitches.contains(parts[0]), ["on", "off"].contains(parts[1]) {
                    kind = .setting(parts[0], parts[1] == "on")
                } else {
                    kind = nil
                }
            default: kind = nil
            }
            guard let kind else {
                errors.append("item \(index + 1) '\(raw)': unknown action")
                continue
            }
            actions.append(DebugAction(at: t, kind: kind, raw: raw))
        }
        let sorted = actions.enumerated().sorted { a, b in
            a.element.at != b.element.at ? a.element.at < b.element.at : a.offset < b.offset
        }.map(\.element)
        return (sorted, errors)
    }
}
