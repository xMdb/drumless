import DrumlessCore
import Foundation

/// Analysis + metadata stored next to a cached drumless stem.
struct CachedAnalysis: Codable {
    var version: Int
    var analysis: BeatAnalysis
    var sampleCount: Int
    var title: String
}

/// Disk cache of drumless stems for local files (so re-opening a song is instant).
/// Only DRM-free files the user owns are cached; nothing captured in Live mode is ever written.
enum StemCache {
    static let formatVersion = 3
    static let maxBytes: Int64 = 4 * 1024 * 1024 * 1024

    static var directory: URL? {
        guard let base = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        let d = base.appendingPathComponent("Drumless/Stems", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Cache key from path, size and modification date (FNV-1a 64).
    static func key(for url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let date = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let s = "\(url.path)|\(size)|\(Int(date))|v\(formatVersion)"
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100_0000_01b3 }
        return String(format: "%016llx", h)
    }

    static func load(for url: URL) -> (drumless: PCMStereo, meta: CachedAnalysis)? {
        guard let dir = directory, let k = key(for: url) else { return nil }
        let stem = dir.appendingPathComponent(k + ".stem"), meta = dir.appendingPathComponent(k + ".json")
        guard let md = try? Data(contentsOf: meta),
              let m = try? JSONDecoder().decode(CachedAnalysis.self, from: md), m.version == formatVersion,
              let sd = try? Data(contentsOf: stem, options: .alwaysMapped),
              let s = StemFile.decode(sd), s.count == m.sampleCount else { return nil }
        // touch for LRU
        let now = Date()
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: stem.path)
        return (s, m)
    }

    static func store(for url: URL, drumless: PCMStereo, analysis: BeatAnalysis, title: String) {
        guard let dir = directory, let k = key(for: url) else { return }
        let m = CachedAnalysis(version: formatVersion, analysis: analysis, sampleCount: drumless.count, title: title)
        do {
            try StemFile.encode(drumless).write(to: dir.appendingPathComponent(k + ".stem"), options: .atomic)
            try JSONEncoder().encode(m).write(to: dir.appendingPathComponent(k + ".json"), options: .atomic)
        } catch {
            return
        }
        prune()
    }

    /// Update just the analysis (e.g. after the user corrected the downbeat).
    static func updateAnalysis(for url: URL, analysis: BeatAnalysis) {
        guard let dir = directory, let k = key(for: url) else { return }
        let metaURL = dir.appendingPathComponent(k + ".json")
        guard let md = try? Data(contentsOf: metaURL), var m = try? JSONDecoder().decode(CachedAnalysis.self, from: md) else { return }
        m.analysis = analysis
        try? JSONEncoder().encode(m).write(to: metaURL, options: .atomic)
    }

    static func totalSize() -> Int64 {
        guard let dir = directory, let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    static func clear() {
        guard let dir = directory else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    private static func prune() {
        guard let dir = directory,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }
        var stems = files.filter { $0.pathExtension == "stem" }.map { u -> (URL, Int64, Date) in
            let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return (u, Int64(v?.fileSize ?? 0), v?.contentModificationDate ?? .distantPast)
        }
        var total = stems.reduce(0) { $0 + $1.1 }
        if total <= maxBytes { return }
        stems.sort { $0.2 < $1.2 }
        for (u, size, _) in stems {
            if total <= maxBytes { break }
            try? FileManager.default.removeItem(at: u)
            try? FileManager.default.removeItem(at: u.deletingPathExtension().appendingPathExtension("json"))
            total -= size
        }
    }
}
