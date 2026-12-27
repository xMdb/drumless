import Foundation

/// The count-in for a live song played from its start, from its saved tempo and beat 1: one bar
/// of beats leading into the song's first bar line. The count-in's clicks replace the song's
/// own clicks before that bar line, and when the count-in starts before the stream does, the
/// stream waits (`preroll`).
public enum LiveCountIn {
    public struct Plan: Sendable {
        /// The count-in's beats (stream time, without the click offset).
        public var beats: ClickSchedule
        /// The count-in's clicks (stream time, with the click offset); the spoken count follows them.
        public var clicks: ClickSchedule
        /// The song's own clicks start here (stream time, with the click offset).
        public var songClicksFrom: Double
        /// Seconds the stream waits for the count-in.
        public var preroll: Double
    }

    /// `songStart`: stream time of the song's first audible sample.
    public static func make(songStart s0: Double, grid g: CachedTempo, settings s: MetronomeSettings) -> Plan? {
        guard s.mode == .followSong, g.bpm > 0 else { return nil }
        let N = max(1, s.beatsPerBar), p = g.period
        guard p > 0.15, p < 3 else { return nil }
        // the first bar line at or after the song's first sound
        let bar = Double(N) * p
        let fd = g.firstDownbeat
        let downbeat = s0 + fd - ((fd + 0.03) / bar).rounded(.down) * bar
        let off = s.offsetMs / 1000
        var bt: [Double] = [], bl: [UInt8] = [], ct: [Double] = []
        for i in 0..<N {
            let t = downbeat - Double(N - i) * p
            let level: UInt8 = i == 0 && s.accentDownbeat && N > 1 ? 0 : 1
            bt.append(t); bl.append(level); ct.append(t + off)
        }
        let first = min(bt[0], bt[0] + off)
        return Plan(beats: ClickSchedule(times: bt, levels: bl), clicks: ClickSchedule(times: ct, levels: bl),
                    songClicksFrom: downbeat + off - 0.25 * p, preroll: max(0, -first + CueFitting.maxLead + 0.05))   // room for the first word's lead
    }

    /// The count-in's clicks followed by the song's clicks from its first bar line.
    public static func merged(_ plan: Plan?, _ song: ClickSchedule) -> ClickSchedule {
        guard let plan = plan else { return song }
        let i = song.firstIndex(atOrAfter: plan.songClicksFrom)
        let b = ClickSchedule(times: Array(song.times[i...]), levels: Array(song.levels[i...]))
        return merged(plan.clicks, b)
    }

    /// Two schedules as one, in time order.
    public static func merged(_ a: ClickSchedule, _ b: ClickSchedule) -> ClickSchedule {
        if a.count == 0 { return b }
        if b.count == 0 { return a }
        var t: [Double] = [], l: [UInt8] = []
        t.reserveCapacity(a.count + b.count); l.reserveCapacity(a.count + b.count)
        var i = 0, j = 0
        while i < a.count || j < b.count {
            if j >= b.count || (i < a.count && a.times[i] <= b.times[j]) { t.append(a.times[i]); l.append(a.levels[i]); i += 1 }
            else { t.append(b.times[j]); l.append(b.levels[j]); j += 1 }
        }
        return ClickSchedule(times: t, levels: l)
    }
}
