// UILogic.swift — the decisions the views make, as pure functions on SlapperSettings / PackSummary values
// (slider quantisation, which packs a picker lists, the effective play mode, override editing, the onboarding
// page flow). Views stay thin; these are what the UI checks exercise.
import Foundation
import SlapCore

// MARK: - Sliders

enum SliderMath {
    /// Snaps a slider value to `step` inside `range` (also cleans NaN/∞ to the lower bound), so dragging writes
    /// a bounded number of distinct settings instead of one per pixel.
    static func quantize(_ value: Double, step: Double, in range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return range.lowerBound }
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        guard step > 0 else { return clamped }
        let steps = ((clamped - range.lowerBound) / step).rounded()
        let snapped = range.lowerBound + steps * step
        // Round away binary noise (0.1 + 3·0.05 = 0.25000000000000006) at 1e-9.
        let cleaned = (snapped * 1e9).rounded() / 1e9
        return min(max(cleaned, range.lowerBound), range.upperBound)
    }
}

/// Ranges and steps of the v2 sliders (SlapperSettings.sanitized() enforces the same ranges).
enum SliderSpec {
    static let sensitivity: ClosedRange<Double> = 0...1
    static let sensitivityStep = 0.01
    static let cooldown: ClosedRange<Double> = 0.1...3.0
    static let cooldownStep = 0.05
    static let volume: ClosedRange<Double> = 0...1
    static let volumeStep = 0.01
    static let packGain: ClosedRange<Double> = 0...2
    static let packGainStep = 0.05
    static let flashStrength: ClosedRange<Double> = 0...1
    static let flashStrengthStep = 0.05
    /// advanced.plugImpactSuppression / impactLookahead (SettingsLimits).
    static let plugSuppression: ClosedRange<Double> = SettingsLimits.plugImpactSuppression
    static let impactLookahead: ClosedRange<Double> = SettingsLimits.impactLookahead
}

// MARK: - Menu bar display

enum MenuBarDisplayChoices {
    /// Slap count, live hinge angle (Phase B: keeps the lid sensor polling) and icon only.
    static let available: [MenuBarDisplay] = [.slapCount, .lidAngle, .iconOnly]

    /// The offered choices plus the current value, so a stored value never leaves the picker without a tag.
    static func including(_ current: MenuBarDisplay) -> [MenuBarDisplay] {
        var values = available
        if !values.contains(current) { values.append(current) }
        return MenuBarDisplay.allCases.filter(values.contains)
    }

    /// As `including`, without the angle on a Mac that has no lid angle sensor (unless it is the stored value).
    static func choices(current: MenuBarDisplay, lidSensorAvailable: Bool) -> [MenuBarDisplay] {
        including(current).filter { $0 != .lidAngle || lidSensorAvailable || current == .lidAngle }
    }
}

// MARK: - Packs

enum PackListLogic {
    /// Packs the slap-pack picker lists: anything with slap sounds that is not an event/alarm pack. Hidden packs
    /// are left out unless selected. Order: shipped packs before imported ones; then voice → effect → combo →
    /// custom; then by name (localizedStandardCompare), then id.
    static func slapPacks(_ packs: [PackSummary], settings: SlapperSettings) -> [PackSummary] {
        packs.filter { p in
            isSlapCapable(p) && (!settings.packs.hiddenPackIDs.contains(p.id) || p.id == settings.slap.packID)
        }
        .sorted(by: pickerOrder)
    }

    static func pickerOrder(_ a: PackSummary, _ b: PackSummary) -> Bool {
        let sa = a.source == .user ? 1 : 0, sb = b.source == .user ? 1 : 0
        if sa != sb { return sa < sb }
        let ca = categoryRank(a.category), cb = categoryRank(b.category)
        if ca != cb { return ca < cb }
        switch a.name.localizedStandardCompare(b.name) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return a.id < b.id
        }
    }

    private static func categoryRank(_ c: PackCategory) -> Int {
        switch c {
        case .voice: 0
        case .effect: 1
        case .combo: 2
        case .custom: 3
        case .event: 4
        case .alarm: 5
        }
    }

    /// Everything else (event, alarm, packs without slap sounds) — listed for information, reveal and removal.
    static func otherPacks(_ packs: [PackSummary], settings: SlapperSettings) -> [PackSummary] {
        packs.filter { !isSlapCapable($0) }
    }

    /// Slap-capable packs currently hidden from the picker.
    static func hiddenSlapPacks(_ packs: [PackSummary], settings: SlapperSettings) -> [PackSummary] {
        packs.filter { isSlapCapable($0) && settings.packs.hiddenPackIDs.contains($0.id) && $0.id != settings.slap.packID }
    }

    static func isSlapCapable(_ p: PackSummary) -> Bool {
        p.hasSlapSounds && p.category != .event && p.category != .alarm
    }

    /// The play mode asked for `summary`: the global slap override, else the per-pack override, else the pack's
    /// own (manifest or inferred) mode.
    static func requestedPlayMode(for summary: PackSummary, settings: SlapperSettings) -> PlayMode {
        settings.slap.playModeOverride ?? settings.packs.overrides[summary.id]?.playMode ?? summary.playMode
    }

    /// The play mode the slap mode will actually use for `summary`: the requested one after the pack fallbacks
    /// SlapPlanner applies (PlayMode.resolved: e.g. combo without combo.hit* clips plays tiered).
    static func effectivePlayMode(for summary: PackSummary, settings: SlapperSettings) -> PlayMode {
        requestedPlayMode(for: summary, settings: settings).resolved(forKeys: summary.keys)
    }

    /// Modes the pack can really play (the per-pack picker offers these).
    static func supportedPlayModes(for summary: PackSummary) -> [PlayMode] {
        PlayMode.allCases.filter { $0.resolved(forKeys: summary.keys) == $0 }
    }

    /// Shown under the picker when the requested mode falls back (nil when it plays as asked).
    static func playModeFallbackNote(for summary: PackSummary, settings: SlapperSettings) -> String? {
        let requested = requestedPlayMode(for: summary, settings: settings)
        let effective = effectivePlayMode(for: summary, settings: settings)
        guard requested != effective else { return nil }
        let missing = requested == .combo ? "連擊用的打擊音效（combo.hit）" : "完整的拍打音效清單（slap 群組）"
        return "這個音效包沒有\(missing)，不能用「\(L10n.playMode(requested))」，會改用「\(L10n.playMode(effective))」播放。"
    }

    /// The combo chain window of the built-in combo config (a hit more than this after the previous one starts a
    /// new chain). Cooldown-rejected hits never count, so a cooldown above it means no combo can build up.
    static let comboChainWindow = ComboConfig().chainWindow

    static func cooldownBlocksCombo(_ settings: SlapperSettings) -> Bool {
        settings.slap.cooldown > comboChainWindow + 1e-9
    }

    /// Per-pack play-mode override; nil restores the pack's own mode. Empty overrides are removed.
    static func setPlayMode(_ mode: PlayMode?, packID: String, in settings: inout SlapperSettings) {
        var o = settings.packs.overrides[packID] ?? PackOverride()
        o.playMode = mode
        store(o, packID: packID, in: &settings)
    }

    /// Per-pack gain override (0...2); nil or 1 restores the default. Empty overrides are removed.
    static func setGain(_ gain: Double?, packID: String, in settings: inout SlapperSettings) {
        var o = settings.packs.overrides[packID] ?? PackOverride()
        if let gain, gain.isFinite, abs(gain - 1) > 0.0001 {
            o.gain = min(max(gain, SliderSpec.packGain.lowerBound), SliderSpec.packGain.upperBound)
        } else {
            o.gain = nil
        }
        store(o, packID: packID, in: &settings)
    }

    static func gain(packID: String, settings: SlapperSettings) -> Double {
        settings.packs.overrides[packID]?.gain ?? 1
    }

    static func setHidden(_ hidden: Bool, packID: String, in settings: inout SlapperSettings) {
        var ids = settings.packs.hiddenPackIDs.filter { $0 != packID }
        if hidden { ids.append(packID) }
        settings.packs.hiddenPackIDs = ids
    }

    /// A content warning must be confirmed before the pack is first selected or previewed.
    static func needsWarning(_ summary: PackSummary, settings: SlapperSettings) -> Bool {
        guard let w = summary.contentWarning, !w.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return !settings.general.acknowledgedPackWarnings.contains(summary.id)
    }

    /// Only imported packs can be removed (moved to the Trash).
    static func canRemove(_ summary: PackSummary) -> Bool { summary.source == .user }

    /// Pack name suggested for an import: a single folder → its name; a single file → its stem; several items in
    /// one folder → that folder's name; otherwise "自訂音效".
    static func suggestedImportName(for urls: [URL]) -> String {
        let fallback = "自訂音效"
        guard let first = urls.first else { return fallback }
        if urls.count == 1 {
            let name = isDirectory(first) ? first.lastPathComponent : first.deletingPathExtension().lastPathComponent
            return clean(name) ?? fallback
        }
        let parents = Set(urls.map { $0.deletingLastPathComponent().standardizedFileURL.path })
        if parents.count == 1, let parent = urls.first?.deletingLastPathComponent().lastPathComponent {
            return clean(parent) ?? fallback
        }
        return fallback
    }

    /// SF Symbol shown for packs whose manifest has no `symbol`.
    static func defaultSymbol(for category: PackCategory) -> String {
        switch category {
        case .voice: "person.wave.2.fill"
        case .effect: "sparkles"
        case .event: "bolt.fill"
        case .combo: "figure.boxing"
        case .alarm: "bell.and.waves.left.and.right.fill"
        case .custom: "folder.fill"
        }
    }

    /// True if `symbol` looks like an SF Symbol name (ASCII letters, digits and dots) rather than an emoji.
    static func looksLikeSFSymbol(_ symbol: String) -> Bool {
        !symbol.isEmpty && symbol.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == ".") }
    }

    private static func store(_ o: PackOverride, packID: String, in settings: inout SlapperSettings) {
        settings.packs.overrides[packID] = (o == PackOverride()) ? nil : o
    }

    private static func isDirectory(_ url: URL) -> Bool {
        if let v = try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory { return v }
        return url.hasDirectoryPath
    }

    private static func clean(_ name: String) -> String? {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || t == "/" ? nil : t
    }
}

// MARK: - Onboarding

/// The pages of the welcome flow. The model's OnboardingStep has no "reminder" case, so the reminder page is
/// the second half of `.welcome` (tracked by the view).
enum OnboardingPage: Int, CaseIterable, Equatable {
    case welcome, reminder, intent, slapTest, done
}

enum OnboardingFlow {
    /// The onboarding version this UI implements (general.onboardingCompletedVersion after finishing).
    static let currentVersion = 1

    /// First launch (or never finished) and not suppressed by SLAPPER_SKIP_ONBOARDING=1.
    static func shouldShow(settings: SlapperSettings, environment: [String: String]) -> Bool {
        if let v = environment["SLAPPER_SKIP_ONBOARDING"]?.lowercased(), ["1", "true", "yes", "on"].contains(v) {
            return false
        }
        return settings.general.onboardingCompletedVersion < currentVersion
    }

    static func page(step: OnboardingStep, reminderShown: Bool) -> OnboardingPage {
        switch step {
        case .welcome: reminderShown ? .reminder : .welcome
        case .intent: .intent
        case .slapTest: .slapTest
        case .done: .done
        }
    }

    static func step(for page: OnboardingPage) -> OnboardingStep {
        switch page {
        case .welcome, .reminder: .welcome
        case .intent: .intent
        case .slapTest: .slapTest
        case .done: .done
        }
    }

    static func next(after page: OnboardingPage) -> OnboardingPage? {
        OnboardingPage(rawValue: page.rawValue + 1)
    }

    static func previous(before page: OnboardingPage) -> OnboardingPage? {
        OnboardingPage(rawValue: page.rawValue - 1)
    }

    /// The page after `page` for the intent picked: 防盜 goes from the intent page straight to 完成 (no slap test).
    static func next(after page: OnboardingPage, intent: OnboardingIntent) -> OnboardingPage? {
        if page == .intent && intent == .antiTheft { return .done }
        return next(after: page)
    }

    /// The flow ran to the end before (重新顯示歡迎流程…): finishing it again switches the modes as picked.
    static func isRerun(settings: SlapperSettings) -> Bool {
        settings.general.onboardingCompletedVersion >= 1
    }

    /// The intent matching the current switches: both on → 兩者都要, only Anti-Theft → 防盜, otherwise 拍打. Used to
    /// pre-select the card on a re-run, so finishing without a new pick leaves both switches as they are.
    static func intent(slapOn: Bool, antiTheftOn: Bool) -> OnboardingIntent {
        if slapOn && antiTheftOn { return .both }
        if antiTheftOn { return .antiTheft }
        return .slap
    }

    /// The card selected before the user picks one: on a re-run the current switches, else the stored intent
    /// (normally none) or 拍打.
    static func preselectedIntent(settings: SlapperSettings) -> OnboardingIntent {
        if isRerun(settings: settings) {
            return intent(slapOn: settings.slap.enabled, antiTheftOn: settings.antiTheft.enabled)
        }
        return settings.general.onboardingIntent ?? .slap
    }

    /// The 開始之前 page mentions content warnings only when some pack has one.
    static func hasContentWarnings(_ packs: [PackSummary]) -> Bool {
        packs.contains { !($0.contentWarning ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// The preset nearest to a 觸發力道 slider position (its label is the readout: 很輕 … 很用力).
    static func nearestPreset(slider s: Double) -> SensitivityPreset {
        let v = s.isFinite ? min(max(s, 0), 1) : SensitivityPreset.high.sliderPosition
        return SensitivityPreset.allCases.min { abs($0.sliderPosition - v) < abs($1.sliderPosition - v) } ?? .high
    }

    /// One detected hit passes the slap test.
    static func slapTestPassed(_ t: SlapTestState) -> Bool { t.detectedHits >= 1 }

    /// 0...1 fill of the live force meter.
    static func meterFraction(_ g: Double, fullScale: Double) -> Double {
        guard g.isFinite, fullScale > 0 else { return 0 }
        return min(max(g / fullScale, 0), 1)
    }

    /// Meter full scale: at least 1.5 g, and at least 3× the trigger threshold so the marker sits inside.
    static func meterFullScale(threshold: Double) -> Double {
        guard threshold.isFinite else { return 1.5 }
        return max(1.5, threshold * 3)
    }
}

// MARK: - Notices

enum NoticeStyle {
    static func symbol(_ kind: AppNotice.Kind) -> String {
        switch kind {
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    /// Errors first, then warnings, then info; stable within a kind.
    static func sorted(_ notices: [AppNotice]) -> [AppNotice] {
        func rank(_ k: AppNotice.Kind) -> Int {
            switch k {
            case .error: 0
            case .warning: 1
            case .info: 2
            }
        }
        return notices.enumerated().sorted { a, b in
            rank(a.element.kind) != rank(b.element.kind) ? rank(a.element.kind) < rank(b.element.kind) : a.offset < b.offset
        }.map(\.element)
    }
}
