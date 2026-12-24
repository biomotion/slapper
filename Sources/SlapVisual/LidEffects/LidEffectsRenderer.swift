// LidEffectsRenderer.swift — the live Lid Effects frame loop on its own serial queue (phase C, C-lid-effects).
//
// ingest (capture queue, synchronous): the captured buffer is byte-copied into a buffer we own (sharp) and its
//   blur group is rendered at half size (waiting for the GPU), so nothing references the capture buffer once the
//   callback returns (ScreenCaptureKit's small pool is never starved, nothing outlives the callback).
// update (main): the newest LidEffectFrame; one composite is scheduled per burst (coalesced).
// composite (render queue): sharp + group + frame → an IOSurface-backed output from a small pool (4 buffers:
//   displayed, previous, pending, rendering; none free = this frame is dropped), tagged with the capture's colour
//   space, handed to main (only the newest one; older outputs go straight back to the pool).
// clear (main, on hide): stops accepting frames and releases every buffer — frames live only while visible.
import CoreImage
import CoreVideo
import Foundation
import IOSurface
import SlapCore

final class LidEffectsRenderer: @unchecked Sendable {
    /// Output buffers in flight (displayed + previous + pending + rendering).
    static let outputPoolLimit = 4

    let compositor: LidEffectsCompositor
    let queue = DispatchQueue(label: "slapper.lidEffects.render", qos: .userInteractive)

    /// Main thread: the newest output and the generation it was rendered for. Set before frames flow.
    var onOutput: (@MainActor (CVPixelBuffer, Int) -> Void)?

    // Shared between main, the capture queue and the render queue (lock).
    private let lock = NSLock()
    private var latestFrame: LidEffectFrame = .hidden
    private var generation = 0
    private var accepting = false
    private var hasSource = false
    private var compositeScheduled = false
    private var pending: (buffer: CVPixelBuffer, generation: Int)?
    private var mainHopScheduled = false
    private var _pointWidth: Double = 0
    private var stats = Stats()

    // Render queue only.
    private var sharp: CVPixelBuffer?
    private var group: CVPixelBuffer?
    private var groupLayers: [LidBlurLayer] = []
    private var colorSpace: CGColorSpace?
    private var outputPool: CVPixelBufferPool?
    private var poolSize: (width: Int, height: Int)?
    private var taggedSurfaces = Set<IOSurfaceID>()

    struct Stats: Equatable {
        var ingested = 0
        var composited = 0
        /// Composites skipped because every output buffer was still in use.
        var dropped = 0
        var failed = 0
    }

    init(compositor: LidEffectsCompositor = .shared) {
        self.compositor = compositor
    }

    /// Width (points) of the screen the effect covers; sets the perspective in pixels.
    var pointWidth: Double {
        get { lock.withLock { _pointWidth } }
        set { lock.withLock { _pointWidth = newValue } }
    }

    var statistics: Stats { lock.withLock { stats } }

    /// A captured frame is held (sharp copy + blur group).
    var hasPreparedSource: Bool { lock.withLock { hasSource } }

    // MARK: - Main

    /// Newest frame for `generation`; schedules one composite if a captured frame is held.
    func update(_ frame: LidEffectFrame, generation: Int) {
        let schedule: Bool = lock.withLock {
            latestFrame = frame
            self.generation = generation
            accepting = frame.progress > 0
            guard accepting, hasSource, !compositeScheduled else { return false }
            compositeScheduled = true
            return true
        }
        if schedule { queue.async { self.composite() } }
    }

    /// Stops accepting frames and releases every buffer (asynchronously, behind any work in flight).
    func clear() {
        lock.withLock {
            accepting = false
            latestFrame = .hidden
            pending = nil
        }
        queue.async { self.releaseBuffers() }
    }

    // MARK: - Capture queue

    /// Copies `buffer` before returning (never retained afterwards), then composites the newest frame.
    func ingest(_ buffer: CVPixelBuffer) {
        guard lock.withLock({ accepting }) else { return }
        queue.sync {
            guard lock.withLock({ accepting }) else { return }
            do {
                try prepareSource(from: buffer)
                lock.withLock { hasSource = true; stats.ingested += 1 }
            } catch {
                lock.withLock { stats.failed += 1 }
                return
            }
            composite()
        }
    }

    // MARK: - Render queue

    private func prepareSource(from buffer: CVPixelBuffer) throws {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let space = LidEffectsCompositor.colorSpace(of: buffer) ?? CGColorSpace(name: CGColorSpace.displayP3)
        var options: [CIImageOption: Any] = [:]
        if let space { options[.colorSpace] = space }

        if sharp.map({ CVPixelBufferGetWidth($0) != width || CVPixelBufferGetHeight($0) != height }) ?? true {
            sharp = LidEffectsCompositor.makePixelBuffer(width: width, height: height)
        }
        guard let sharp else { throw LidEffectsError.captureFailed("no buffer") }
        // A plain byte copy: Core Image never sees ScreenCaptureKit's surface, so no texture cache can hold on to
        // it (its pool has only 3 buffers). Other formats (not produced by DesktopCapture) go through Core Image.
        if !Self.copyPixels(from: buffer, to: sharp) {
            try compositor.render(CIImage(cvPixelBuffer: buffer, options: options), to: sharp, colorSpace: space)
        }
        colorSpace = space

        let layers = lock.withLock { latestFrame.blurLayers }
        try renderGroup(from: CIImage(cvPixelBuffer: sharp, options: options), layers: layers)
    }

    /// Row-by-row copy of two same-sized BGRA buffers; false for any other format or size.
    static func copyPixels(from source: CVPixelBuffer, to destination: CVPixelBuffer) -> Bool {
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        guard CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(destination) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(destination) == width, CVPixelBufferGetHeight(destination) == height,
              !CVPixelBufferIsPlanar(source) else { return false }
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(destination, []) }
        guard let from = CVPixelBufferGetBaseAddress(source), let to = CVPixelBufferGetBaseAddress(destination) else {
            return false
        }
        let fromRow = CVPixelBufferGetBytesPerRow(source), toRow = CVPixelBufferGetBytesPerRow(destination)
        let rowBytes = width * 4
        guard fromRow >= rowBytes, toRow >= rowBytes else { return false }
        for y in 0..<height {
            memcpy(to.advanced(by: y * toRow), from.advanced(by: y * fromRow), rowBytes)
        }
        return true
    }

    /// Half-size blur group of `source` (nil buffer when there are no layers).
    private func renderGroup(from source: CIImage, layers: [LidBlurLayer]) throws {
        groupLayers = layers
        guard !layers.isEmpty else {
            group = nil
            return
        }
        let width = Self.even(Double(source.extent.width) * LidEffectsCompositor.blurGroupScale)
        let height = Self.even(Double(source.extent.height) * LidEffectsCompositor.blurGroupScale)
        if group.map({ CVPixelBufferGetWidth($0) != width || CVPixelBufferGetHeight($0) != height }) ?? true {
            group = LidEffectsCompositor.makePixelBuffer(width: width, height: height)
        }
        guard let group else { throw LidEffectsError.captureFailed("no buffer") }
        let image = LidEffectsCompositor.blurGroup(of: source, layers: layers,
                                                   targetSize: CGSize(width: width, height: height))
        try compositor.render(image, to: group, colorSpace: colorSpace)
    }

    private func composite() {
        let (frame, generation, pointWidth): (LidEffectFrame, Int, Double) = lock.withLock {
            compositeScheduled = false
            return (latestFrame, self.generation, _pointWidth)
        }
        guard frame.progress > 0, let sharp else { return }
        let width = CVPixelBufferGetWidth(sharp), height = CVPixelBufferGetHeight(sharp)
        var options: [CIImageOption: Any] = [:]
        if let colorSpace { options[.colorSpace] = colorSpace }
        let sharpImage = CIImage(cvPixelBuffer: sharp, options: options)

        // Blur layers changed (or were off when the frame was captured): rebuild the group from the copy.
        if frame.blurOpacity > 0, frame.blurLayers != groupLayers {
            try? renderGroup(from: sharpImage, layers: frame.blurLayers)
        }
        let groupImage = (frame.blurOpacity > 0 ? group : nil).map { CIImage(cvPixelBuffer: $0, options: options) }

        guard let output = dequeueOutput(width: width, height: height) else {
            lock.withLock { stats.dropped += 1 }
            return
        }
        let perspective = LidEffectsGeometry.perspectivePixels(pixelWidth: Double(width), pointWidth: pointWidth)
        let image = LidEffectsCompositor.compose(sharp: sharpImage, blurGroup: groupImage, frame: frame,
                                                 perspective: perspective)
        do {
            try compositor.render(image, to: output, colorSpace: colorSpace)
        } catch {
            lock.withLock { stats.failed += 1 }
            return
        }
        lock.withLock { stats.composited += 1 }
        deliver(output, generation: generation)
    }

    private func dequeueOutput(width: Int, height: Int) -> CVPixelBuffer? {
        if poolSize.map({ $0.width != width || $0.height != height }) ?? true {
            outputPool = LidEffectsCompositor.makePool(width: width, height: height)
            poolSize = (width, height)
            taggedSurfaces.removeAll()
        }
        guard let outputPool else { return nil }
        var buffer: CVPixelBuffer?
        let aux = [kCVPixelBufferPoolAllocationThresholdKey: Self.outputPoolLimit] as CFDictionary
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, outputPool, aux, &buffer)
        guard status == kCVReturnSuccess, let buffer else { return nil }
        tagColorSpace(buffer)
        return buffer
    }

    /// Core Animation colour-matches IOSurface contents by kIOSurfaceColorSpace; set once per pooled surface.
    private func tagColorSpace(_ buffer: CVPixelBuffer) {
        guard let colorSpace, let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return }
        let id = IOSurfaceGetID(surface)
        guard !taggedSurfaces.contains(id), let plist = colorSpace.copyPropertyList() else { return }
        IOSurfaceSetValue(surface, kIOSurfaceColorSpace, plist)
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        taggedSurfaces.insert(id)
    }

    /// Hands the newest output to main; an output still waiting there is replaced (and returns to the pool).
    private func deliver(_ buffer: CVPixelBuffer, generation: Int) {
        let hop: Bool = lock.withLock {
            guard accepting else { return false }
            pending = (buffer, generation)
            guard !mainHopScheduled else { return false }
            mainHopScheduled = true
            return true
        }
        guard hop else { return }
        DispatchQueue.main.async {
            let item: (buffer: CVPixelBuffer, generation: Int)? = self.lock.withLock {
                self.mainHopScheduled = false
                defer { self.pending = nil }
                return self.pending
            }
            guard let item else { return }
            MainActor.assumeIsolated { self.onOutput?(item.buffer, item.generation) }
        }
    }

    private func releaseBuffers() {
        sharp = nil
        group = nil
        groupLayers = []
        outputPool = nil
        poolSize = nil
        taggedSurfaces.removeAll()
        // Serial queue: a frame ingested after a quick hide → show runs after this and sets it again.
        lock.withLock { hasSource = false }
    }

    static func even(_ value: Double) -> Int {
        guard value.isFinite, value > 0 else { return 2 }
        return max(2, Int((value / 2).rounded()) * 2)
    }
}
