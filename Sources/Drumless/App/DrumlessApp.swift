import AppKit
import SwiftUI

@main
struct DrumlessApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("Drumless") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 960, maxWidth: .infinity, minHeight: 600, maxHeight: .infinity)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1240, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Audio File…") { OpenPanel.chooseAudioFile { model.openFile($0) } }
                    .keyboardShortcut("o")
                Button("Practice the Song Playing in Music") { model.useNowPlaying() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
            }
            CommandMenu("Playback") {
                Button("Play / Pause  (Space)") { model.togglePlay() }
                Button("Restart") { model.restart() }.keyboardShortcut("r")
                Button("Back 5 s  (←)") { model.skip(-5) }
                Button("Forward 5 s  (→)") { model.skip(5) }
                Divider()
                Button("Set Loop Start  ([)") { model.setLoopA() }
                Button("Set Loop End  (])") { model.setLoopB() }
                Button(model.loopEnabled ? "Turn Loop Off" : "Turn Loop On") { model.loopEnabled.toggle() }
                    .keyboardShortcut("l")
                Divider()
                Button("Tap Tempo  (T)") { model.tapTempo() }
                Button("Click On/Off  (M)") { model.clickEnabled.toggle() }
                Button("Drums On/Off  (D)") { model.drumVolume = model.drumVolume > 0.01 ? 0 : 1 }
                Divider()
                Button("Skip Intro") { model.skipIntro() }.keyboardShortcut("i", modifiers: [.command, .option])
                    .disabled(model.structure?.introEnd == nil)
                Button("Skip Outro") { model.skipOutro() }.keyboardShortcut("o", modifiers: [.command, .option])
                    .disabled(model.structure?.outroStart == nil)
                Button("Next Section") { model.nextSection() }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button("Previous Section") { model.previousSection() }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            }
            CommandGroup(after: .windowArrangement) { PracticeLogMenuButton() }
        }
        Window("Practice Log", id: "practice") {
            PracticeView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
        }
        Settings {
            SettingsView()
                .environmentObject(model)
                .preferredColorScheme(.dark)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        NotificationCenter.default.post(name: .drumlessWillQuit, object: nil)
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

enum OpenPanel {
    @MainActor
    static func chooseAudioFile(_ done: @escaping (URL) -> Void) {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.audio]
        p.allowsMultipleSelection = false
        p.canChooseDirectories = false
        p.message = "Choose a song (MP3, AAC/M4A, WAV, AIFF, ALAC, FLAC…)"
        if p.runModal() == .OK, let u = p.url { done(u) }
    }
}

extension Notification.Name {
    /// The app is quitting: unsaved practice time is written.
    static let drumlessWillQuit = Notification.Name("drumlessWillQuit")
}
