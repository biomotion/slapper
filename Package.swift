// swift-tools-version: 6.0
// Slapper — a menu-bar app in the style of SlapMac (slaps, lid, USB, charger, anti-theft, motion cues, lid effects).
//
//   SlapCore        pure Swift: detection, play modes, packs, settings v2, arbiter, lid/USB/power/anti-theft logic
//                   (Swift 6 mode, unit-tested; no AppKit/IOKit)
//   SlapHardware    IOKit: SPU accelerometer (M1), lid angle sensor (read-only), USB, power/clamshell
//                   (Swift 5 mode for C callbacks)
//   SlapAudio       AVAudioEngine voice pool, loops, scheduling, pack import, system output volume (Swift 5 mode)
//   SlapVisual      AppKit/QuartzCore/ScreenCaptureKit overlays: combo flash, Motion Cues, Lid Effects (Swift 5 mode)
//   SlapSecurity    Anti-Theft runtime: lock monitor, restore journal, wallpaper, camera, keep-awake guard,
//                   owner authentication (Swift 5 mode)
//   Slapper         SwiftUI MenuBarExtra app, assembled into dist/Slapper.app by the Makefile
//   slapper-replay  CLI: runs the detectors over slap-recorder CSV traces (threshold tuning)
//   slapper-hwcheck CLI: sensor diagnostics (status / stream / stop) using SlapHardware
//
// Tests: one target per library (SlapCoreTests, SlapAudioTests, SlapHardwareTests, SlapVisualTests, SlapSecurityTests)
// plus SlapperTests for the app target.
// Architecture and contracts: docs/ARCHITECTURE.md.
// Builds with Command Line Tools only (no Xcode): tests use Swift Testing, and the app avoids the
// SwiftUI macros (@State/@Entry/#Preview) whose compiler plugin ships only with Xcode.
// App resources are copied by the Makefile into Contents/Resources (no SwiftPM resources / Bundle.module).
import PackageDescription

let package = Package(
    name: "Slapper",
    platforms: [.macOS("14.6")],
    products: [
        .executable(name: "Slapper", targets: ["Slapper"]),
        .executable(name: "slapper-replay", targets: ["slapper-replay"]),
        .executable(name: "slapper-hwcheck", targets: ["slapper-hwcheck"]),
    ],
    targets: [
        .target(name: "SlapCore"),
        .target(
            name: "SlapHardware",
            dependencies: ["SlapCore"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("IOKit")]
        ),
        .target(
            name: "SlapAudio",
            dependencies: ["SlapCore"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("CoreAudio")]
        ),
        .target(
            name: "SlapVisual",
            dependencies: ["SlapCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "SlapSecurity",
            dependencies: ["SlapCore"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("IOKit")]
        ),
        .executableTarget(
            name: "Slapper",
            dependencies: ["SlapCore", "SlapHardware", "SlapAudio", "SlapVisual", "SlapSecurity"]
        ),
        .executableTarget(
            name: "slapper-replay",
            dependencies: ["SlapCore"]
        ),
        .executableTarget(
            name: "slapper-hwcheck",
            dependencies: ["SlapCore", "SlapHardware"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "SlapCoreTests", dependencies: ["SlapCore"]),
        .testTarget(name: "SlapAudioTests", dependencies: ["SlapAudio"]),
        .testTarget(name: "SlapHardwareTests", dependencies: ["SlapHardware", "SlapCore"]),
        .testTarget(name: "SlapVisualTests", dependencies: ["SlapVisual", "SlapCore"]),
        .testTarget(name: "SlapSecurityTests", dependencies: ["SlapSecurity", "SlapCore"]),
        // App-level tests (@testable import of the executable target): coordinators, pipeline, model, views
        // rendered offscreen; nothing plays, no window is ordered front.
        .testTarget(name: "SlapperTests", dependencies: ["Slapper", "SlapCore", "SlapHardware", "SlapAudio"]),
    ]
)
