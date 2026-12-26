import AppKit
import Foundation

/// What the Music app is playing right now.
struct NowPlaying: Equatable {
    var persistentID: String
    var title: String
    var artist: String
    var album: String
    var duration: Double
    var fileURL: URL?
    var kind: String
    var state: String         // "playing", "paused", "stopped"
    var position: Double
}

enum MusicScriptError: LocalizedError {
    case notAuthorized
    case notRunning
    case failed(String)
    var errorDescription: String? {
        switch self {
        case .notAuthorized:
            return "Drumless isn't allowed to control Music. Allow it in System Settings › Privacy & Security › Automation."
        case .notRunning: return "The Music app isn't running."
        case .failed(let m): return m
        }
    }
}

/// Talks to the Music app with AppleScript (Apple Events). Must be used on the main thread.
@MainActor
final class MusicAppBridge {
    static let shared = MusicAppBridge()
    static let bundleID = "com.apple.Music"

    var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty }
    var processID: pid_t? { NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first?.processIdentifier }

    @discardableResult
    func run(_ source: String) throws -> NSAppleEventDescriptor {
        guard let script = NSAppleScript(source: source) else { throw MusicScriptError.failed("Could not build AppleScript") }
        var err: NSDictionary?
        let result = script.executeAndReturnError(&err)
        if let err = err {
            let num = (err[NSAppleScript.errorNumber] as? Int) ?? 0
            let msg = (err[NSAppleScript.errorMessage] as? String) ?? "AppleScript error \(num)"
            if num == -1743 || num == -10004 { throw MusicScriptError.notAuthorized }
            if num == -600 || num == -609 { throw MusicScriptError.notRunning }
            throw MusicScriptError.failed(msg)
        }
        return result
    }

    func launchIfNeeded() async {
        if isRunning { return }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            cfg.addsToRecentItems = false
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            for _ in 0..<40 where !isRunning { try? await Task.sleep(nanoseconds: 100_000_000) }
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
    }

    // MARK: transport

    /// Plays one track and stops at its end (so Music doesn't move on while Drumless is still
    /// playing the last few seconds of it).
    func play(persistentID: String) throws {
        do {
            try run("""
            tell application "Music"
                set t to (first track of library playlist 1 whose persistent ID is "\(persistentID)")
                play t with once
            end tell
            """)
        } catch MusicScriptError.failed {
            try run("""
            tell application "Music"
                set t to (first track of library playlist 1 whose persistent ID is "\(persistentID)")
                play t
            end tell
            """)
        }
    }
    func restartCurrent() throws {
        try run("""
        tell application "Music"
            set player position to 0
            play
        end tell
        """)
    }
    func pause() throws { try run("tell application \"Music\" to pause") }
    func resume() throws { try run("tell application \"Music\" to play") }
    func setPosition(_ seconds: Double) throws {
        try run("tell application \"Music\" to set player position to \(String(format: "%.3f", max(0, seconds)))")
    }
    func playerState() -> String {
        guard isRunning, let d = try? run("tell application \"Music\" to get player state as string") else { return "stopped" }
        return d.stringValue ?? "stopped"
    }

    func nowPlaying() throws -> NowPlaying? {
        guard isRunning else { return nil }
        let d = try run("""
        tell application "Music"
            if player state is stopped then return {}
            set t to current track
            set loc to ""
            try
                if class of t is file track then set loc to POSIX path of (get location of t)
            end try
            set k to ""
            try
                set k to kind of t
            end try
            set pid to ""
            try
                set pid to persistent ID of t
            end try
            return {pid, name of t, artist of t, album of t, duration of t, loc, k, player state as string, player position}
        end tell
        """)
        guard d.numberOfItems >= 9 else { return nil }
        func s(_ i: Int) -> String { d.atIndex(i)?.stringValue ?? "" }
        let loc = s(6)
        var url: URL? = nil
        if !loc.isEmpty, FileManager.default.fileExists(atPath: loc) { url = URL(fileURLWithPath: loc) }
        return NowPlaying(persistentID: s(1), title: s(2).isEmpty ? "Unknown song" : s(2), artist: s(3), album: s(4),
                          duration: d.atIndex(5)?.doubleValue ?? 0, fileURL: url, kind: s(7), state: s(8),
                          position: d.atIndex(9)?.doubleValue ?? 0)
    }

    func currentArtwork() -> NSImage? {
        guard isRunning, let d = try? run("""
        tell application "Music"
            if player state is stopped then return missing value
            try
                return raw data of artwork 1 of current track
            end try
            return missing value
        end tell
        """) else { return nil }
        let data = d.data
        return data.isEmpty ? nil : NSImage(data: data)
    }

    // MARK: library (fallback when the iTunesLibrary framework is unavailable)

    func fetchLibrary() throws -> [LibraryTrack] {
        guard isRunning else { return [] }
        let d = try run("""
        with timeout of 600 seconds
        tell application "Music"
            set lib to library playlist 1
            set ids to persistent ID of every track of lib
            set nms to name of every track of lib
            set ars to artist of every track of lib
            set als to album of every track of lib
            set durs to duration of every track of lib
            set knds to kind of every track of lib
            set bpms to bpm of every track of lib
            set gens to genre of every track of lib
            set fids to {}
            set flocs to {}
            try
                set fids to persistent ID of every file track of lib
                set flocs to location of every file track of lib
            end try
            return {ids, nms, ars, als, durs, knds, bpms, gens, fids, flocs}
        end tell
        end timeout
        """)
        guard d.numberOfItems >= 10 else { return [] }
        func list(_ i: Int) -> NSAppleEventDescriptor? { d.atIndex(i) }
        guard let ids = list(1), let nms = list(2), let ars = list(3), let als = list(4), let durs = list(5),
              let knds = list(6), let bpms = list(7), let gens = list(8) else { return [] }
        var locByID: [String: URL] = [:]
        if let fids = list(9), let flocs = list(10), fids.numberOfItems == flocs.numberOfItems, fids.numberOfItems > 0 {
            for i in 1...fids.numberOfItems {
                if let id = fids.atIndex(i)?.stringValue, let u = flocs.atIndex(i)?.fileURLValue { locByID[id] = u }
            }
        }
        let n = ids.numberOfItems
        if n == 0 { return [] }
        var out: [LibraryTrack] = []
        out.reserveCapacity(n)
        for i in 1...n {
            guard let id = ids.atIndex(i)?.stringValue else { continue }
            let kind = (knds.atIndex(i)?.stringValue ?? "")
            let k = kind.lowercased()
            if k.contains("video") || k.contains("movie") { continue }
            var url = locByID[id]
            if let u = url, !FileManager.default.fileExists(atPath: u.path) { url = nil }
            let ext = url?.pathExtension.lowercased() ?? ""
            let protected = k.contains("protected") || (k.contains("apple music") && !k.contains("matched")) || ext == "m4p" || ext == "movpkg"
            out.append(LibraryTrack(id: id, title: nms.atIndex(i)?.stringValue ?? "Untitled", artist: ars.atIndex(i)?.stringValue ?? "",
                                    album: als.atIndex(i)?.stringValue ?? "", duration: durs.atIndex(i)?.doubleValue ?? 0,
                                    fileURL: url, isProtected: protected, isCloudOnly: url == nil,
                                    bpm: Int(bpms.atIndex(i)?.int32Value ?? 0), genre: gens.atIndex(i)?.stringValue ?? ""))
        }
        return out
    }
}
