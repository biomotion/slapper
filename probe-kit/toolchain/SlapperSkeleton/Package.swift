// swift-tools-version: 6.0
// SlapperSkeleton — proves the CLT-only build/test/bundle loop.
//
//   SlapCore      pure Swift (no AppKit/IOKit/AVFoundation) -> unit-testable with Swift Testing
//   Slapper       SwiftUI menu-bar app (MenuBarExtra + Settings); assembled into a .app by the Makefile
//   SlapCoreTests Swift Testing (`import Testing`) — XCTest is NOT available without Xcode.
//
// Resources are deliberately NOT declared as SwiftPM resources for the app target:
// Bundle.module would look for SlapperSkeleton_Slapper.bundle at the .app root, which breaks
// codesign. The Makefile copies Resources/Sounds into Contents/Resources and the app uses Bundle.main.
import PackageDescription

let package = Package(
    name: "SlapperSkeleton",
    platforms: [.macOS("14.6")],
    products: [
        .executable(name: "Slapper", targets: ["Slapper"]),
        .library(name: "SlapCore", targets: ["SlapCore"]),
    ],
    targets: [
        .target(name: "SlapCore"),
        .executableTarget(
            name: "Slapper",
            dependencies: ["SlapCore"]
        ),
        .testTarget(
            name: "SlapCoreTests",
            dependencies: ["SlapCore"]
        ),
    ]
)
