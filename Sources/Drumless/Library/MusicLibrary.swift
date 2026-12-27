import AppKit
import Foundation

/// A song in the user's Music (Apple Music / iTunes) library.
struct LibraryTrack: Identifiable, Hashable, Sendable {
    /// Music's persistent ID as 16 upper-case hex digits (what AppleScript uses).
    let id: String
    let title: String
    let artist: String
    let album: String
    let duration: Double          // seconds
    let fileURL: URL?             // local file, if downloaded/imported
    let isProtected: Bool         // DRM (Apple Music subscription download or old protected purchase)
    let isCloudOnly: Bool
    let bpm: Int                  // library BPM tag, 0 if none
    let genre: String

    /// Can be separated offline (instant replays, export, speed control).
    var isLocalPlayable: Bool { fileURL != nil && !isProtected }

    var sourceLabel: String {
        if isLocalPlayable { return "File" }
        if isProtected && fileURL != nil { return "Apple Music (downloaded)" }
        return "Apple Music"
    }

    static func fileTrack(url: URL) -> LibraryTrack {
        LibraryTrack(id: "file:" + url.path, title: url.deletingPathExtension().lastPathComponent, artist: "", album: "",
                     duration: 0, fileURL: url, isProtected: false, isCloudOnly: false, bpm: 0, genre: "")
    }
}

enum LibraryError: LocalizedError {
    case frameworkMissing
    case accessDenied
    case scriptFailed(String)
    var errorDescription: String? {
        switch self {
        case .frameworkMissing: return "The iTunes Library framework isn't available on this Mac."
        case .accessDenied: return "Drumless doesn't have access to your Music library. Allow it in System Settings › Privacy & Security › Media & Apple Music."
        case .scriptFailed(let s): return s
        }
    }
}

/// Reads the Music library. Uses Apple's iTunesLibrary framework (loaded at run time so the app builds
/// without special SDK search paths); falls back to asking the Music app via AppleScript.
/// KVC that never throws an Objective-C exception for an unknown key.
@inline(__always) private func kv(_ o: NSObject, _ key: String) -> Any? {
    o.responds(to: NSSelectorFromString(key)) ? o.value(forKey: key) : nil
}

enum MusicLibraryLoader {
    /// ITLibMediaItem objects by persistent ID (kept for artwork lookups). Written once per load.
    private static let itemsLock = NSLock()
    private static var itemsByID: [String: NSObject] = [:]
    private static var libraryObject: NSObject?

    static func load() async throws -> [LibraryTrack] {
        // ITLibrary blocks on XPC; keep it off the main thread.
        let viaFramework: Result<[LibraryTrack], Error> = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do { cont.resume(returning: .success(try loadWithITLibrary())) } catch { cont.resume(returning: .failure(error)) }
            }
        }
        if case .success(let tracks) = viaFramework, !tracks.isEmpty { return tracks }
        // Fallback: AppleScript (on the Music queue, off the main thread).
        let scripted = try await MusicAppBridge.shared.perform { try $0.fetchLibrary() }
        if !scripted.isEmpty { return scripted }
        if case .failure(let e) = viaFramework { throw e }
        return []
    }

    // MARK: iTunesLibrary via the Objective-C runtime

    private static func loadWithITLibrary() throws -> [LibraryTrack] {
        let paths = ["/Library/Frameworks/iTunesLibrary.framework", "/System/Library/Frameworks/iTunesLibrary.framework"]
        var loaded = NSClassFromString("ITLibrary") != nil
        for p in paths where !loaded {
            if let b = Bundle(path: p), b.load() { loaded = NSClassFromString("ITLibrary") != nil }
        }
        guard loaded, let cls = NSClassFromString("ITLibrary") else { throw LibraryError.frameworkMissing }
        // +[ITLibrary libraryWithAPIVersion:error:] called through its implementation pointer
        typealias Factory = @convention(c) (AnyClass, Selector, NSString, AutoreleasingUnsafeMutablePointer<NSError?>?) -> UnsafeMutableRawPointer?
        let sel = NSSelectorFromString("libraryWithAPIVersion:error:")
        guard let method = class_getClassMethod(cls, sel) else { throw LibraryError.frameworkMissing }
        let factory = unsafeBitCast(method_getImplementation(method), to: Factory.self)
        var nsError: NSError?
        guard let raw = factory(cls, sel, "1.0" as NSString, &nsError) else {
            if let e = nsError { throw e }
            throw LibraryError.accessDenied
        }
        let lib = Unmanaged<NSObject>.fromOpaque(raw).takeUnretainedValue()   // autoreleased: +0
        guard let items = kv(lib, "allMediaItems") as? [NSObject] else { return [] }
        var out: [LibraryTrack] = []
        var map: [String: NSObject] = [:]
        out.reserveCapacity(items.count)
        for item in items {
            // only audio songs
            if let isVideo = kv(item, "isVideo") as? Bool, isVideo { continue }
            let mediaKind = (kv(item, "mediaKind") as? NSNumber)?.intValue ?? 2
            // ITLibMediaItemMediaKindSong == 2; also keep "unknown"(1) items that have audio files
            if mediaKind != 2 && mediaKind != 1 { continue }
            let title = (kv(item, "title") as? String) ?? "Untitled"
            let artistObj = kv(item, "artist") as? NSObject
            let artist = (artistObj.flatMap { kv($0, "name") } as? String) ?? ""
            let albumObj = kv(item, "album") as? NSObject
            let album = (albumObj.flatMap { kv($0, "title") } as? String) ?? ""
            let ms = (kv(item, "totalTime") as? NSNumber)?.doubleValue ?? 0
            let location = kv(item, "location") as? URL
            let drm = (kv(item, "isDRMProtected") as? Bool) ?? false
            let cloud = (kv(item, "isCloud") as? Bool) ?? false
            let bpm = (kv(item, "beatsPerMinute") as? NSNumber)?.intValue ?? 0
            let genre = (kv(item, "genre") as? String) ?? ""
            let kind = ((kv(item, "kind") as? String) ?? "").lowercased()
            guard let pid = kv(item, "persistentID") as? NSNumber else { continue }
            let hex = String(format: "%016llX", pid.uint64Value)
            var url: URL? = nil
            if let l = location, l.isFileURL, FileManager.default.fileExists(atPath: l.path) { url = l }
            let protected = drm || kind.contains("protected") || (kind.contains("apple music") && !kind.contains("matched"))
                || url?.pathExtension.lowercased() == "m4p" || url?.pathExtension.lowercased() == "movpkg"
            out.append(LibraryTrack(id: hex, title: title, artist: artist, album: album, duration: ms / 1000, fileURL: url,
                                    isProtected: protected, isCloudOnly: url == nil && cloud, bpm: bpm, genre: genre))
            map[hex] = item
        }
        itemsLock.lock()
        itemsByID = map
        libraryObject = lib
        itemsLock.unlock()
        return out
    }

    /// Artwork for a library track (best effort and possibly slow, so call it off the main thread).
    static func artwork(for track: LibraryTrack) -> NSImage? {
        itemsLock.lock()
        let item = itemsByID[track.id]
        itemsLock.unlock()
        if let item = item,
           (kv(item, "hasArtworkAvailable") as? Bool) ?? true,
           let art = kv(item, "artwork") as? NSObject,
           let img = kv(art, "image") as? NSImage {
            return img
        }
        return nil
    }
}
