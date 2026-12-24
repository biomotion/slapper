// PowerRules.swift — charger connect/disconnect (beyond SlapMac).
// Pure and deterministic: snapshots come from SlapHardware's PowerSourceMonitor, time is MonotonicClock seconds.
import Foundation

/// Turns PowerSourceSnapshot updates (kIOPSNotifyPowerSource fires for many reasons) into AC ↔ battery edges.
/// The first snapshot only sets the baseline (no edge). Flapping within `debounce` collapses into nothing.
///
/// Trailing-edge debounce: a change of `onExternalPower` is reported only once the state has held for
/// `debounce` seconds and still differs from the last reported state, so a momentary dropout (AC → battery → AC
/// within 0.3 s) or a plug pulled out again at once reports nothing, and a cable that bounces reports one edge.
/// - `ingest` returns the edge when a snapshot arrives after the hold has passed; otherwise the caller asks
///   `settle(at:)` at `pendingDeadline` (a timer). `pendingSince` is when the pending state was entered (the
///   edge's own time).
/// - Snapshots without a change (percentage, charging state, adapter details arriving late) never start or
///   extend the hold, but keep the adapter up to date.
/// - `debounce` ≤ 0 (or non-finite) disables the hold: `ingest` reports every change at once.
/// - Time going backwards ends the hold (as Cooldown re-arms).
public struct PowerEdgeDetector: Sendable {
    public var debounce: Double = 0.3

    /// The latest observed state: nil until the baseline snapshot.
    public private(set) var onExternalPower: Bool?
    /// The state last reported (or the baseline).
    private var reported: Bool?
    /// Time of the last change of the observed state; the hold runs from here.
    private var lastChange: Double?
    /// Details of the connection observed now (a new connection never reuses a previous charger's details).
    private var currentAdapter: PowerAdapterInfo?
    /// Details of the connection last reported (reported with its .disconnected).
    private var reportedAdapter: PowerAdapterInfo?

    public init() {
        onExternalPower = nil
        reported = nil
        lastChange = nil
        currentAdapter = nil
        reportedAdapter = nil
    }

    /// The edge (and the adapter for .connected, else the adapter of the connection that ended) or nil.
    public mutating func ingest(_ snapshot: PowerSourceSnapshot, at t: Double) -> (PowerEdge, PowerAdapterInfo?)? {
        let ac = snapshot.onExternalPower
        guard let observed = onExternalPower else {
            onExternalPower = ac
            reported = ac
            currentAdapter = ac ? snapshot.adapter : nil
            reportedAdapter = currentAdapter
            return nil
        }
        if ac != observed {
            onExternalPower = ac
            lastChange = t
            currentAdapter = ac ? snapshot.adapter : nil
        } else if ac, let adapter = snapshot.adapter {
            currentAdapter = adapter
            if reported == true { reportedAdapter = adapter }      // late details of the reported connection
        }
        return settle(at: t)
    }

    /// The pending edge if the state has held for `debounce` at `t`, else nil (also when nothing is pending).
    public mutating func settle(at t: Double) -> (PowerEdge, PowerAdapterInfo?)? {
        guard let observed = onExternalPower, let last = reported, observed != last, !isHolding(at: t) else { return nil }
        reported = observed
        if observed {
            reportedAdapter = currentAdapter
            return (.connected, currentAdapter)
        }
        let adapter = reportedAdapter
        reportedAdapter = nil
        return (.disconnected, adapter)
    }

    /// When `settle` will report the pending change (nil when none is pending).
    public var pendingDeadline: Double? {
        guard let since = pendingSince else { return nil }
        return holdEnabled ? since + debounce : since
    }

    /// When the observed state that is not reported yet was entered (nil when none is pending).
    public var pendingSince: Double? {
        guard let observed = onExternalPower, let last = reported, observed != last else { return nil }
        return lastChange
    }

    /// Forgets the state: the next snapshot is a new baseline (e.g. after the monitor restarts).
    public mutating func reset() {
        self = PowerEdgeDetector(debounce: debounce)
    }

    private init(debounce: Double) {
        self.init()
        self.debounce = debounce
    }

    private var holdEnabled: Bool { debounce.isFinite && debounce > 0 }

    private func isHolding(at t: Double) -> Bool {
        guard let lastChange, holdEnabled, t.isFinite else { return false }
        let dt = t - lastChange
        return dt >= 0 && dt < debounce - 1e-9          // a timer at lastChange + debounce always settles
    }
}

public enum ChargerRuleEngine {
    /// True if every set field of `match` matches `adapter` (nil adapter matches only an empty match).
    ///
    /// minWatts / maxWatts are inclusive and need the adapter's watts; nameContains is a trimmed, case- and
    /// width-insensitive substring of the adapter name (empty = unset); familyCode compares as 32-bit values
    /// (IOKit reports some family codes as negative Int32).
    public static func matches(_ match: ChargerMatch, _ adapter: PowerAdapterInfo?) -> Bool {
        let name = RuleMatchText.nonEmpty(match.nameContains)
        guard let adapter else {
            return match.minWatts == nil && match.maxWatts == nil && name == nil && match.familyCode == nil
        }
        if let minWatts = match.minWatts {
            guard let watts = adapter.watts, watts >= minWatts else { return false }
        }
        if let maxWatts = match.maxWatts {
            guard let watts = adapter.watts, watts <= maxWatts else { return false }
        }
        if let name {
            guard RuleMatchText.contains(adapter.name, name) else { return false }
        }
        if let family = match.familyCode {
            guard let code = adapter.familyCode,
                  Int32(truncatingIfNeeded: code) == Int32(truncatingIfNeeded: family) else { return false }
        }
        return true
    }

    /// First enabled matching rule's sound for the edge, else the mode's connect/disconnect sound.
    /// Returns the sound and its volume (rule volume × mode volume).
    ///
    /// Rules are tried in list order (not by specificity). A rule slot left at `.packDefault` means "the mode's
    /// sound" (connectSound / disconnectSound); `.none` stays silent. Volumes are clamped to 0…1.
    public static func sound(for edge: PowerEdge, adapter: PowerAdapterInfo?, settings: PowerModeSettings) -> (SoundRef, Double) {
        let modeSound = edge == .connected ? settings.connectSound : settings.disconnectSound
        let modeVolume = RuleMatchText.unit(settings.volume)
        guard let rule = settings.chargerRules.first(where: { $0.enabled && matches($0.match, adapter) }) else {
            return (modeSound, modeVolume)
        }
        let slot = edge == .connected ? rule.connect : rule.disconnect
        return (slot == .packDefault ? modeSound : slot, RuleMatchText.unit(rule.volume) * modeVolume)
    }
}
