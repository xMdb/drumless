import Foundation

/// Places the spoken cues on the beat grid, the way a guide track does: the coming section's
/// name on beat 1 of the bar before it, then the rest of that bar counted ("Chorus, two, three,
/// four"). A name too long for one beat skips the counts it would talk over ("Pre-chorus, three,
/// four" at a fast tempo). "Tempo change" comes before a tempo change, and the count-in is
/// counted. The result is a schedule whose levels are `CueWord` numbers.
public enum CueBuilder {
    /// Default spoken lengths (seconds) when the voice hasn't been measured: names take longer
    /// than numbers.
    public static func defaultLength(_ w: CueWord) -> Double {
        switch w {
        case .one, .two, .three, .four, .five, .six, .eight, .nine, .ten, .twelve: return 0.28
        case .seven, .eleven: return 0.38
        case .preChorus, .instrumental, .tempoChange: return 0.75
        default: return 0.45
        }
    }

    /// - grid: beats with their bar positions (song time).
    /// - hold: stretches where the click waits (intro, outro); their cues are dropped except in
    ///   the last bar before a hold ends (the count into the band).
    /// - loop: an active loop; the cue before its end names the section it goes back to.
    /// - lengths: how long each word lasts after it is heard (index = `CueWord.rawValue`).
    /// - leads: seconds from the start of each word's sample to where it is heard. The sample
    ///   starts that much before its beat, so the word is heard on the beat.
    public static func cues(grid g: BeatGrid, sections: [SongSection], tempo: [TempoSegment], settings s: CueSettings,
                            lengths: [Double] = [], leads: [Double] = [], hold: [Range<Double>] = [], loop: Range<Double>? = nil) -> ClickSchedule {
        guard s.enabled, g.count > 1 else { return .empty }
        func len(_ w: CueWord) -> Double { w.rawValue < lengths.count && lengths[w.rawValue] > 0 ? lengths[w.rawValue] : defaultLength(w) }
        let bars = g.times.indices.filter { g.barPositions[$0] == 0 }
        guard !bars.isEmpty else { return .empty }
        var events: [(Double, CueWord)] = []
        /// The beat index of the bar line nearest t (within half a bar), if any.
        func barIndex(near t: Double) -> Int? {
            var best: Int? = nil
            for i in bars where best == nil || abs(g.times[i] - t) < abs(g.times[best!] - t) { best = i }
            guard let b = best else { return nil }
            let bar = Double(g.meters[b]) * (b + 1 < g.count ? g.times[b + 1] - g.times[b] : 0.5)
            return abs(g.times[b] - t) <= 0.5 * bar ? b : nil
        }
        /// Speak `word` on the bar line `lead` bars before beat index `target`, then count the
        /// last of those bars (the beats after the word has ended).
        func announce(_ word: CueWord, before target: Int) {
            guard let k = bars.firstIndex(of: target), k - s.leadBars >= 0 else { return }
            let first = bars[k - s.leadBars]
            let lastBar = bars[k - 1]
            let t0 = g.times[first]
            events.append((t0, word))
            guard s.countAfterName else { return }
            let free = t0 + len(word) + 0.04
            for i in lastBar..<target where g.times[i] >= free {
                if let c = CueWord.count(g.barPositions[i] + 1) { events.append((g.times[i], c)) }
            }
        }
        var announced = Set<Int>()
        if s.sections {
            for sec in sections where sec.start > (g.times.first ?? 0) + 0.25 {
                guard let b = barIndex(near: sec.start) else { continue }
                announce(sec.kind.cue, before: b); announced.insert(b)
            }
        }
        if s.tempoChanges {
            for seg in tempo.dropFirst() where seg.bpm != nil {
                guard let b = barIndex(near: seg.start), !announced.contains(b) else { continue }
                announce(.tempoChange, before: b); announced.insert(b)
            }
        }
        // a loop: the bar before its end names where it goes back to
        if let lp = loop, let endBar = barIndex(near: lp.upperBound), let sec = sections.last(where: { $0.start <= lp.lowerBound + 0.25 }) {
            if let k = bars.firstIndex(of: endBar), k - s.leadBars >= 0 {
                let from = g.times[bars[k - s.leadBars]]
                events.removeAll { $0.0 >= from - 1e-6 && $0.0 < lp.upperBound }
                announce(sec.kind.cue, before: endBar)
            }
        }
        // the click waits through holds: their cues go, except the count into the band
        if !hold.isEmpty {
            events.removeAll { e in
                hold.contains { r in
                    guard r.contains(e.0) else { return false }
                    guard let b = barIndex(near: r.upperBound), let k = bars.firstIndex(of: b), k >= 1 else { return true }
                    return e.0 < g.times[bars[k - 1]] - 1e-6
                }
            }
        }
        events.sort { $0.0 < $1.0 }
        // two words never start at once (a section cue wins over a count on the same beat)
        var out: [(Double, CueWord)] = []
        for e in events {
            if let l = out.last, abs(l.0 - e.0) < 1e-6 {
                if l.1.rawValue <= CueWord.twelve.rawValue { out[out.count - 1] = e }
                continue
            }
            out.append(e)
        }
        return ClickSchedule(times: out.map { $0.0 - lead($0.1, leads) }, levels: out.map { UInt8($0.1.rawValue) })
    }

    static func lead(_ w: CueWord, _ leads: [Double]) -> Double {
        w.rawValue < leads.count ? max(0, leads[w.rawValue]) : 0
    }

    /// Spoken count for a count-in: "One, two, three, four" on its beats, numbered by their
    /// place in the bar (beat 1 first), each heard exactly on its beat.
    public static func countIn(_ beats: ClickSchedule, settings s: CueSettings, leads: [Double] = []) -> ClickSchedule {
        guard s.enabled, s.countIn, beats.count > 0 else { return .empty }
        var t: [Double] = [], l: [UInt8] = []
        for (i, x) in beats.times.enumerated() {
            guard let w = CueWord.count(i + 1) else { break }
            t.append(x - lead(w, leads)); l.append(UInt8(w.rawValue))
        }
        return ClickSchedule(times: t, levels: l)
    }
}
