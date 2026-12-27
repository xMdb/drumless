import AppKit
import Combine
import DrumlessCore
import Foundation

/// An audio file found in an added folder.
struct FolderFile: Identifiable, Hashable, Codable, Sendable {
    /// Path relative to the folder root ("Artist/Album/01 Song.flac").
    var rel: String
    var size: Int64
    var modified: Double
    var id: String { rel }
    var name: String { (rel as NSString).lastPathComponent }
    var title: String { (name as NSString).deletingPathExtension }
    var dir: String { (rel as NSString).deletingLastPathComponent }
}

/// A node of a folder's tree (directories first, then files, by name). Built off the main
/// thread and never changed after that.
final class FolderNode: Identifiable, Hashable, @unchecked Sendable {
    let id: String
    let name: String
    let file: FolderFile?
    var children: [FolderNode]?
    init(id: String, name: String, file: FolderFile?, children: [FolderNode]?) {
        self.id = id; self.name = name; self.file = file; self.children = children
    }
    static func == (a: FolderNode, b: FolderNode) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }

    static func tree(_ files: [FolderFile], rootID: String) -> [FolderNode] {
        final class Dir { var dirs: [String: Dir] = [:]; var files: [FolderFile] = [] }
        let root = Dir()
        for f in files {
            var d = root
            for part in f.dir.split(separator: "/") where !part.isEmpty {
                let k = String(part)
                if let next = d.dirs[k] { d = next } else { let n = Dir(); d.dirs[k] = n; d = n }
            }
            d.files.append(f)
        }
        func build(_ d: Dir, path: String) -> [FolderNode] {
            let dirs = d.dirs.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { k -> FolderNode in
                let p = path.isEmpty ? k : path + "/" + k
                return FolderNode(id: rootID + "/" + p + "/", name: k, file: nil, children: build(d.dirs[k]!, path: p))
            }
            let files = d.files.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .map { FolderNode(id: rootID + "/" + $0.rel, name: $0.title, file: $0, children: nil) }
            return dirs + files
        }
        return build(root, path: "")
    }
}

/// A folder you added (local, external drive or network share).
struct FolderRoot: Identifiable {
    var id: String
    var url: URL
    var name: String
    var isNetwork: Bool
    var files: [FolderFile] = []
    var tree: [FolderNode] = []
    /// Lower-cased paths, for search (same order as `files`).
    var searchKeys: [String] = []
    /// Position of each file in `files` (which is kept in folder order).
    var order: [String: Int] = [:]
    var scanning = false
    var scanned = 0
    var error: String?

    /// Everything derived from a file list, computed in one go off the main thread.
    struct Index: Sendable {
        let files: [FolderFile]
        let tree: [FolderNode]
        let searchKeys: [String]
        let order: [String: Int]
        init(_ files: [FolderFile], rootID: String) {
            self.files = files
            tree = FolderNode.tree(files, rootID: rootID)
            searchKeys = files.map { $0.rel.lowercased() }
            var o: [String: Int] = [:]
            o.reserveCapacity(files.count)
            for (i, f) in files.enumerated() { o[f.rel] = i }
            order = o
        }
    }

    mutating func apply(_ ix: Index) {
        files = ix.files; tree = ix.tree; searchKeys = ix.searchKeys; order = ix.order
    }
}

/// A search hit (unique across folders: two shares can hold the same relative path).
struct FolderHit: Identifiable {
    let root: String
    let file: FolderFile
    var id: String { root + "/" + file.rel }
}

/// Folders added to the sidebar, like a code editor's explorer. They're remembered as bookmarks
/// (so a network share is found again after it remounts), scanned in the background with bulk
/// directory reads, and their index is kept on disk so the next launch shows them instantly.
@MainActor
final class FolderLibrary: ObservableObject {
    @Published private(set) var roots: [FolderRoot] = [] { didSet { searchCache = nil } }
    private var searchCache: (query: String, hits: [FolderHit])?
    static let audioExtensions: Set<String> = ["flac", "mp3", "m4a", "aac", "alac", "wav", "wave", "aif", "aiff", "aifc", "caf", "m4b"]
    private let defaults = UserDefaults.standard
    private var scans: [String: Task<Void, Never>] = [:]

    init() {
        for d in (defaults.array(forKey: "folderBookmarks") as? [Data]) ?? [] {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: d, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale) else { continue }
            add(url, save: false)
        }
        if !roots.isEmpty { saveBookmarks() }   // refreshes stale bookmarks
    }

    func chooseFolder() {
        let p = NSOpenPanel()
        p.title = "Add a music folder"
        p.message = "Pick a folder with your audio files: on this Mac, a drive or a network (SMB) share."
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.allowsMultipleSelection = true
        p.prompt = "Add"
        if p.runModal() == .OK { for u in p.urls { add(u) } }
    }

    func add(_ url: URL, save: Bool = true) {
        let u = url.standardizedFileURL
        let id = Self.rootID(u)
        if roots.contains(where: { $0.id == id }) { return }
        var net = false
        if let v = try? u.resourceValues(forKeys: [.volumeIsLocalKey]), let local = v.volumeIsLocal { net = !local }
        var r = FolderRoot(id: id, url: u, name: u.lastPathComponent.isEmpty ? u.path : u.lastPathComponent, isNetwork: net)
        r.scanning = true
        roots.append(r)
        if save { saveBookmarks() }
        // the saved index (shown at once) is read and sorted into a tree off the main thread,
        // then the folder is scanned again for changes
        guard let file = indexURL(id) else { rescan(id); return }
        scans[id] = Task { [weak self] in
            let ix = await Task.detached(priority: .userInitiated) { () -> FolderRoot.Index? in
                guard let d = try? Data(contentsOf: file), let files = try? JSONDecoder().decode([FolderFile].self, from: d) else { return nil }
                return FolderRoot.Index(files, rootID: id)
            }.value
            guard let self = self, !Task.isCancelled else { return }
            if let ix = ix, let j = self.roots.firstIndex(where: { $0.id == id }) { self.roots[j].apply(ix) }
            self.scans[id] = nil
            self.rescan(id)
        }
    }

    func remove(_ id: String) {
        scans[id]?.cancel(); scans[id] = nil
        roots.removeAll { $0.id == id }
        if let f = indexURL(id) { try? FileManager.default.removeItem(at: f) }
        saveBookmarks()
    }

    func reveal(_ id: String) {
        guard let r = roots.first(where: { $0.id == id }) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([r.url])
    }

    func url(of f: FolderFile, in rootID: String) -> URL? {
        roots.first(where: { $0.id == rootID }).map { $0.url.appendingPathComponent(f.rel) }
    }

    /// The files after `f` in its folder's order (for preparing the next songs ahead).
    func next(after f: FolderFile, in rootID: String, count: Int = 1) -> [FolderFile] {
        guard let r = roots.first(where: { $0.id == rootID }), let i = r.order[f.rel] else { return [] }
        return Array(r.files[(i + 1)...].prefix(count))
    }

    /// Search all folders (file and folder names), at most `limit` results. The result is
    /// remembered until the query or the folders change, so redrawing the list costs nothing.
    func search(_ q: String, limit: Int = 400) -> [FolderHit] {
        let query = q.lowercased()
        if let c = searchCache, c.query == query { return c.hits }
        let terms = query.split(separator: " ").map(String.init)
        var out: [FolderHit] = []
        if !terms.isEmpty {
            scan: for r in roots {
                for (i, key) in r.searchKeys.enumerated() where i < r.files.count && terms.allSatisfy({ key.contains($0) }) {
                    out.append(FolderHit(root: r.id, file: r.files[i]))
                    if out.count >= limit { break scan }
                }
            }
        }
        searchCache = (query, out)
        return out
    }

    func rescan(_ id: String) {
        guard let i = roots.firstIndex(where: { $0.id == id }) else { return }
        scans[id]?.cancel()
        roots[i].scanning = true
        roots[i].scanned = 0
        roots[i].error = nil
        let url = roots[i].url
        scans[id] = Task { [weak self] in
            let progress: @Sendable (Int) -> Void = { n in
                Task { @MainActor in
                    guard let self = self, let j = self.roots.firstIndex(where: { $0.id == id }) else { return }
                    self.roots[j].scanned = n
                }
            }
            let old = self?.roots.first(where: { $0.id == id })?.files ?? []
            let indexFile = self?.indexURL(id)
            // scan, compare, build the tree and save the index all off the main thread
            let result = await Task.detached(priority: .utility) { () -> Result<FolderRoot.Index?, Error> in
                Result {
                    let files = try FolderScanner.scan(url, progress: progress)
                    if files == old { return nil }
                    if let f = indexFile, let d = try? JSONEncoder().encode(files) { try? d.write(to: f, options: .atomic) }
                    return FolderRoot.Index(files, rootID: id)
                }
            }.value
            guard let self = self, !Task.isCancelled, let j = self.roots.firstIndex(where: { $0.id == id }) else { return }
            self.roots[j].scanning = false
            switch result {
            case .success(let ix):
                if let ix = ix { self.roots[j].apply(ix) }
            case .failure(let e):
                // a share that isn't mounted right now: keep the last index, say so
                self.roots[j].error = (e as NSError).code == NSFileReadNoSuchFileError
                    ? "Not available right now (is the share connected?)" : e.localizedDescription
            }
            self.scans[id] = nil
        }
    }

    // MARK: persistence

    private static func rootID(_ u: URL) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325   // FNV-1a 64
        for b in u.path.utf8 { h ^= UInt64(b); h = h &* 0x100_0000_01b3 }
        return String(format: "%016llx", h)
    }

    private func saveBookmarks() {
        let marks = roots.compactMap { try? $0.url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) }
        defaults.set(marks, forKey: "folderBookmarks")
    }

    private func indexURL(_ id: String) -> URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        let d = base.appendingPathComponent("Drumless/FolderIndex", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent(id + ".json")
    }

}

/// Directory walking tuned for network shares: one bulk attribute read per directory (the
/// enumerator asks for name, type, size and date together, which macOS turns into
/// getattrlistbulk calls), no per-file stat, no file opened, hidden files and packages skipped.
enum FolderScanner {
    static func scan(_ root: URL, progress: @Sendable (Int) -> Void) throws -> [FolderFile] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)
        }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                      options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in true }) else {
            return []
        }
        let rootPath = root.standardizedFileURL.path
        let base = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        var out: [FolderFile] = []
        var seen = 0
        for case let u as URL in en {
            seen += 1
            if seen % 500 == 0 { progress(out.count); if Task.isCancelled { break } }
            let ext = u.pathExtension.lowercased()
            guard FolderLibrary.audioExtensions.contains(ext) else { continue }
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, v.isSymbolicLink != true else { continue }
            let p = u.standardizedFileURL.path
            guard p.hasPrefix(base) else { continue }   // never outside the folder (symlinked dirs)
            let rel = String(p.dropFirst(base.count))
            if rel.isEmpty { continue }
            out.append(FolderFile(rel: rel, size: Int64(v.fileSize ?? 0), modified: v.contentModificationDate?.timeIntervalSince1970 ?? 0))
            if out.count >= 200_000 { break }
        }
        progress(out.count)
        return out.sorted { $0.rel.localizedStandardCompare($1.rel) == .orderedAscending }
    }
}
