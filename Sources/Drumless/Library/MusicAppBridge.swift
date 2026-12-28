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

/// What a poll of the Music app found.
enum MusicPoll: Sendable {
    case notRunning
    /// Music answered: nothing is loaded (player state "stopped").
    case stopped
    case track(NowPlaying)
    /// The poll itself failed (Music busy, timed out, not allowed): says nothing about the song.
    case failed(String)
}

/// Talks to the Music app with AppleScript (Apple Events).
///
/// Apple Events to Music can take a long time when Music is busy (loading a stream, drawing
/// artwork), so every script runs on one serial background queue, never on the main thread: the
/// UI can't freeze, and taps and clicks keep their timing. Scripts are compiled once and cached.
/// Call the synchronous methods only through `perform` / `send`.
final class MusicAppBridge: @unchecked Sendable {
    static let shared = MusicAppBridge()
    static let bundleID = "com.apple.Music"
    private let queue = DispatchQueue(label: "Drumless.Music.AppleScript", qos: .userInitiated)
    private var compiled: [String: NSAppleScript] = [:]     // queue only

    var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty }

    /// Run Music commands in order, off the main thread, and wait for the result.
    func perform<T>(_ body: @escaping (MusicAppBridge) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
            queue.async {
                do { c.resume(returning: try body(self)) } catch { c.resume(throwing: error) }
            }
        }
    }

    /// Run Music commands in order, off the main thread, without waiting (errors are ignored).
    func send(_ body: @escaping (MusicAppBridge) throws -> Void) {
        queue.async { try? body(self) }
    }

    /// Poll what Music is playing (never throws; a failed poll is reported as such).
    func poll() async -> MusicPoll {
        (try? await perform { b -> MusicPoll in
            guard b.isRunning else { return .notRunning }
            do {
                if let np = try b.nowPlaying() { return .track(np) }
                return .stopped
            } catch {
                return .failed(error.localizedDescription)
            }
        }) ?? .failed("cancelled")
    }

    /// Persistent IDs are hexadecimal; anything else is refused before it reaches a script.
    static func isValidPersistentID(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 32 && s.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains($0) }
    }

    @discardableResult
    func run(_ source: String) throws -> NSAppleEventDescriptor {
        dispatchPrecondition(condition: .onQueue(queue))
        let script: NSAppleScript
        if let c = compiled[source] {
            script = c
        } else {
            guard let s = NSAppleScript(source: source) else { throw MusicScriptError.failed("Could not build AppleScript") }
            var cerr: NSDictionary?
            if !s.compileAndReturnError(&cerr) {
                throw MusicScriptError.failed((cerr?[NSAppleScript.errorMessage] as? String) ?? "AppleScript didn't compile")
            }
            if compiled.count > 64 { compiled.removeAll() }
            compiled[source] = s
            script = s
        }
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
        guard Self.isValidPersistentID(persistentID) else { throw MusicScriptError.failed("Not a Music track ID") }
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
    func pause() throws { try run("with timeout of 4 seconds\ntell application \"Music\" to pause\nend timeout") }
    func resume() throws { try run("with timeout of 4 seconds\ntell application \"Music\" to play\nend timeout") }
    /// Music's own Next and Previous (they follow its playlist, shuffle and repeat).
    func nextTrack() throws { try run("with timeout of 4 seconds\ntell application \"Music\" to next track\nend timeout") }
    func previousTrack() throws { try run("with timeout of 4 seconds\ntell application \"Music\" to previous track\nend timeout") }

    /// Music's shuffle and repeat settings ("off", "one" or "all").
    func shuffleAndRepeat() throws -> (shuffle: Bool, repeatMode: String) {
        let d = try run("tell application \"Music\" to return {shuffle enabled as string, song repeat as string}")
        guard d.numberOfItems >= 2 else { return (false, "off") }
        return ((d.atIndex(1)?.stringValue ?? "false") == "true", d.atIndex(2)?.stringValue ?? "off")
    }
    func setShuffle(_ on: Bool) throws { try run("tell application \"Music\" to set shuffle enabled to \(on ? "true" : "false")") }
    /// `mode`: off, one or all (anything else is refused before it reaches a script).
    func setRepeat(_ mode: String) throws {
        guard ["off", "one", "all"].contains(mode) else { throw MusicScriptError.failed("Not a repeat mode") }
        try run("tell application \"Music\" to set song repeat to \(mode)")
    }
    func setPosition(_ seconds: Double) throws {
        try run("tell application \"Music\" to set player position to \(String(format: "%.3f", max(0, seconds)))")
    }

    func nowPlaying() throws -> NowPlaying? {
        guard isRunning else { return nil }
        let d = try run("""
        with timeout of 4 seconds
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
        end timeout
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
