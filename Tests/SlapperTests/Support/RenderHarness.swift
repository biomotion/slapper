// RenderHarness.swift — renders SwiftUI views in an offscreen NSWindow (never ordered front, so nothing appears on
// screen), reads the accessibility tree, presses buttons by label and writes PNG snapshots to $BUI_SNAPSHOT_DIR
// when set. From the A-ui / B-ui checks; the fixture model is the real SlapperModel with ProbeHandler.
import AppKit
import Foundation
import SwiftUI
@testable import Slapper
import SlapCore
@preconcurrency import SlapHardware

@MainActor
final class RenderHarness {
    let window: NSWindow
    let host: NSView

    init<V: View>(_ view: V, size: CGSize, dark: Bool = false) {
        _ = NSApplication.shared
        Self.enableAccessibilityTree()
        let hosting = NSHostingView(rootView: view)
        host = hosting
        window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                          styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        hosting.frame = CGRect(origin: .zero, size: size)
        settle()
    }

    func settle() {
        for _ in 0..<3 {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    var fittingSize: CGSize { host.fittingSize }

    struct Node {
        var role: String
        var label: String
        var value: String
        var title: String
        var enabled: Bool
        var element: AnyObject
        var text: String { [label, value, title].filter { !$0.isEmpty }.joined(separator: " | ") }
    }

    static func enableAccessibilityTree() {
        let sel = NSSelectorFromString("accessibilitySetEnhancedUserInterfaceAttribute:")
        if NSApplication.shared.responds(to: sel) { NSApplication.shared.perform(sel, with: NSNumber(value: true)) }
    }

    private static func object(_ obj: NSObject, _ name: String) -> Any? {
        let sel = NSSelectorFromString(name)
        guard obj.responds(to: sel) else { return nil }
        return obj.perform(sel)?.takeUnretainedValue()
    }

    private static func bool(_ obj: NSObject, _ name: String, default value: Bool = false) -> Bool {
        let sel = NSSelectorFromString(name)
        guard obj.responds(to: sel) else { return value }
        typealias F = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(obj.method(for: sel), to: F.self)(obj, sel)
    }

    func nodes() -> [Node] {
        var out: [Node] = []
        var seen = Set<ObjectIdentifier>()
        func describe(_ v: Any?) -> String {
            switch v {
            case let s as String: s
            case let a as NSAttributedString: a.string
            case let n as NSNumber: n.stringValue
            default: ""
            }
        }
        func visit(_ any: Any, depth: Int) {
            guard depth < 90, let obj = any as? NSObject, seen.insert(ObjectIdentifier(obj)).inserted else { return }
            out.append(Node(role: describe(Self.object(obj, "accessibilityRole")),
                            label: describe(Self.object(obj, "accessibilityLabel")),
                            value: describe(Self.object(obj, "accessibilityValue")),
                            title: describe(Self.object(obj, "accessibilityTitle")),
                            enabled: Self.bool(obj, "isAccessibilityEnabled", default: true),
                            element: obj))
            for k in (Self.object(obj, "accessibilityChildren") as? [Any]) ?? [] { visit(k, depth: depth + 1) }
        }
        visit(host, depth: 0)
        return out
    }

    func allText() -> String { nodes().map(\.text).joined(separator: "\n") }

    /// Is the first element labelled `label` enabled? nil when absent.
    func isEnabled(_ label: String) -> Bool? {
        nodes().first { $0.label == label || $0.title == label }?.enabled
    }

    @discardableResult
    func press(_ label: String) -> Bool {
        for n in nodes() where n.label == label || n.title == label {
            if let obj = n.element as? NSObject, Self.bool(obj, "accessibilityPerformPress") {
                settle()
                return true
            }
        }
        return false
    }

    /// Presses the first switch after the node whose text is `label` (grouped forms render a Toggle as a label text
    /// followed by an unlabeled AXCheckBox).
    @discardableResult
    func pressToggle(_ label: String) -> Bool {
        let all = nodes()
        guard let i = all.firstIndex(where: { $0.label == label || $0.value == label || $0.title == label }) else { return false }
        for n in all[i...] where n.role == "AXCheckBox" {
            if let control = n.element as? NSControl, control.isEnabled {
                control.performClick(nil)
                settle()
                return true
            }
            if let obj = n.element as? NSObject, Self.bool(obj, "accessibilityPerformPress") {
                settle()
                return true
            }
            return false
        }
        return false
    }

    @discardableResult
    func snapshot(_ name: String) -> (width: Int, height: Int, nonBlankFraction: Double) {
        settle()
        let bounds = host.bounds
        guard let rep = host.bitmapImageRepForCachingDisplay(in: bounds) else { return (0, 0, 0) }
        host.cacheDisplay(in: bounds, to: rep)
        if let dir = ProcessInfo.processInfo.environment["BUI_SNAPSHOT_DIR"], !dir.isEmpty,
           let png = rep.representation(using: .png, properties: [:]) {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        }
        let w = rep.pixelsWide, h = rep.pixelsHigh
        guard w > 0, h > 0, let bg = rep.colorAt(x: 1, y: 1) else { return (w, h, 0) }
        var differ = 0, total = 0
        for y in stride(from: 0, to: h, by: max(1, h / 60)) {
            for x in stride(from: 0, to: w, by: max(1, w / 60)) {
                total += 1
                if let c = rep.colorAt(x: x, y: y),
                   abs(c.redComponent - bg.redComponent) + abs(c.greenComponent - bg.greenComponent)
                    + abs(c.blueComponent - bg.blueComponent) > 0.06 { differ += 1 }
            }
        }
        return (w, h, total > 0 ? Double(differ) / Double(total) : 0)
    }
}

/// Packs from the repository's Resources/Packs (read-only) loaded with SoundPack(directory:), their summaries,
/// plus an imported pack in a temporary folder (manifest only) and devices / chargers for the USB / power tabs.
@MainActor
enum Fixture {
    static let repoRoot = TestPaths.repoRoot
    static let packsRoot = repoRoot.appendingPathComponent("Resources/Packs")

    static let builtIn: [String: SoundPack] = {
        let fm = FileManager.default
        let dirs = ((try? fm.contentsOfDirectory(at: packsRoot, includingPropertiesForKeys: nil)) ?? [])
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) }
        var out: [String: SoundPack] = [:]
        for dir in dirs { if let p = try? SoundPack(directory: dir) { out[dir.lastPathComponent] = p } }
        return out
    }()

    static func summary(_ id: String, _ pack: SoundPack, source: PackSource = .builtIn) -> PackSummary {
        let m = pack.manifest
        let keys = pack.keys
        return PackSummary(id: id, name: m.name, description: m.description, symbol: m.symbol,
                           category: m.category ?? PackLibrary.inferredCategory(keys: keys, source: source),
                           playMode: m.playMode ?? PlayMode.inferred(for: m), keys: keys,
                           fileCount: m.groups.values.reduce(0) { $0 + $1.files.count }, source: source,
                           directory: pack.directory, contentWarning: m.contentWarning, formatVersion: m.formatVersion ?? 1)
    }

    /// An imported pack: manifest only (the file picker reads manifests, never audio).
    static let customDir: URL = {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bui-fixture-\(getpid())/custom-cat", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifest = """
        {"id":"custom-cat","name":"我家的貓","symbol":"🐱","category":"custom",
         "groups":{"slap":{"files":["meow_01.caf","meow_02.caf"]},"usb.attach":{"files":["plug-meow.caf"]},
                   "lid.close":{"files":["purr.caf"]}}}
        """
        try? manifest.data(using: .utf8)!.write(to: dir.appendingPathComponent("manifest.json"))
        return dir
    }()

    static var customSummary: PackSummary {
        PackSummary(id: "custom-cat", name: "我家的貓", symbol: "🐱", category: .custom, playMode: .random,
                    keys: ["lid.close", "slap", "usb.attach"], fileCount: 4, source: .user, directory: customDir)
    }

    static func builtInSummaries() -> [PackSummary] {
        builtIn.keys.sorted().map { summary($0, builtIn[$0]!) }
    }

    static func packs() -> [PackSummary] { builtInSummaries() + [customSummary] }

    static let stick = USBDeviceInfo(entryID: 0x1000_0001, vendorID: 0x0781, productID: 0x5581, serial: "4C530001230507116442",
                                     productName: "Ultra", vendorName: "SanDisk", locationID: 0x0110_0000,
                                     interfaces: [USBInterfaceTriple(8, 6, 0x50)], category: .storage)
    static let mouse = USBDeviceInfo(entryID: 0x1000_0002, vendorID: 0x046D, productID: 0xC52B, serial: "0",
                                     productName: "USB Receiver", vendorName: "Logitech", locationID: 0x0020_0000,
                                     hidUsages: [USBHIDUsage(1, 2)], category: .mouse)

    static let magsafe = PowerAdapterInfo(watts: 70, name: "70W USB-C Power Adapter", manufacturer: "Apple Inc.",
                                          familyCode: 0xE000_400A)

    static func model(muted: Bool = false, configure: (SlapperModel) -> Void = { _ in }) -> SlapperModel {
        let store = MemoryKeyValueStore()
        store.set(1234, forKey: "slapCount")
        let m = SlapperModel(store: store, muted: muted, logFileURL: URL(fileURLWithPath: "/tmp/bui-check/slapper.log"))
        m.packs = packs()
        m.live.lid = .polling(hz: 10)
        m.live.lidAngle = 104.4
        m.live.lidPhase = .open
        UITestProbe.reset()
        m.handler = ProbeHandler.shared
        configure(m)
        return m
    }
}
