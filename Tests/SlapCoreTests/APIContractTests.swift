// Compile-time check that the public API the app and the other modules were written against (the original
// SlapCore stub) is unchanged. Plain `import` on purpose: only public declarations are visible here.
import Foundation
import Testing
import SlapCore

private func sendable<T: Sendable>(_: T.Type) {}
private func codable<T: Codable & Equatable>(_: T.Type) {}

@Test("public SlapCore API matches the integration contract")
func publicAPIContract() throws {
    // ImpactDetector
    let makeDetector: (DetectorConfig) -> ImpactDetector = ImpactDetector.init(config:)
    let d = makeDetector(.preset(.high))
    let process: (IMUSample) -> ImpactEvent? = d.process
    let reset: () -> Void = d.reset
    let _: ReferenceWritableKeyPath<ImpactDetector, DetectorConfig> = \ImpactDetector.config
    let _: KeyPath<ImpactDetector, Double> = \ImpactDetector.lastLinearG
    let _: KeyPath<ImpactDetector, Double> = \ImpactDetector.currentThreshold
    #expect(process(IMUSample(t: 0, x: 0, y: 0, z: -1)) == nil)
    reset()

    // GateConfig / ImpactGate
    codable(GateConfig.self)
    sendable(GateConfig.self)
    var gc = GateConfig()
    gc.typingWindow = 0.08
    gc.typingOverrideG = 0.5
    gc.playbackFactor = 2.0
    sendable(ImpactGate.self)
    var gate = ImpactGate()
    gate = ImpactGate(config: gc)
    gate.config = gc
    let evaluate: (ImpactEvent, DetectorContext, DetectorConfig) -> GateDecision = gate.evaluate(_:context:detector:)
    #expect(evaluate(ImpactEvent(time: 0, peakG: 1, peakJerk: 100, tier: .slap, intensity: 0.5), DetectorContext(), .preset(.high)) == .accept)

    // Cooldown
    sendable(Cooldown.self)
    var cd = Cooldown(interval: 0.75)
    cd.interval = 0.5
    let fired: Bool = cd.tryFire(at: 1)
    cd.reset()
    #expect(fired)

    // Loudness
    let volume: (Double, Double) -> Double = Loudness.volume(intensity:minimum:)
    #expect(volume(1, 0.125) == Loudness.volume(intensity: 1))

    // SoundPackError / SoundPack / SoundSelector
    let errors: [SoundPackError] = [.manifestMissing(URL(fileURLWithPath: "/")), .manifestInvalid(""), .fileMissing(""), .empty]
    #expect(errors.count == 4)
    sendable(SoundPack.self)
    let makePack: (URL) throws -> SoundPack = SoundPack.init(directory:)
    let p = try TempPack(); defer { p.cleanup() }
    try p.touch("a.caf")
    try p.manifest(SoundPackManifest(id: "x", name: "X", groups: ["slap": SoundGroup(files: ["a.caf"])]))
    let pack = try makePack(p.dir)
    let _: URL = pack.directory
    let _: SoundPackManifest = pack.manifest
    let urls: (String) -> [URL] = pack.urls(for:)
    let all: [URL] = pack.allURLs
    #expect(urls(EventKey.slap) == all)
    var selector = SoundSelector(pack: pack)
    selector = SoundSelector(pack: pack, seed: 1)
    let request: SoundRequest? = selector.request(for: EventKey.slap(.tap), intensity: 0.5, masterVolume: 0.8)
    #expect(request?.url == all.first)
}
