// swift-tools-version: 6.0
// usb-watch: on-site USB / port / power / volume event logger + RuleEngine prototype.
// Builds and tests with Command Line Tools only:  swift build -c release  /  swift test
import PackageDescription

let package = Package(
    name: "usb-watch",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "usb-watch", targets: ["usb-watch"]),
        .library(name: "RuleEngine", targets: ["RuleEngine"]),
    ],
    targets: [
        // Pure Swift (Foundation only for Codable JSON): no IOKit, no clocks, fully deterministic.
        .target(name: "RuleEngine"),
        // IOKit / AppKit glue. Swift 5 mode keeps the C-callback interop free of strict-concurrency noise;
        // all mutable state is confined to one serial DispatchQueue instead.
        .executableTarget(
            name: "usb-watch",
            dependencies: ["RuleEngine"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("AppKit"), .linkedFramework("DiskArbitration")]
        ),
        .testTarget(name: "RuleEngineTests", dependencies: ["RuleEngine"]),
    ]
)
