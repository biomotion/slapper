// SoundSelector.swift — picks a clip per event (shuffle bag, no immediate repeats) and builds the SoundRequest.
import Foundation

/// Picks a file per event without immediate repeats (shuffle bag) and builds the SoundRequest.
///
/// Bags are kept per resolved group key, so "slap.tap" and "slap.punch" that both fall back to "slap"
/// share one bag. Each bag plays every listed file once (in random order) before refilling, and the
/// first draw of a refill never repeats the clip that was just played (when the group has 2+ files).
/// With a seed the sequence of files and rates is deterministic (SplitMix64).
public struct SoundSelector: Sendable {
    public let pack: SoundPack
    private var rng: SplitMix64
    private var bags: [String: [URL]] = [:]
    private var lastPlayed: [String: URL] = [:]

    public init(pack: SoundPack, seed: UInt64? = nil) {
        self.pack = pack
        var system = SystemRandomNumberGenerator()
        self.rng = SplitMix64(seed: seed ?? system.next())
    }

    /// volume = Loudness.volume(intensity) × group gain × masterVolume, clamped to 0...1.
    /// rate = 1 ± uniform(rateJitter) (exactly 1.0 without jitter). Nil when the key has no files.
    public mutating func request(for key: String, intensity: Double, masterVolume: Double) -> SoundRequest? {
        guard let (groupKey, group) = pack.resolve(key) else { return nil }
        let url = draw(groupKey, files: pack.urls(of: group))
        let volume = Self.clamp01(Loudness.volume(intensity: intensity) * (group.gain ?? 1) * masterVolume)
        let jitter = min(max(group.rateJitter ?? 0, 0), SoundPack.maxRateJitter)
        let rate = jitter > 0 ? 1 + Double.random(in: -jitter...jitter, using: &rng) : 1
        return SoundRequest(url: url, volume: Float(volume), rate: Float(rate))
    }

    /// Forgets bag contents and the last-played clips (the RNG stream continues).
    public mutating func resetBags() {
        bags.removeAll()
        lastPlayed.removeAll()
    }

    // MARK: - Private

    private mutating func draw(_ key: String, files: [URL]) -> URL {
        var bag = bags[key] ?? []
        if bag.isEmpty { bag = files.shuffled(using: &rng) }
        // Avoid an immediate repeat (refill boundary, or a file listed twice): swap in a different clip.
        if let last = lastPlayed[key], bag[bag.count - 1] == last {
            let others = bag.indices.dropLast().filter { bag[$0] != last }
            if let i = others.randomElement(using: &rng) { bag.swapAt(i, bag.count - 1) }
        }
        let url = bag.removeLast()
        bags[key] = bag
        lastPlayed[key] = url
        return url
    }

    private static func clamp01(_ v: Double) -> Double { v.isNaN ? 0 : min(max(v, 0), 1) }
}
