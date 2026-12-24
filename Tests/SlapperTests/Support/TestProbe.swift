// TestProbe.swift — records what the views ask the controller for (SlapperModelHandler), in place of B-ui's
// copy-only model fakes: the real SlapperModel forwards previews to its handler, which here only records.
import Foundation
import SlapCore
@testable import Slapper

@MainActor
enum UITestProbe {
    static var calls: [String] = []
    static func record(_ s: String) { calls.append(s) }
    static func reset() { calls = [] }
}

/// The model's handler in view tests: nothing plays, nothing is scanned; previews are recorded.
@MainActor
final class ProbeHandler: SlapperModelHandler {
    static let shared = ProbeHandler()       // SlapperModel.handler is weak

    func modelRescanPacks() { UITestProbe.record("rescan") }
    func modelImportPacks(_ urls: [URL], suggestedName: String) { UITestProbe.record("import \(urls.count)") }
    func modelRemovePack(id: String) { UITestProbe.record("remove \(id)") }
    func modelPreviewSlapPack(id: String) { UITestProbe.record("previewSlapPack \(id)") }
    func modelSlapTestChanged(running: Bool) {}
    func modelCounterReset(lifetimeBefore: Int, sessionBefore: Int) {}
    func modelSettingsReset(includingCounter: Bool) {}
    func modelOnboardingFinished(intent: OnboardingIntent) {}
    func modelPreview(_ ref: SoundRef, defaultKey: String, modePackID: String) {
        UITestProbe.record("preview \(ref) key=\(defaultKey) mode=\(modePackID)")
    }
}
