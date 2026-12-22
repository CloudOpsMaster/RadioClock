// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RadioClockLogic",
    platforms: [.macOS(.v12), .iOS(.v15)],
    targets: [
        .target(name: "ClockCore", path: "Core"),
        .testTarget(name: "ClockCoreTests", dependencies: ["ClockCore"], path: "Tests")
    ],
    swiftLanguageModes: [.v5]
)
