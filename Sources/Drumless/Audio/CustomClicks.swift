import AppKit
import DrumlessCore
import Foundation
import UniformTypeIdentifiers

/// Your own click samples (accent and beat), converted once to 44.1 kHz mono and kept in
/// Application Support/Drumless/Clicks, so they keep working if the original file moves.
enum CustomClicks {
    enum Role: String, CaseIterable { case accent, beat }

    static var directory: URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        let d = base.appendingPathComponent("Drumless/Clicks", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private static func file(_ role: Role) -> URL? { directory?.appendingPathComponent(role.rawValue + ".f32") }
    private static func nameFile(_ role: Role) -> URL? { directory?.appendingPathComponent(role.rawValue + ".name") }

    /// Decode (at most 2 s), mix to mono and store.
    static func importSample(from url: URL, as role: Role) throws {
        let pcm = try AudioFileLoader.load(url, maxSeconds: 2)
        var mono = [Float](repeating: 0, count: pcm.count)
        for i in 0..<pcm.count { mono[i] = 0.5 * (pcm.left[i] + pcm.right[i]) }
        guard let f = file(role) else { throw AudioLoadError.unreadable("no Application Support folder") }
        try mono.withUnsafeBytes { Data($0) }.write(to: f, options: .atomic)
        try? url.lastPathComponent.data(using: .utf8)?.write(to: nameFile(role)!, options: .atomic)
    }

    static func load(_ role: Role) -> [Float]? {
        guard let f = file(role), let d = try? Data(contentsOf: f), d.count >= 4, d.count <= 2 * 44_100 * 4 * 2 else { return nil }
        return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }.map { $0.isFinite ? $0 : 0 }
    }

    static func name(_ role: Role) -> String? {
        guard let f = nameFile(role), let d = try? Data(contentsOf: f) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func clear() {
        for r in Role.allCases {
            if let f = file(r) { try? FileManager.default.removeItem(at: f) }
            if let f = nameFile(r) { try? FileManager.default.removeItem(at: f) }
        }
    }

    /// The three click levels: accent = your accent sample, beat = your beat sample (or the
    /// accent played softer), subdivision = the beat sample softer still.
    static func levels() -> [[Float]] {
        let accent = load(.accent), beat = load(.beat)
        let a = accent ?? beat
        let b = beat ?? accent
        return [
            a.map { ClickSynth.prepareSample($0, level: 0) } ?? ClickSynth.samples(.classic, level: 0),
            b.map { ClickSynth.prepareSample($0, level: 1) } ?? ClickSynth.samples(.classic, level: 1),
            b.map { ClickSynth.prepareSample($0, level: 2) } ?? ClickSynth.samples(.classic, level: 2),
        ]
    }

    /// Ask for a sample file.
    @MainActor
    static func choose(_ role: Role) -> URL? {
        let panel = NSOpenPanel()
        panel.title = role == .accent ? "Choose the accent (beat 1) sound" : "Choose the beat sound"
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }
}
