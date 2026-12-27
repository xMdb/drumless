import Foundation

/// Beats with their place in the bar.
public struct BeatGrid: Equatable, Sendable {
    public var times: [Double] = []
    /// 0 = beat 1; -1 = place unknown (no accent).
    public var barPositions: [Int] = []
    /// Beats per bar at each beat.
    public var meters: [Int] = []
    public init() {}
    public var count: Int { times.count }
    public mutating func append(_ t: Double, _ pos: Int, _ n: Int) { times.append(t); barPositions.append(pos); meters.append(n) }
}

public enum TempoMapGrid {
    /// The beats of a tempo map between `from` and `to` (song seconds). `multiplier` 2 doubles every
    /// segment's tempo, 0.5 halves it; bar lines stay bar lines. Free-time segments have no beats.
    public static func beats(_ map: [TempoSegment], from: Double = 0, to: Double, multiplier: Double = 1) -> BeatGrid {
        var g = BeatGrid()
        guard !map.isEmpty else { return g }
        for (i, seg) in map.enumerated() {
            guard let p0 = seg.period, p0 > 0.05 else { continue }
            let p = p0 / max(0.25, multiplier)
            let segEnd = i + 1 < map.count ? map[i + 1].start : to
            let a = max(seg.start, from), b = min(segEnd, to)
            if b <= a { continue }
            let N = max(1, seg.beatsPerBar)
            // beat k of this segment is at barLine + k*p; the segment starts with the first beat at
            // or just before its start (a beat a hair early still belongs to it)
            var k = Int(ceil((a - seg.barLine) / p - 0.02))
            while true {
                let t = seg.barLine + Double(k) * p
                if t >= b - 0.02 * p { break }
                if t >= a - 0.02 * p {
                    // in half time a bar of N beats holds N half-time beats from the bar line
                    g.append(t, ((k % N) + N) % N, N)
                }
                k += 1
            }
        }
        return g
    }

    /// The tracked beats of an analysis as a grid (one meter, beat 1 at `downbeatIndex`).
    public static func grid(beats: [Double], downbeat: Int, beatsPerBar: Int) -> BeatGrid {
        var g = BeatGrid()
        let N = max(1, beatsPerBar)
        for (i, t) in beats.enumerated() { g.append(t, ((i - downbeat) % N + N) % N, N) }
        return g
    }
}

extension MetronomeBuilder {
    /// Click schedule from beats that know their place in the bar (a tempo map, or follow-the-song
    /// beats). `hold` ranges get no clicks (an intro or outro the click waits through); the bar
    /// before the end of a held range keeps its clicks, as a count-in.
    public static func schedule(grid g: BeatGrid, _ s: MetronomeSettings, hold: [Range<Double>] = []) -> ClickSchedule {
        guard g.count > 0 else { return .empty }
        let sub = max(1, min(8, s.subdivision))
        let off = s.offsetMs / 1000
        var times: [Double] = [], levels: [UInt8] = []
        times.reserveCapacity(g.count * sub); levels.reserveCapacity(g.count * sub)
        // the count-in before each held range ends: the last bar before it
        var countIns: [Range<Double>] = []
        for r in hold where r.upperBound < (g.times.last ?? 0) {
            if let i = g.times.firstIndex(where: { $0 >= r.upperBound - 1e-6 }) {
                let N = g.meters[i]
                let j = max(0, i - N)
                countIns.append(g.times[j]..<r.upperBound)
            }
        }
        func held(_ t: Double) -> Bool {
            hold.contains { $0.contains(t) } && !countIns.contains { $0.contains(t) }
        }
        for i in 0..<g.count {
            let t = g.times[i]
            let N = g.meters[i]
            let pos = g.barPositions[i] < 0 ? -1 : (((g.barPositions[i] - s.downbeatShift) % N) + N) % N
            if !held(t) {
                times.append(t + off)
                levels.append((pos == 0 && s.accentDownbeat && N > 1) ? 0 : 1)
            }
            if sub > 1 {
                let next = i + 1 < g.count ? g.times[i + 1] : t + (i > 0 ? t - g.times[i - 1] : 0.5)
                // no subdivisions across a jump between tempo segments
                if next - t > 1.6 * (i > 0 ? t - g.times[i - 1] : next - t) && i > 0 { continue }
                for j in 1..<sub {
                    let x = t + (next - t) * Double(j) / Double(sub)
                    if held(x) { continue }
                    times.append(x + off); levels.append(2)
                }
            }
        }
        return ClickSchedule(times: times, levels: levels)
    }
}
