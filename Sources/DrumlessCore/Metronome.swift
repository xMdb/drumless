import Foundation

/// Click sounds (synthesised, 44.1 kHz).
public enum ClickSound: String, CaseIterable, Codable, Sendable, Identifiable {
    case classic, woodblock, cowbell, hihat, beep
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .classic: return "Classic"
        case .woodblock: return "Woodblock"
        case .cowbell: return "Cowbell"
        case .hihat: return "Hi-hat tick"
        case .beep: return "Beep"
        }
    }
}

/// Click levels: 0 = bar downbeat, 1 = beat, 2 = subdivision.
public enum ClickSynth {
    public static func samples(_ sound: ClickSound, level: Int, sampleRate: Double = Spec.sampleRate) -> [Float] {
        let sr = sampleRate
        func env(_ n: Int, decay: Double) -> [Double] { (0..<n).map { exp(-Double($0) / (decay * sr)) } }
        var out: [Float]
        let gain: Double = level == 0 ? 1.0 : (level == 1 ? 0.72 : 0.42)
        var rng = SplitMix(seed: UInt64(17 + level * 31 + sound.rawValue.count))
        switch sound {
        case .classic:
            let f = level == 0 ? 1760.0 : (level == 1 ? 1320.0 : 990.0)
            let n = Int(0.035 * sr)
            let e = env(n, decay: 0.007)
            out = (0..<n).map { i in Float(sin(2 * .pi * f * Double(i) / sr) * e[i]) }
        case .woodblock:
            let f1 = level == 0 ? 2200.0 : (level == 1 ? 1800.0 : 1500.0)
            let n = Int(0.05 * sr)
            let e = env(n, decay: 0.009)
            out = (0..<n).map { i in
                let t = Double(i) / sr
                let v = 0.7 * sin(2 * .pi * f1 * t) + 0.3 * sin(2 * .pi * f1 * 1.59 * t) + 0.25 * rng.uniform() * exp(-t / 0.0015)
                return Float(v * e[i])
            }
        case .cowbell:
            let base = level == 0 ? 800.0 : (level == 1 ? 680.0 : 560.0)
            let n = Int(0.12 * sr)
            let e = env(n, decay: 0.035)
            out = (0..<n).map { i in
                let t = Double(i) / sr
                let a = sin(2 * .pi * base * t), b = sin(2 * .pi * base * 1.48 * t)
                let sq = (a > 0 ? 1.0 : -1.0) * 0.35 + (b > 0 ? 1.0 : -1.0) * 0.25
                return Float(sq * e[i] * 0.8)
            }
        case .hihat:
            let n = Int(0.04 * sr)
            let e = env(n, decay: level == 0 ? 0.012 : 0.008)
            var prev = 0.0, prev2 = 0.0
            out = (0..<n).map { i in
                let x = rng.uniform()
                let hp = x - 2 * prev + prev2   // crude high-pass
                prev2 = prev; prev = x
                return Float(hp * 0.45 * e[i])
            }
        case .beep:
            let f = level == 0 ? 1500.0 : (level == 1 ? 1000.0 : 800.0)
            let n = Int(0.05 * sr)
            out = (0..<n).map { i in
                let a = min(1.0, Double(i) / (0.002 * sr)) * min(1.0, Double(n - i) / (0.004 * sr))
                return Float(sin(2 * .pi * f * Double(i) / sr) * a * 0.8)
            }
        }
        // normalise peak, apply level gain, 1 ms fade-in to avoid a DC click
        let peak = out.map { abs($0) }.max() ?? 1
        let g = Float(gain) / max(peak, 1e-6) * 0.9
        let fade = Int(0.0005 * sr)
        for i in 0..<out.count {
            var v = out[i] * g
            if i < fade { v *= Float(i) / Float(fade) }
            out[i] = v
        }
        return out
    }
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) * 2 - 1 }
}

/// What the metronome should play.
public struct MetronomeSettings: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable { case followSong, steady }
    public var mode: Mode = .followSong
    /// Multiplies the detected tempo (0.5 = half time, 2 = double time).
    public var tempoMultiplier: Double = 1
    /// Manual tempo (steady mode). nil = detected tempo × multiplier.
    public var manualBPM: Double? = nil
    public var beatsPerBar: Int = 4
    /// Clicks per beat: 1 = quarters, 2 = eighths, 3 = triplets, 4 = sixteenths.
    public var subdivision: Int = 1
    public var accentDownbeat: Bool = true
    /// Moves every click later (+) or earlier (-), milliseconds.
    public var offsetMs: Double = 0
    /// Moves beat "1" by this many beats.
    public var downbeatShift: Int = 0
    public var sound: ClickSound = .classic
    public init() {}
}

/// An immutable, time-sorted list of click events (seconds of song time).
public final class ClickSchedule: @unchecked Sendable {
    public let times: [Double]
    public let levels: [UInt8]
    public init(times: [Double], levels: [UInt8]) {
        precondition(times.count == levels.count)
        self.times = times
        self.levels = levels
    }
    public static let empty = ClickSchedule(times: [], levels: [])
    public var count: Int { times.count }

    /// First index with time >= t (binary search).
    public func firstIndex(atOrAfter t: Double) -> Int {
        var lo = 0, hi = times.count
        while lo < hi {
            let m = (lo + hi) / 2
            if times[m] < t { lo = m + 1 } else { hi = m }
        }
        return lo
    }

    /// The beats (level 0/1) only.
    public var beatTimes: [Double] { zip(times, levels).filter { $0.1 <= 1 }.map { $0.0 } }
}

public enum MetronomeBuilder {
    /// Effective tempo shown to the user.
    public static func displayBPM(_ a: BeatAnalysis, _ s: MetronomeSettings) -> Double {
        if s.mode == .steady, let m = s.manualBPM { return m }
        return a.bpm * s.tempoMultiplier
    }

    /// Beat times covering 0…duration (before offset), plus the index of beat "1".
    public static func beats(_ a: BeatAnalysis, _ s: MetronomeSettings, duration: Double) -> (times: [Double], downbeat: Int) {
        let N = max(1, s.beatsPerBar)
        if s.mode == .steady || a.beats.count < 4 {
            let p = 60.0 / max(1, displayBPM(a, s))
            // anchor the grid on the analysed downbeat
            let anchor: Double
            if a.beats.count > 0 {
                let di = ((a.downbeatIndex % a.beats.count) + a.beats.count) % a.beats.count
                anchor = a.beats[di]
            } else { anchor = a.gridOrigin }
            let kmin = Int(floor((0 - anchor) / p))
            let kmax = Int(ceil((duration - anchor) / p))
            var t: [Double] = []
            var kFirst: Int? = nil
            for k in kmin...max(kmin, kmax) {
                let x = anchor + Double(k) * p
                if x < -1e-9 || x > duration + 1e-9 { continue }
                if kFirst == nil { kFirst = k }
                t.append(x)
            }
            // grid index k = 0 is a bar line, so list element i (k = kFirst + i) is a downbeat when
            // (i + kFirst) % N == 0  <=>  i ≡ -kFirst (mod N)
            let down = (((-(kFirst ?? 0)) % N) + N) % N
            return (t, ((down + s.downbeatShift) % N + N) % N)
        }
        // follow-the-song: the tracked beats without their jitter (one locked grid for a steady
        // song), extrapolated to the start and end of the track
        let stable = stabilizedBeats(a)
        var b = stable.beats
        var down = stable.downbeat
        func medianInterval(_ xs: ArraySlice<Double>) -> Double {
            var d: [Double] = []
            var prev: Double? = nil
            for x in xs { if let p = prev { d.append(x - p) }; prev = x }
            return BeatTracker.median(d)
        }
        let pHead = max(0.2, medianInterval(b.prefix(9)))
        var head: [Double] = []
        var t = b[0] - pHead
        while t >= -1e-9 { head.append(t); t -= pHead }
        head.reverse()
        down += head.count
        b = head + b
        let pTail = max(0.2, medianInterval(b.suffix(9)))
        t = b[b.count - 1] + pTail
        while t <= duration + 1e-9 { b.append(t); t += pTail }
        // tempo multiplier
        if abs(s.tempoMultiplier - 2) < 1e-9 {
            var d: [Double] = []
            for i in 0..<b.count {
                d.append(b[i])
                if i + 1 < b.count { d.append(0.5 * (b[i] + b[i + 1])) }
            }
            b = d
            down *= 2
        } else if abs(s.tempoMultiplier - 0.5) < 1e-9 {
            let start = ((down % 2) + 2) % 2
            b = stride(from: start, to: b.count, by: 2).map { b[$0] }
            down = (down - start) / 2
        }
        return (b, (((down + s.downbeatShift) % N) + N) % N)
    }

    static func lineFit(_ x: [Double], _ y: [Double]) -> (intercept: Double, slope: Double) {
        let n = Double(x.count)
        guard n >= 2 else { return (y.first ?? 0, 0) }
        let mx = x.reduce(0, +) / n, my = y.reduce(0, +) / n
        var sxx = 0.0, sxy = 0.0
        for i in 0..<x.count { sxx += (x[i] - mx) * (x[i] - mx); sxy += (x[i] - mx) * (y[i] - my) }
        if sxx < 1e-12 { return (my, 0) }
        let s = sxy / sxx
        return (my - s * mx, s)
    }

    /// Follow-the-song beats without tracking jitter. A song that keeps a steady tempo (the
    /// tracked beats never wander more than ~7 % of a beat from one straight grid) gets that locked
    /// grid; a song whose tempo really moves gets a smooth tempo curve through its beats.
    /// Returns the beats and the index of a downbeat in them.
    public static func stabilizedBeats(_ a: BeatAnalysis) -> (beats: [Double], downbeat: Int, locked: Bool) {
        let b = a.beats
        let n = b.count
        let p = a.gridPeriod, t0 = a.gridOrigin
        guard n >= 8, p > 0, p.isFinite else { return (b, a.downbeatIndex, false) }
        let di = ((a.downbeatIndex % n) + n) % n
        var ks: [Int] = [], rs: [Double] = []
        ks.reserveCapacity(n); rs.reserveCapacity(n)
        for t in b {
            let k = Int(((t - t0) / p).rounded())
            ks.append(k); rs.append(t - (t0 + Double(k) * p))
        }
        let inliers = rs.filter { abs($0) < 0.15 * p }.count
        var maxDrift = 0.0
        for i in 0..<n {
            let lo = max(0, i - 8), hi = min(n, i + 9)
            maxDrift = max(maxDrift, abs(BeatTracker.median(Array(rs[lo..<hi]))))
        }
        let monotonic = zip(ks.dropFirst(), ks).allSatisfy { $0 > $1 }
        if Double(inliers) >= 0.7 * Double(n) && maxDrift <= 0.07 * p && monotonic {
            // DJ-style: one constant tempo, rounded to a whole BPM when the measurement allows it
            var gp = p, g0 = t0
            if let e = ConstantGridAnalyzer.estimate(b, minRegionBeats: 16), e.regionBeats * 2 >= n,
               abs(e.period / p - 1) < 0.01 {
                gp = e.period
                g0 = ConstantGridAnalyzer.adjustPhase(origin: e.origin, period: gp, beats: b)
            }
            let kFirst = Int(((b[0] - g0) / gp).rounded()), kLast = Int(((b[n - 1] - g0) / gp).rounded())
            guard kLast > kFirst else { return (b, di, false) }
            let grid = (kFirst...kLast).map { g0 + Double($0) * gp }
            let kd = Int(((b[di] - g0) / gp).rounded())
            return (grid, min(max(0, kd - kFirst), grid.count - 1), true)
        }
        // varying tempo: local straight-line fit through ±8 beats (outliers dropped) at each beat
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let lo = max(0, i - 8), hi = min(n - 1, i + 8)
            var xs = (lo...hi).map(Double.init), ys = (lo...hi).map { b[$0] }
            var fit = MetronomeBuilder.lineFit(xs, ys)
            for _ in 0..<2 {
                let lp = max(0.1, fit.slope)
                var nx: [Double] = [], ny: [Double] = []
                for j in 0..<xs.count where abs(ys[j] - (fit.intercept + fit.slope * xs[j])) < 0.15 * lp {
                    nx.append(xs[j]); ny.append(ys[j])
                }
                if nx.count < 5 { break }
                xs = nx; ys = ny
                fit = MetronomeBuilder.lineFit(xs, ys)
            }
            out[i] = fit.slope > 0 ? fit.intercept + fit.slope * Double(i) : b[i]
        }
        // never let smoothing reorder or bunch beats
        for i in 1..<n where out[i] <= out[i - 1] + 0.1 { out[i] = max(b[i], out[i - 1] + 0.1) }
        return (out, di, false)
    }

    /// Build the click schedule (with subdivisions, accents and offset).
    public static func schedule(_ a: BeatAnalysis, _ s: MetronomeSettings, duration: Double) -> ClickSchedule {
        let (b, down) = beats(a, s, duration: duration)
        if b.isEmpty { return .empty }
        let N = max(1, s.beatsPerBar)
        let sub = max(1, min(8, s.subdivision))
        let off = s.offsetMs / 1000
        var times: [Double] = []
        var levels: [UInt8] = []
        times.reserveCapacity(b.count * sub)
        levels.reserveCapacity(b.count * sub)
        for i in 0..<b.count {
            let pos = ((i - down) % N + N) % N
            let lvl: UInt8 = (pos == 0 && s.accentDownbeat && N > 1) ? 0 : 1
            times.append(b[i] + off); levels.append(lvl)
            if sub > 1 {
                let next = i + 1 < b.count ? b[i + 1] : b[i] + (i > 0 ? b[i] - b[i - 1] : 0.5)
                for j in 1..<sub {
                    times.append(b[i] + (next - b[i]) * Double(j) / Double(sub) + off)
                    levels.append(2)
                }
            }
        }
        return ClickSchedule(times: times, levels: levels)
    }

    /// Count-in clicks ending at `start` (one bar).
    public static func countIn(endingAt start: Double, period: Double, beatsPerBar: Int) -> ClickSchedule {
        let N = max(1, beatsPerBar)
        var t: [Double] = [], l: [UInt8] = []
        for i in 0..<N {
            t.append(start - Double(N - i) * period)
            l.append(i == 0 ? 0 : 1)
        }
        return ClickSchedule(times: t, levels: l)
    }

    /// Local beat period around time t (for count-ins).
    public static func period(near t: Double, in schedule: ClickSchedule) -> Double {
        let beats = schedule.beatTimes
        if beats.count < 2 { return 0.5 }
        var lo = 0, hi = beats.count
        while lo < hi { let m = (lo + hi) / 2; if beats[m] < t { lo = m + 1 } else { hi = m } }
        let i = min(max(lo, 1), beats.count - 1)
        return max(0.15, beats[i] - beats[i - 1])
    }
}

/// Tap tempo: average of the last few intervals; resets after a 2 s pause.
public struct TapTempo {
    private var taps: [Double] = []
    public init() {}
    public mutating func tap(at t: Double) -> Double? {
        if let last = taps.last, t - last > 2.0 { taps.removeAll() }
        taps.append(t)
        if taps.count > 8 { taps.removeFirst(taps.count - 8) }
        guard taps.count >= 3 else { return nil }
        let d = zip(taps.dropFirst(), taps).map { $0 - $1 }
        let m = d.reduce(0, +) / Double(d.count)
        return m > 0 ? 60 / m : nil
    }
}
