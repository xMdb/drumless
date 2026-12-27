import Foundation

/// Time spent playing along, per day and song (Application Support/Drumless/practice.json).
/// Past 20,000 entries, those older than the newest 60 days fold into one per month and song,
/// so the file stays small however long it is used.
public final class PracticeLog: @unchecked Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        /// Calendar day in the user's time zone, "2026-12-27".
        public var day: String
        public var song: String
        public var title: String
        public var artist: String
        public var seconds: Double
        /// "file" or "live".
        public var mode: String
        /// The fastest playback speed held for at least 10 s (files only; 1 = original speed).
        public var topSpeed: Double?
        public init(day: String, song: String, title: String, artist: String, seconds: Double, mode: String, topSpeed: Double? = nil) {
            self.day = day; self.song = song; self.title = title; self.artist = artist
            self.seconds = seconds; self.mode = mode; self.topSpeed = topSpeed
        }
    }
    struct File: Codable { var entries: [Entry] = [] }
    private let store: JSONFileStore<File>
    public let calendar: Calendar

    public init(directory: URL, calendar: Calendar = .current) {
        store = JSONFileStore(url: directory.appendingPathComponent("practice.json"), empty: File())
        self.calendar = calendar
    }

    public func dayKey(_ d: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Adds playing time to today's entry for a song.
    public func add(seconds: Double, song: String, title: String, artist: String, mode: String, topSpeed: Double? = nil, at date: Date = Date()) {
        guard seconds > 0, seconds.isFinite, !song.isEmpty else { return }
        let day = dayKey(date)
        let speed = topSpeed.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        store.update { f in
            if let i = f.entries.lastIndex(where: { $0.day == day && $0.song == song }) {
                f.entries[i].seconds += seconds
                f.entries[i].title = title; f.entries[i].artist = artist
                f.entries[i].topSpeed = Self.faster(f.entries[i].topSpeed, speed)
            } else {
                f.entries.append(Entry(day: day, song: song, title: title, artist: artist, seconds: seconds, mode: mode, topSpeed: speed))
            }
            if f.entries.count > 20_000 { Self.compact(&f.entries, keepDays: 60, today: day) }
        }
    }

    /// Keeps the newest `keepDays` days as they are and the rest as one entry per month and song.
    public static func compact(_ e: inout [Entry], keepDays: Int, today: String) {
        let cutoff = Set(e.map(\.day)).sorted(by: >).prefix(keepDays).last ?? today
        var folded: [String: Entry] = [:]
        var keep: [Entry] = []
        for x in e {
            if x.day >= cutoff { keep.append(x); continue }
            let k = String(x.day.prefix(7)) + "-01|" + x.song
            if var f = folded[k] { f.seconds += x.seconds; f.topSpeed = faster(f.topSpeed, x.topSpeed); folded[k] = f } else { var f = x; f.day = String(x.day.prefix(7)) + "-01"; folded[k] = f }
        }
        e = folded.values.sorted { $0.day < $1.day } + keep
    }

    static func faster(_ a: Double?, _ b: Double?) -> Double? {
        switch (a, b) { case let (x?, y?): return max(x, y); case (nil, let y): return y; case (let x, nil): return x }
    }

    public func removeAll() { store.reset() }
    public var entries: [Entry] { store.read { $0.entries } }

    public struct Summary: Equatable {
        public var totalSeconds: Double = 0
        public var weekSeconds: Double = 0
        public var todaySeconds: Double = 0
        public var days: Int = 0
        /// Days in a row with practice, ending today or yesterday.
        public var streak: Int = 0
        public var lastDays: [(day: String, seconds: Double)] = []
        public var artists: [(name: String, seconds: Double)] = []
        public var songs: [(title: String, artist: String, seconds: Double, topSpeed: Double?)] = []
        public static func == (a: Summary, b: Summary) -> Bool {
            a.totalSeconds == b.totalSeconds && a.days == b.days && a.streak == b.streak && a.lastDays.map(\.seconds) == b.lastDays.map(\.seconds)
        }
    }

    public func summary(now: Date = Date(), days n: Int = 30) -> Summary {
        let e = entries
        var s = Summary()
        let today = dayKey(now)
        var perDay: [String: Double] = [:], perArtist: [String: Double] = [:]
        var perSong: [String: (String, String, Double, Double?)] = [:]
        for x in e {
            s.totalSeconds += x.seconds
            perDay[x.day, default: 0] += x.seconds
            perArtist[x.artist.isEmpty ? "Unknown artist" : x.artist, default: 0] += x.seconds
            let old = perSong[x.song] ?? (x.title, x.artist, 0, nil)
            perSong[x.song] = (x.title, x.artist, old.2 + x.seconds, Self.faster(old.3, x.topSpeed))
        }
        s.days = perDay.count
        s.todaySeconds = perDay[today] ?? 0
        var dayList: [String] = []
        for k in 0..<n {
            guard let d = calendar.date(byAdding: .day, value: -k, to: now) else { continue }
            dayList.append(dayKey(d))
        }
        s.lastDays = dayList.reversed().map { ($0, perDay[$0] ?? 0) }
        s.weekSeconds = dayList.prefix(7).map { perDay[$0] ?? 0 }.reduce(0, +)
        // streak: consecutive days back from today (or from yesterday if today has nothing yet)
        var k = (perDay[today] ?? 0) > 0 ? 0 : 1
        while let d = calendar.date(byAdding: .day, value: -k, to: now), (perDay[dayKey(d)] ?? 0) > 0 { s.streak += 1; k += 1 }
        s.artists = perArtist.map { ($0.key, $0.value) }.sorted { $0.1 > $1.1 }
        s.songs = perSong.values.map { ($0.0, $0.1, $0.2, $0.3) }.sorted { $0.2 > $1.2 }
        return s
    }
}
