import Foundation

/// Places the spoken cues on the click's beats, the way a guide track does. The coming section's
/// name starts on beat 1 of the bar before it and has beats 1 and 2 to itself; the count then
/// picks up on the click's own beat numbers:
///
///     voice:  Chorus  ·  three  four
///     click:  1       2  3      4
///
/// "Tempo change" comes before a tempo change the same way, and the count-in is counted. No word
/// ever starts while another is still sounding (`withoutOverlaps`). The result is a schedule
/// whose levels are `CueWord` numbers and whose times are where each word's sample starts.
public enum CueBuilder {
    /// Spoken lengths (seconds, from where the word is heard) used until the voice is measured.
    public static func defaultLength(_ w: CueWord) -> Double {
        switch w {
        case .one, .two, .three, .four, .five, .six, .eight, .nine, .ten, .twelve: return 0.28
        case .seven, .eleven: return 0.38
        case .preChorus, .instrumental, .tempoChange: return 0.75
        default: return 0.45
        }
    }

    /// Beats a section name has to itself before the count picks up.
    public static let nameBeats = 2

    /// The measured word timings (index = `CueWord.rawValue`). Missing entries use defaults.
    public struct Timing: Sendable {
        /// Seconds each word lasts after it is heard.
        public var lengths: [Double]
        /// Seconds from the start of each word's sample to where it is heard.
        public var leads: [Double]
        public init(lengths: [Double] = [], leads: [Double] = []) { self.lengths = lengths; self.leads = leads }

        public func length(_ w: CueWord) -> Double {
            w.rawValue < lengths.count && lengths[w.rawValue] > 0 ? lengths[w.rawValue] : CueBuilder.defaultLength(w)
        }
        public func lead(_ w: CueWord) -> Double { w.rawValue < leads.count ? max(0, leads[w.rawValue]) : 0 }
    }

    /// - grid: the click's beats with their bar positions (song time, without the click offset).
    /// - hold: stretches where the click waits (intro, outro); their cues are dropped except in
    ///   the last bar before a hold ends (the count into the band).
    /// - loop: an active loop; the cue before its end names the section it goes back to.
    public static func cues(grid g: BeatGrid, sections: [SongSection], tempo: [TempoSegment], settings s: CueSettings,
                            timing: Timing = Timing(), hold: [Range<Double>] = [], loop: Range<Double>? = nil) -> ClickSchedule {
        guard s.enabled, g.count > 1 else { return .empty }
        let bars = g.times.indices.filter { g.barPositions[$0] == 0 }
        guard !bars.isEmpty else { return .empty }
        var events: [(time: Double, word: CueWord)] = []

        /// The beat index of the bar line nearest t (within half a bar), if any.
        func barIndex(near t: Double) -> Int? {
            var best: Int? = nil
            for i in bars where best == nil || abs(g.times[i] - t) < abs(g.times[best!] - t) { best = i }
            guard let b = best else { return nil }
            let bar = Double(g.meters[b]) * (b + 1 < g.count ? g.times[b + 1] - g.times[b] : 0.5)
            return abs(g.times[b] - t) <= 0.5 * bar ? b : nil
        }
        /// Speak `word` on the bar line `leadBars` bars before beat index `target`, then count on
        /// the click's beat numbers up to `target`, leaving the name its first two beats.
        func announce(_ word: CueWord, before target: Int) {
            guard let k = bars.firstIndex(of: target), k - s.leadBars >= 0 else { return }
            let first = bars[k - s.leadBars]
            let secondBar = k - s.leadBars + 1 < bars.count ? bars[k - s.leadBars + 1] : target
            events.append((g.times[first], word))
            guard s.countAfterName else { return }
            for i in first..<target {
                let pos = g.barPositions[i]
                guard pos >= 0 else { continue }
                if i < secondBar && pos < nameBeats { continue }   // the name's own beats
                if let c = CueWord.count(pos + 1) { events.append((g.times[i], c)) }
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
        if let lp = loop, let endBar = barIndex(near: lp.upperBound), let sec = sections.last(where: { $0.start <= lp.lowerBound + 0.25 }),
           let k = bars.firstIndex(of: endBar), k - s.leadBars >= 0 {
            let from = g.times[bars[k - s.leadBars]]
            events.removeAll { $0.time >= from - 1e-6 && $0.time < lp.upperBound }
            announce(sec.kind.cue, before: endBar)
        }
        // the click waits through holds: their cues go, except the count into the band
        if !hold.isEmpty {
            events.removeAll { e in
                hold.contains { r in
                    guard r.contains(e.time) else { return false }
                    guard let b = barIndex(near: r.upperBound), let k = bars.firstIndex(of: b), k >= 1 else { return true }
                    return e.time < g.times[bars[k - 1]] - 1e-6
                }
            }
        }
        return schedule(withoutOverlaps(events, timing), timing)
    }

    /// Spoken count for a count-in: "One, two, three, four" on its beats, numbered by their
    /// place in the bar (beat 1 first), each heard exactly on its beat.
    public static func countIn(_ beats: ClickSchedule, settings s: CueSettings, timing: Timing = Timing()) -> ClickSchedule {
        guard s.enabled, s.countIn, beats.count > 0 else { return .empty }
        var events: [(time: Double, word: CueWord)] = []
        for (i, t) in beats.times.enumerated() {
            guard let w = CueWord.count(i + 1) else { break }
            events.append((t, w))
        }
        return schedule(withoutOverlaps(events, timing), timing)
    }

    /// Two cue schedules as one (a count-in and the song's cues), still without overlaps.
    public static func merged(_ a: ClickSchedule, _ b: ClickSchedule, timing: Timing = Timing()) -> ClickSchedule {
        if a.count == 0 { return b }
        if b.count == 0 { return a }
        // back to heard times, merge, drop overlaps, then place the samples again
        let heard = (zip(a.times, a.levels).map { $0 } + zip(b.times, b.levels).map { $0 })
            .compactMap { t, l in CueWord(rawValue: Int(l)).map { (time: t + timing.lead($0), word: $0) } }
        return schedule(withoutOverlaps(heard, timing), timing)
    }

    /// Words in time order, each starting only once the one before has ended. A section name
    /// wins over a count it would clash with; otherwise the earlier word stays.
    public static func withoutOverlaps(_ events: [(time: Double, word: CueWord)], _ timing: Timing) -> [(time: Double, word: CueWord)] {
        let sorted = events.sorted { $0.time < $1.time || ($0.time == $1.time && !isCount($0.word) && isCount($1.word)) }
        var out: [(time: Double, word: CueWord)] = []
        let gap = 0.005
        for e in sorted {
            // where this word's sample starts, and where the last kept one stops sounding
            let start = e.time - timing.lead(e.word)
            while let last = out.last, start < last.time + timing.length(last.word) + gap {
                if !isCount(e.word) && isCount(last.word) {
                    out.removeLast()          // a name pushes out the count before it
                } else {
                    break
                }
            }
            if let last = out.last, start < last.time + timing.length(last.word) + gap { continue }
            out.append(e)
        }
        return out
    }

    public static func isCount(_ w: CueWord) -> Bool { w.rawValue <= CueWord.twelve.rawValue }

    /// Heard times to sample start times.
    static func schedule(_ events: [(time: Double, word: CueWord)], _ timing: Timing) -> ClickSchedule {
        ClickSchedule(times: events.map { $0.time - timing.lead($0.word) }, levels: events.map { UInt8($0.word.rawValue) })
    }
}

extension ClickSchedule {
    /// The same events `dt` seconds later.
    public func shifted(by dt: Double) -> ClickSchedule {
        dt == 0 ? self : ClickSchedule(times: times.map { $0 + dt }, levels: levels)
    }
}

extension CueBuilder {
    /// The next section name or "tempo change" in `cues` from `now` on (one still being spoken
    /// counts), and how many bar lines come before it is said (0: in this bar). `barLines` are
    /// without the click offset, `cues` with it.
    public static func nextCallout(in cues: ClickSchedule, timing: Timing, barLines: [Double], offset: Double,
                                   now: Double) -> (word: CueWord, bars: Int)? {
        var i = cues.firstIndex(atOrAfter: now - 1 - CueFitting.maxLead)
        while i < cues.count {
            defer { i += 1 }
            guard let w = CueWord(rawValue: Int(cues.levels[i])), !isCount(w) else { continue }
            let heard = cues.times[i] + timing.lead(w)
            guard heard >= now - 0.5 else { continue }
            let at = heard - offset
            let bars = firstIndex(barLines, atOrAfter: at + 0.02) - firstIndex(barLines, atOrAfter: now + 0.02)
            return (w, max(0, bars))
        }
        return nil
    }

    /// First index in a sorted array with a value >= t.
    static func firstIndex(_ a: [Double], atOrAfter t: Double) -> Int {
        var lo = 0, hi = a.count
        while lo < hi { let m = (lo + hi) / 2; if a[m] < t { lo = m + 1 } else { hi = m } }
        return lo
    }
}
