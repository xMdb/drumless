import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var ui = ContentUIState()

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .frame(minHeight: 300, maxHeight: .infinity)
                .navigationSplitViewColumnWidth(min: 270, ideal: 320, max: 460)
        } detail: {
            // Both minimum and maximum are given, so the column's minimum size is exactly this,
            // whatever its content asks for (content that doesn't fit scrolls instead).
            DetailView()
                .frame(minWidth: 640, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)
                .background(Theme.background)
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $ui.dropTargeted) { providers in
            guard let p = providers.first else { return false }
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url = url { Task { @MainActor in model.openFile(url) } }
            }
            return true
        }
        .overlay {
            if ui.dropTargeted {
                RoundedRectangle(cornerRadius: 14).stroke(Theme.accent, lineWidth: 3).padding(6).allowsHitTesting(false)
            }
        }
        .alert("Drumless", isPresented: $model.showAlert) {
            Button("OK", role: .cancel) { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
        .onAppear { installKeyMonitor() }
        .onDisappear { removeKeyMonitor() }
    }

    /// Space / arrows / letter shortcuts that don't steal keys from text fields.
    private func installKeyMonitor() {
        if ui.keyMonitor != nil { return }
        let m = model
        ui.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let handled = MainActor.assumeIsolated { KeyShortcuts.handle(event, model: m) }
            return handled ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let mon = ui.keyMonitor { NSEvent.removeMonitor(mon) }
        ui.keyMonitor = nil
    }
}

@MainActor
enum KeyShortcuts {
    /// Returns true if the key was handled.
    static func handle(_ event: NSEvent, model: AppModel) -> Bool {
        if let responder = NSApp.keyWindow?.firstResponder, responder is NSTextView { return false }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command) || mods.contains(.control) || mods.contains(.option) { return false }
        switch event.keyCode {
        case 49: model.togglePlay(); return true                                 // space
        case 123: model.skip(mods.contains(.shift) ? -1 : -Double(model.skipBackSeconds)); return true    // left arrow
        case 124: model.skip(mods.contains(.shift) ? 1 : Double(model.skipForwardSeconds)); return true   // right arrow
        default: break
        }
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch key {
        case "t":
            if !event.isARepeat { model.tapTempo(at: event.timestamp) }   // a held key is not a tap
            return true
        case "[": model.setLoopA(); return true
        case "]": model.setLoopB(); return true
        case "m": model.clickEnabled.toggle(); return true
        case "d": model.drumVolume = model.drumVolume > 0.01 ? 0 : 1; return true
        case "c": model.cues.enabled.toggle(); return true
        default: return false
        }
    }
}

enum Theme {
    static let background = Color(red: 0.075, green: 0.078, blue: 0.09)
    static let panel = Color(white: 1, opacity: 0.045)
    static let panelStroke = Color(white: 1, opacity: 0.08)
    static let accent = Color(red: 1.0, green: 0.62, blue: 0.18)        // drum-orange
    static let music = Color(red: 0.36, green: 0.72, blue: 1.0)          // band-blue
    static let beat = Color(white: 1, opacity: 0.18)
    static let bar = Color(white: 1, opacity: 0.45)
}

@MainActor
struct Panel<Content: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.panelStroke))
    }
}

@MainActor
struct DetailView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        switch model.mode {
        case .empty: WelcomeView()
        case .processing: ProcessingView()
        case .offline, .live: PlayerView()
        }
    }
}

func formatTime(_ t: Double) -> String {
    guard t.isFinite, t >= 0 else { return "0:00" }
    let s = Int(t.rounded(.down))
    return String(format: "%d:%02d", s / 60, s % 60)
}
