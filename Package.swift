// swift-tools-version:5.9
//
// Drumless — drumless backing tracks + a song-locked metronome for drummers.
// Build the macOS app with:  ./scripts/build_app.sh
//
import PackageDescription

var products: [Product] = [
    .library(name: "DrumlessCore", targets: ["DrumlessCore"]),
    .executable(name: "CoreTests", targets: ["CoreTests"]),
]

// The live drum-removal engine is written in Rust (RustEngine/) and linked as a static library.
// scripts/build_app.sh rebuilds it when Rust is installed; otherwise the prebuilt library is used.
#if os(macOS)
let rustLibDir = Context.packageDirectory + "/RustEngine/lib/macos-arm64"
let rustLinkSettings: [LinkerSetting] = [.unsafeFlags(["-L" + rustLibDir]), .linkedLibrary("drumless_engine")]
#else
let rustLibDir = Context.packageDirectory + "/RustEngine/lib/linux-x86_64"
let rustLinkSettings: [LinkerSetting] = [.unsafeFlags(["-L" + rustLibDir]), .linkedLibrary("drumless_engine"), .linkedLibrary("m")]
#endif

var targets: [Target] = [
    // Acquire/release atomics for the real-time audio threads.
    .target(name: "CDrumlessShim", path: "Sources/CDrumlessShim"),
    // C interface of the Rust live engine.
    .target(name: "CDrumlessEngine", path: "Sources/CDrumlessEngine", linkerSettings: rustLinkSettings),
    // Pure DSP / analysis code. Uses Accelerate on Apple platforms, a portable FFT elsewhere.
    .target(name: "DrumlessCore", dependencies: ["CDrumlessShim", "CDrumlessEngine"], path: "Sources/DrumlessCore"),
    // Self-checking test runner for the DSP core (`swift run -c release CoreTests <fixtures dir>`).
    .executableTarget(name: "CoreTests", dependencies: ["DrumlessCore"], path: "Sources/CoreTests"),
]

#if os(macOS)
products.append(.executable(name: "Drumless", targets: ["Drumless"]))
targets.append(
    // The macOS app (SwiftUI, AVFoundation, Core ML, Core Audio process taps).
    .executableTarget(
        name: "Drumless",
        dependencies: ["DrumlessCore"],
        path: "Sources/Drumless",
        linkerSettings: [
            .linkedFramework("CoreML"),
            .linkedFramework("AVFoundation"),
            .linkedFramework("CoreAudio"),
            .linkedFramework("AudioToolbox"),
            .linkedFramework("Accelerate"),
            .linkedFramework("AppKit"),
            .linkedFramework("CoreMIDI"),
        ]
    )
)
#endif

let package = Package(
    name: "Drumless",
    platforms: [.macOS("14.4")],
    products: products,
    targets: targets
)
