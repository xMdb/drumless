import Foundation

// MARK: - Tempo knowledge from outside the audio

/// A song's verified beatgrid, saved after it has been confirmed over a long stretch of the song.
public struct CachedTempo: Codable, Equatable, Sendable {
    public var bpm: Double
    /// Time of the first downbeat, in seconds after the song's first audible sample (0 ≤ x < one bar).
    public var firstDownbeat: Double
    public var beatsPerBar: Int
    public var savedAt: Date
    public init(bpm: Double, firstDownbeat: Double, beatsPerBar: Int = 4, savedAt: Date = Date()) {
        self.bpm = bpm; self.firstDownbeat = firstDownbeat; self.beatsPerBar = beatsPerBar; self.savedAt = savedAt
    }
    public var period: Double { 60 / bpm }
}

/// What is known about a song's tempo before listening.
public enum TempoPrior: Equatable, Sendable {
    /// Only the BPM (e.g. from Deezer, or a cached grid when the song isn't played from its start).
    case bpm(Double)
    /// A verified grid: the click can start with the song's first beat.
    case grid(CachedTempo)
    public var bpm: Double {
        switch self { case .bpm(let b): return b; case .grid(let g): return g.bpm }
    }
}

/// Verified beatgrids per song, stored as JSON (Application Support/Drumless/tempos.json).
public final class TempoCache: @unchecked Sendable {
    private let store: JSONFileStore<[String: CachedTempo]>

    public init(directory: URL) {
        store = JSONFileStore(url: directory.appendingPathComponent("tempos.json"), empty: [:])
    }

    public static func key(persistentID: String?, title: String, artist: String, duration: Double) -> String {
        if let p = persistentID, !p.isEmpty { return "pid:" + p }
        return "meta:\(title.lowercased())|\(artist.lowercased())|\(Int(duration.rounded()))"
    }

    public func get(_ key: String) -> CachedTempo? { store.read { $0[key] } }
    public func set(_ key: String, _ t: CachedTempo) { store.update { $0[key] = t } }
    public func remove(_ key: String) { store.update { $0[key] = nil } }
    public func removeAll() { store.reset() }
    public var count: Int { store.read { $0.count } }
}


/// Tempos you set for a song yourself, and the online databases' answers (cached for 30 days,
/// "not found" included, so a song isn't looked up again every time it plays).
public final class SongTempoStore: @unchecked Sendable {
    public struct Online: Codable, Equatable, Sendable {
        public var bpm: Double?
        public var sources: [String]
        public var confirmed: Bool
        public var at: Date
        public init(bpm: Double?, sources: [String], confirmed: Bool, at: Date = Date()) {
            self.bpm = bpm; self.sources = sources; self.confirmed = confirmed; self.at = at
        }
    }
    private struct File: Codable { var overrides: [String: Double] = [:]; var online: [String: Online] = [:] }
    private let store: JSONFileStore<File>
    public static let onlineLifetime: TimeInterval = 30 * 24 * 3600

    public init(directory: URL) {
        store = JSONFileStore(url: directory.appendingPathComponent("tempo-extra.json"), empty: File())
    }

    public func override(_ key: String) -> Double? { store.read { $0.overrides[key] } }
    public func setOverride(_ key: String, _ bpm: Double?) {
        store.update { f in
            if let b = bpm, b >= 30, b <= 300 { f.overrides[key] = b } else { f.overrides[key] = nil }
        }
    }
    public var overrideCount: Int { store.read { $0.overrides.count } }

    public func online(_ key: String, now: Date = Date()) -> Online? {
        store.read { f in
            // "not found" may have been a network problem: ask again after two days
            guard let o = f.online[key], now.timeIntervalSince(o.at) < (o.bpm == nil ? 2 * 24 * 3600 : Self.onlineLifetime) else { return nil }
            return o
        }
    }
    public func setOnline(_ key: String, _ o: Online) {
        store.update { f in
            f.online[key] = o
            if f.online.count > 5000 {   // keep the file small: drop the oldest answers
                let old = f.online.sorted { $0.value.at < $1.value.at }.prefix(f.online.count - 4000).map(\.key)
                for k in old { f.online[k] = nil }
            }
        }
    }

    public func removeAll() { store.reset() }
}
