// swift-tools-version:5.9
// Type-checks the macOS app on Linux against small stand-ins for the Apple frameworks.
// Run ./check.sh from this folder; see README.md.
import PackageDescription
let engineLib = Context.packageDirectory + "/../../RustEngine/lib/linux-x86_64"
let package = Package(
    name: "StubCheck",
    targets: [
        .target(name: "CDrumlessShim", path: "Sources/CDrumlessShim"),
        .target(name: "Accelerate", path: "Sources/Accelerate"),
        .target(name: "CDrumlessEngine", path: "Sources/CDrumlessEngine", linkerSettings: [.unsafeFlags(["-L" + engineLib]), .linkedLibrary("drumless_engine"), .linkedLibrary("m")]),
        .target(name: "DrumlessCore", dependencies: ["CDrumlessShim", "CDrumlessEngine", "Accelerate"], path: "Sources/DrumlessCore"),
        .target(name: "os", path: "Sources/os"),
        .target(name: "CoreAudio", path: "Sources/CoreAudio"),
        .target(name: "AudioToolbox", dependencies: ["CoreAudio"], path: "Sources/AudioToolbox"),
        .target(name: "AVFoundation", dependencies: ["CoreAudio"], path: "Sources/AVFoundation"),
        .target(name: "CoreML", path: "Sources/CoreML"),
        .target(name: "UniformTypeIdentifiers", path: "Sources/UniformTypeIdentifiers"),
        .target(name: "AppKit", dependencies: ["UniformTypeIdentifiers"], path: "Sources/AppKit"),
        .target(name: "Combine", path: "Sources/Combine"),
        .target(name: "CoreMIDI", dependencies: ["CoreAudio"], path: "Sources/CoreMIDI"),
        .target(name: "SwiftUI", dependencies: ["AppKit", "Combine"], path: "Sources/SwiftUI"),
        .target(name: "AppCheck", dependencies: ["DrumlessCore", "os", "CoreAudio", "AudioToolbox", "AVFoundation", "CoreML", "AppKit", "SwiftUI", "Combine", "CoreMIDI", "UniformTypeIdentifiers"], path: "Sources/AppCheck",
                swiftSettings: [.unsafeFlags(["-warn-concurrency"])]),
    ]
)
