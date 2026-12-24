// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "X", targets: [.target(name: "X"), .testTarget(name: "XT", dependencies: ["X"])])
