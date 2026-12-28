// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Tunscale",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "TunscaleCore"),
        .target(name: "TunscaleUI", dependencies: ["TunscaleCore"]),
        .executableTarget(name: "Tunscale", dependencies: ["TunscaleCore", "TunscaleUI"]),
        // Developer tool: renders the panel states and the app icon to PNG.
        .executableTarget(name: "tunscale-render", dependencies: ["TunscaleCore", "TunscaleUI"]),
        .testTarget(name: "CoreTests", dependencies: ["TunscaleCore", "TunscaleUI"]),
    ]
)
