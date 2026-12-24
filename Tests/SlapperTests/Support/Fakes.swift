// Fakes.swift — test doubles for the app-level tests: a sound output that records instead of playing, a settable
// clock, a pipeline outcome sink and a log reader. Nothing here touches audio hardware, IOKit or the screen.
import Foundation
import SlapCore
@testable import Slapper
@testable import SlapAudio

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Double
    init(_ t: Double = 1000) { self.t = t }
    var now: Double {
        get { lock.withLock { t } }
        set { lock.withLock { t = newValue } }
    }
    func advance(_ dt: Double) { lock.withLock { t += dt } }
    var closure: @Sendable () -> Double { { [self] in self.now } }
}

/// Records every SoundOutput call.
final class RecordingSound: SoundOutput, @unchecked Sendable {
    enum Call: Equatable {
        case play(file: String, volume: Float)
        case playAfter(file: String, delay: Double, channel: SoundChannel)
        case cancel(SoundChannel?)
        case startLoop(LoopID, file: String, gain: Float, rate: Float)
        case updateLoop(LoopID, gain: Float, rate: Float)
        case stopLoop(LoopID)
        case duck(LoopID, factor: Float)
        case warmUp
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    var durations: [String: Double] = [:]
    var loopsAudible: Double = 0
    var busy: Double = 0

    var calls: [Call] { lock.withLock { _calls } }
    var plays: [String] { calls.compactMap { if case .play(let f, _) = $0 { f } else { nil } } }
    var loopStarts: [Call] { calls.filter { if case .startLoop = $0 { true } else { false } } }
    var loopUpdates: [Call] { calls.filter { if case .updateLoop = $0 { true } else { false } } }
    var loopStops: Int { calls.filter { if case .stopLoop = $0 { true } else { false } }.count }
    func reset() { lock.withLock { _calls = [] } }
    private func add(_ c: Call) { lock.withLock { _calls.append(c) } }

    var busyUntil: Double { busy }
    var loopsAudibleUntil: Double { loopsAudible }
    func play(_ r: SoundRequest) { add(.play(file: r.url.lastPathComponent, volume: r.volume)) }
    func play(_ r: SoundRequest, after delay: Double, channel: SoundChannel) {
        add(.playAfter(file: r.url.lastPathComponent, delay: delay, channel: channel))
    }
    func cancelDelayed(channel: SoundChannel?) { add(.cancel(channel)) }
    func clipDuration(_ url: URL) -> Double? { durations[url.lastPathComponent] }
    func startLoop(_ id: LoopID, url: URL, gain: Float, rate: Float, fadeIn: Double) {
        add(.startLoop(id, file: url.lastPathComponent, gain: gain, rate: rate))
    }
    func updateLoop(_ id: LoopID, gain: Float, rate: Float, ramp: Double) { add(.updateLoop(id, gain: gain, rate: rate)) }
    func stopLoop(_ id: LoopID, fadeOut: Double) { add(.stopLoop(id)) }
    func duckLoop(_ id: LoopID, factor: Float, duration: Double) { add(.duck(id, factor: factor)) }
    func warmUp() { add(.warmUp) }
}

/// A LineLogger in a fresh temporary folder, read back line by line.
final class TestLog: @unchecked Sendable {
    let dir: URL
    let logger: LineLogger
    init(_ name: String = "log") {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("slapper-tests-\(getpid())-\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        logger = LineLogger(directory: dir)
    }
    /// Lines without the timestamp.
    var lines: [String] {
        let text = (try? String(contentsOf: logger.fileURL, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map { String($0.dropFirst(24)) }
    }
    func lines(containing s: String) -> [String] { lines.filter { $0.contains(s) } }
}

/// Collects values handed to a @Sendable callback (from any queue).
final class Sink<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    var all: [T] { lock.withLock { items } }
    var closure: @Sendable (T) -> Void { { [self] v in lock.withLock { items.append(v) } } }
}

enum TestPacks {
    /// Every built-in pack (manifests only) and a resolver over them.
    static let packs: [String: SoundPack] = {
        let lib = PackLibrary(roots: [PackRoot(url: TestPaths.builtInPacks, source: .builtIn)])
        var out: [String: SoundPack] = [:]
        for s in lib.summaries { if let p = try? lib.pack(id: s.id) { out[s.id] = p } }
        return out
    }()
    static let resolver = SoundResolver(packs: packs)
    static func box() -> ResolverBox {
        let b = ResolverBox()
        b.set(resolver)
        return b
    }
}

/// Waits (polling) until `condition` holds or `timeout` passes.
func waitUntil(timeout: Double = 2, _ condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}
