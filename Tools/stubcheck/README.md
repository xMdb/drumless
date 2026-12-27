# App type check without a Mac

The app target imports SwiftUI, AppKit, AVFoundation, Core Audio, Core ML and CoreMIDI, so it only builds on macOS. This package compiles every app source file on Linux against stand-ins for those frameworks (`Sources/<Framework>`). The stand-ins declare the types, methods and constants the app uses, with empty bodies. A passing check means the app's own code has no type errors, missing members or wrong argument labels. It says nothing about behaviour on a Mac.

Run `./check.sh`. It links `Sources/DrumlessCore` and the C headers from the repository, links the app sources into `Sources/AppCheck`, and builds. Three files use Objective-C runtime features Linux lacks (`MusicAppBridge.swift`, `MusicLibrary.swift`, `DrumlessApp.swift`); the script copies them with those lines adjusted.

When the app starts using an Apple API the stand-ins don't have, the check fails with "has no member" or "cannot find in scope". Add the missing declaration to the matching stand-in, with the signature from Apple's documentation.

Warnings about Swift 6 concurrency come from the stand-ins and the `-warn-concurrency` flag. Only errors fail the check.

The stand-in for SwiftUI's `State` is marked unavailable on purpose. In the macOS 27 SDK `@State` is a macro, and its plugin ships only with full Xcode, so a view that uses it doesn't build with the Command Line Tools. Use `@StateObject` with `LocalState` (or a small `ObservableObject` class) instead.
