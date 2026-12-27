// swift-tools-version:5.9
// Replays real songs through the live engine and tracker in simulated real time. See README.md.
import PackageDescription
let engineLib = Context.packageDirectory + "/../../RustEngine/lib/linux-x86_64"
let package = Package(name: "LiveBench", targets: [
    .target(name: "CDrumlessShim"),
    .target(name: "CDrumlessEngine", linkerSettings: [.unsafeFlags(["-L" + engineLib]), .linkedLibrary("drumless_engine"), .linkedLibrary("m")]),
    .target(name: "DrumlessCore", dependencies: ["CDrumlessShim", "CDrumlessEngine"]),
    .executableTarget(name: "LiveBench", dependencies: ["DrumlessCore"], swiftSettings: [.unsafeFlags(["-Ounchecked"])]),
])
