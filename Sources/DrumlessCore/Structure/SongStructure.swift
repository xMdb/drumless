import Foundation

/// A stretch of a song at one tempo. Times are seconds of song time.
public struct TempoSegment: Codable, Equatable, Sendable {
    /// Where the segment starts (its first beat).
    public var start: Double
    /// nil: free time (no steady beat, no click).
    public var bpm: Double?
    public var beatsPerBar: Int
    /// The time of one bar line in this segment (any one; the grid extends both ways).
    public var barLine: Double

    public init(start: Double, bpm: Double?, beatsPerBar: Int = 4, barLine: Double? = nil) {
        self.start = start; self.bpm = bpm; self.beatsPerBar = max(1, beatsPerBar); self.barLine = barLine ?? start
    }
    public var period: Double? { bpm.map { 60 / $0 } }
}

/// A named part of a song.
public struct SongSection: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case intro, verse, preChorus, chorus, bridge, solo, instrumental, breakdown, interlude, outro, part

        public var name: String {
            switch self {
            case .intro: return "Intro"
            case .verse: return "Verse"
            case .preChorus: return "Pre-chorus"
            case .chorus: return "Chorus"
            case .bridge: return "Bridge"
            case .solo: return "Solo"
            case .instrumental: return "Instrumental"
            case .breakdown: return "Breakdown"
            case .interlude: return "Interlude"
            case .outro: return "Outro"
            case .part: return "Part"
            }
        }

        /// The word the cue voice says for it.
        public var cue: CueWord {
            switch self {
            case .intro: return .intro
            case .verse: return .verse
            case .preChorus: return .preChorus
            case .chorus: return .chorus
            case .bridge: return .bridge
            case .solo: return .solo
            case .instrumental: return .instrumental
            case .breakdown: return .breakdown
            case .interlude: return .interlude
            case .outro: return .outro
            case .part: return .part
            }
        }
    }

    public var start: Double
    public var kind: Kind
    /// Shown as is ("Verse 2"); empty means the kind's name with its number.
    public var label: String
    public var id: Double { start }

    public init(start: Double, kind: Kind, label: String = "") {
        self.start = start; self.kind = kind; self.label = label
    }
}

/// What is known about a song's form: tempo map, sections, intro and outro. Each part records
/// whether you set it by hand; hand edits survive a new analysis.
public struct SongStructure: Codable, Equatable, Sendable {
    public var duration: Double
    public var tempo: [TempoSegment]
    public var sections: [SongSection]
    /// The intro ends here (nil: no intro).
    public var introEnd: Double?
    /// The outro starts here (nil: no outro).
    public var outroStart: Double?
    public var editedTempo = false
    public var editedSections = false
    public var editedIntroOutro = false
    /// The song was analysed from start to end (live songs: heard completely).
    public var complete = true
    /// Peak outline for the overview (live songs only; files draw their own waveform).
    public var outline: [Float] = []
    public var savedAt = Date()
    /// `StructureAnalyzer.version` that made the map (nil: before versions were kept, version 1).
    public var analysisVersion: Int?

    public init(duration: Double, tempo: [TempoSegment] = [], sections: [SongSection] = [], introEnd: Double? = nil, outroStart: Double? = nil) {
        self.duration = duration; self.tempo = tempo; self.sections = sections; self.introEnd = introEnd; self.outroStart = outroStart
    }

    /// More than one tempo (or a free-time stretch): the click follows the map.
    public var hasTempoChanges: Bool { tempo.count > 1 }

    /// The tempo parts a single tempo (a database gives one per song) belongs to: those within
    /// 4 % of it, allowing half and double time, or the parts with the closest tempo if none is
    /// that near.
    public func parts(nearBPM bpm: Double) -> [Int] {
        func distance(_ b: Double) -> Double { [b, b * 2, b / 2].map { abs(log2($0 / bpm)) }.min() ?? 9 }
        let timed = tempo.indices.filter { tempo[$0].bpm != nil }
        let near = timed.filter { distance(tempo[$0].bpm!) < log2(1.04) }
        if !near.isEmpty { return near }
        guard let best = timed.map({ distance(tempo[$0].bpm!) }).min() else { return [] }
        return timed.filter { distance(tempo[$0].bpm!) < best + 0.0015 }   // the closest tempo, in every part that has it
    }

    /// The segment playing at time t.
    public func segment(at t: Double) -> TempoSegment? {
        guard var s = tempo.first else { return nil }
        for x in tempo where x.start <= t + 1e-9 { s = x }
        return s
    }

    /// The section playing at time t.
    public func section(at t: Double) -> SongSection? {
        sections.last(where: { $0.start <= t + 1e-9 })
    }

    /// Labels with numbers where a kind repeats ("Verse 1", "Verse 2"); hand-typed labels stay.
    public func displayLabels() -> [String] {
        var count: [SongSection.Kind: Int] = [:], total: [SongSection.Kind: Int] = [:]
        for s in sections { total[s.kind, default: 0] += 1 }
        return sections.map { s in
            if !s.label.isEmpty { return s.label }
            count[s.kind, default: 0] += 1
            let n = count[s.kind]!
            return (total[s.kind]! > 1 && s.kind != .intro && s.kind != .outro) ? "\(s.kind.name) \(n)" : s.kind.name
        }
    }

    /// Keeps everything in order and inside the song: sorted, no two starts closer than 0.5 s,
    /// intro before outro.
    public mutating func normalize() {
        tempo.sort { $0.start < $1.start }
        var t: [TempoSegment] = []
        for s in tempo where s.start >= -0.01 && s.start < max(duration, 1) {
            if let last = t.last, s.start - last.start < 0.5 { t[t.count - 1] = s } else { t.append(s) }
        }
        if var first = t.first, first.start > 0 { first.start = 0; t[0] = first }
        tempo = t
        sections.sort { $0.start < $1.start }
        var u: [SongSection] = []
        for s in sections where s.start >= -0.01 && s.start < max(duration, 1) {
            if let last = u.last, s.start - last.start < 0.5 { u[u.count - 1] = s } else { u.append(s) }
        }
        sections = u
        if let i = introEnd, i <= 0.05 || i >= duration { introEnd = nil }
        if let o = outroStart, o <= 0 || o >= duration - 0.05 { outroStart = nil }
        if let i = introEnd, let o = outroStart, o <= i { outroStart = nil }
    }

    /// Takes the hand-edited parts of `old` over a new analysis.
    public func keepingEdits(of old: SongStructure) -> SongStructure {
        var s = self
        if old.editedTempo { s.tempo = old.tempo; s.editedTempo = true }
        if old.editedSections { s.sections = old.sections; s.editedSections = true }
        if old.editedIntroOutro { s.introEnd = old.introEnd; s.outroStart = old.outroStart; s.editedIntroOutro = true }
        if s.outline.isEmpty { s.outline = old.outline }
        return s
    }
}

/// Song structures per song (Application Support/Drumless/structures.json), keyed like the tempo
/// cache (persistent ID or title, artist and length).
public final class SongStructureStore: @unchecked Sendable {
    private let store: JSONFileStore<[String: SongStructure]>
    public init(directory: URL) {
        store = JSONFileStore(url: directory.appendingPathComponent("structures.json"), empty: [:])
    }
    public func get(_ key: String) -> SongStructure? { store.read { $0[key] } }
    public func set(_ key: String, _ s: SongStructure) {
        store.update { d in
            d[key] = s
            if d.count > 3000 {   // keep the file small: drop the oldest
                for k in d.sorted(by: { $0.value.savedAt < $1.value.savedAt }).prefix(d.count - 2500).map(\.key) { d[k] = nil }
            }
        }
    }
    public func remove(_ key: String) { store.update { $0[key] = nil } }
    public func removeAll() { store.reset() }
    public var count: Int { store.read { $0.count } }
}
