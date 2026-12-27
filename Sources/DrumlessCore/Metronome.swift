import Foundation

/// Click sounds: synthesised from scratch at 44.1 kHz (no samples), plus your own samples.
public enum ClickSound: String, CaseIterable, Codable, Sendable, Identifiable {
    case classic, woodblock, cowbell, hihat, beep
    case digital, tick, sticks, rim, clave, marimba, pong, blip, kickHat, shaker, tambourine, bell, resonant, mechanical, snap
    /// Your own accent / beat samples (Settings › Metronome).
    case custom
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .classic: return "Classic"
        case .woodblock: return "Woodblock"
        case .cowbell: return "Cowbell"
        case .hihat: return "Hi-hat tick"
        case .beep: return "Beep"
        case .digital: return "Digital click"
        case .tick: return "Tick"
        case .sticks: return "Sticks"
        case .rim: return "Rimshot"
        case .clave: return "Clave"
        case .marimba: return "Marimba"
        case .pong: return "Pong"
        case .blip: return "Synth blip"
        case .kickHat: return "Kick & hat"
        case .shaker: return "Shaker"
        case .tambourine: return "Tambourine"
        case .bell: return "Bell"
        case .resonant: return "Resonant click"
        case .mechanical: return "Mechanical metronome"
        case .snap: return "Finger snap"
        case .custom: return "Custom samples…"
        }
    }
    /// The synthesised sounds (everything but `.custom`).
    public static var synthesized: [ClickSound] { allCases.filter { $0 != .custom } }
}

/// Click levels: 0 = bar downbeat, 1 = beat, 2 = subdivision.
public enum ClickSynth {
    public static func samples(_ sound: ClickSound, level: Int, sampleRate: Double = Spec.sampleRate) -> [Float] {
        let sr = sampleRate
        func env(_ n: Int, decay: Double) -> [Double] { (0..<n).map { exp(-Double($0) / (decay * sr)) } }
        var out: [Float]
        let gain: Double = level == 0 ? 1.0 : (level == 1 ? 0.72 : 0.42)
        var rng = SplitMix(seed: UInt64(17 + level * 31 + sound.rawValue.count * 7 + Int(sound.rawValue.unicodeScalars.first!.value)))
        /// pitch for this level: accent highest, subdivision lowest
        func pick(_ a: Double, _ b: Double, _ c: Double) -> Double { level == 0 ? a : (level == 1 ? b : c) }
        /// two-pole resonator (band-pass) run over an excitation
        func resonate(_ x: [Double], freq: Double, decay: Double) -> [Double] {
            let r = exp(-1 / (decay * sr)), w = 2 * Double.pi * freq / sr
            let a1 = 2 * r * cos(w), a2 = -r * r
            var y1 = 0.0, y2 = 0.0
            return x.map { v in let y = v + a1 * y1 + a2 * y2; y2 = y1; y1 = y; return y }
        }
        func impulse(_ n: Int) -> [Double] { var x = [Double](repeating: 0, count: n); if n > 0 { x[0] = 1 }; return x }
        func noiseBurst(_ n: Int, length: Double) -> [Double] {
            let m = Int(length * sr)
            return (0..<n).map { i in i < m ? rng.uniform() * exp(-Double(i) / (0.3 * length * sr)) : 0 }
        }
        func highpass(_ x: [Double], _ f: Double) -> [Double] {
            let a = exp(-2 * Double.pi * f / sr)
            var prevX = 0.0, prevY = 0.0
            return x.map { v in let y = a * (prevY + v - prevX); prevX = v; prevY = y; return y }
        }
        func lowpass(_ x: [Double], _ f: Double) -> [Double] {
            let a = exp(-2 * Double.pi * f / sr)
            var y = 0.0
            return x.map { v in y = (1 - a) * v + a * y; return y }
        }
        func add(_ a: [Double], _ b: [Double], _ gb: Double = 1) -> [Double] { zip(a, b).map { $0 + gb * $1 } }
        switch sound {
        case .classic:
            let f = pick(1760, 1320, 990)
            let n = Int(0.035 * sr)
            let e = env(n, decay: 0.007)
            out = (0..<n).map { i in Float(sin(2 * .pi * f * Double(i) / sr) * e[i]) }
        case .woodblock:
            let f1 = pick(2200, 1800, 1500)
            let n = Int(0.05 * sr)
            let e = env(n, decay: 0.009)
            out = (0..<n).map { i in
                let t = Double(i) / sr
                let v = 0.7 * sin(2 * .pi * f1 * t) + 0.3 * sin(2 * .pi * f1 * 1.59 * t) + 0.25 * rng.uniform() * exp(-t / 0.0015)
                return Float(v * e[i])
            }
        case .cowbell:
            let base = pick(800, 680, 560)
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
            let f = pick(1500, 1000, 800)
            let n = Int(0.05 * sr)
            out = (0..<n).map { i in
                let a = min(1.0, Double(i) / (0.002 * sr)) * min(1.0, Double(n - i) / (0.004 * sr))
                return Float(sin(2 * .pi * f * Double(i) / sr) * a * 0.8)
            }
        case .digital:
            // a short, bright click: an impulse through two tight high resonances
            let n = Int(0.02 * sr)
            let x = impulse(n)
            let f = pick(1.2, 1.0, 0.85)
            out = add(resonate(x, freq: 3500 * f, decay: 0.0022), resonate(x, freq: 6600 * f, decay: 0.0015), 0.7).map { Float($0) }
        case .tick:
            let n = Int(0.012 * sr)
            let x = highpass(noiseBurst(n, length: 0.0015), 6000)
            out = resonate(x, freq: pick(10_000, 8_200, 7_000), decay: 0.0012).map { Float($0) }
        case .sticks:
            // two sticks hitting: a noise crack plus the wood's body modes
            let n = Int(0.045 * sr)
            let x = add(impulse(n), noiseBurst(n, length: 0.0012), 0.6)
            let f = pick(1.15, 1.0, 0.9)
            out = add(add(resonate(x, freq: 1900 * f, decay: 0.010), resonate(x, freq: 4650 * f, decay: 0.006), 0.8),
                      highpass(noiseBurst(n, length: 0.002), 3000), 0.3).map { Float($0) }
        case .rim:
            let n = Int(0.06 * sr)
            let x = add(impulse(n), noiseBurst(n, length: 0.003), 0.8)
            let f = pick(1.12, 1.0, 0.9)
            out = add(add(resonate(x, freq: 1350 * f, decay: 0.016), resonate(x, freq: 3300 * f, decay: 0.009), 0.9),
                      resonate(x, freq: 520 * f, decay: 0.02), 0.4).map { Float($0) }
        case .clave:
            let n = Int(0.08 * sr)
            out = resonate(impulse(n), freq: pick(3000, 2500, 2150), decay: 0.022).map { Float($0) }
        case .marimba:
            let f = pick(880, 660, 550)
            let n = Int(0.18 * sr)
            out = (0..<n).map { i in
                let t = Double(i) / sr
                let v = sin(2 * .pi * f * t) * exp(-t / 0.06) + 0.35 * sin(2 * .pi * 3.93 * f * t) * exp(-t / 0.012)
                return Float(v * min(1, Double(i) / (0.0008 * sr)))
            }
        case .pong:
            let f = pick(1100, 880, 700)
            let n = Int(0.09 * sr)
            var ph = 0.0
            out = (0..<n).map { i in
                let t = Double(i) / sr
                ph += 2 * .pi * f * (1 + 0.6 * exp(-t / 0.006)) / sr
                return Float(sin(ph) * exp(-t / 0.035))
            }
        case .blip:
            let f = pick(1250, 940, 720)
            let n = Int(0.035 * sr)
            let sq = (0..<n).map { i -> Double in
                let t = Double(i) / sr
                return (sin(2 * .pi * f * t) >= 0 ? 1 : -1) * exp(-t / 0.012)
            }
            out = lowpass(lowpass(sq, 4500), 4500).map { Float($0) }
        case .kickHat:
            if level == 0 {
                // drum-machine kick on the downbeat
                let n = Int(0.22 * sr)
                var ph = 0.0
                out = (0..<n).map { i in
                    let t = Double(i) / sr
                    ph += 2 * .pi * (48 + 110 * exp(-t / 0.03)) / sr
                    return Float(sin(ph) * exp(-t / 0.09) + 0.3 * rng.uniform() * exp(-t / 0.0015))
                }
            } else {
                let n = Int(0.05 * sr)
                let x = highpass(highpass(noiseBurst(n, length: level == 1 ? 0.04 : 0.025), 7000), 7000)
                out = x.map { Float($0) }
            }
        case .shaker:
            let n = Int(0.07 * sr)
            let raw = (0..<n).map { i -> Double in
                let t = Double(i) / sr
                return rng.uniform() * min(1, t / 0.006) * exp(-t / 0.022)
            }
            out = lowpass(highpass(raw, 4500), 11_000).map { Float($0) }
        case .tambourine:
            let n = Int(0.14 * sr)
            let x = (0..<n).map { i -> Double in rng.uniform() * exp(-Double(i) / (0.03 * sr)) }
            var y = highpass(x, 6000)
            for jf in [5200.0, 6900, 8300, 9700] { y = add(y, resonate(x, freq: jf * pick(1.08, 1, 0.95), decay: 0.05), 0.08) }
            out = y.map { Float($0) }
        case .bell:
            let f = pick(1320, 1100, 880)
            let n = Int(0.35 * sr)
            out = (0..<n).map { i in
                let t = Double(i) / sr
                let v = sin(2 * .pi * f * t) * exp(-t / 0.16) + 0.5 * sin(2 * .pi * 2.76 * f * t) * exp(-t / 0.07)
                    + 0.25 * sin(2 * .pi * 5.40 * f * t) * exp(-t / 0.03)
                return Float(v * min(1, Double(i) / (0.0005 * sr)))
            }
        case .resonant:
            // an impulse into a tuned, high-Q resonator: a soft, pitched "tock" that cuts through
            let n = Int(0.07 * sr)
            let x = impulse(n)
            let f = pick(2093, 1568, 1319)
            out = add(resonate(x, freq: f, decay: 0.018), resonate(x, freq: f / 2, decay: 0.012), 0.35).map { Float($0) }
        case .mechanical:
            // the escapement's double tick on a wooden case; the downbeat rings its bell
            let n = Int((level == 0 ? 0.16 : 0.05) * sr)
            var x = impulse(n)
            let d = Int(0.006 * sr)
            if d < n { x[d] = 0.55 }
            var y = add(resonate(x, freq: 1150, decay: 0.008), resonate(x, freq: 3100, decay: 0.004), 0.5)
            y = add(y, highpass(noiseBurst(n, length: 0.001), 2000), 0.4)
            if level == 0 {
                let ding = (0..<n).map { i -> Double in let t = Double(i) / sr; return sin(2 * .pi * 2450 * t) * exp(-t / 0.06) }
                y = add(y, ding, 0.02)
            }
            out = y.map { Float($0) }
        case .snap:
            let n = Int(0.05 * sr)
            let x = noiseBurst(n, length: 0.004)
            out = add(resonate(x, freq: pick(2600, 2200, 1900), decay: 0.006), resonate(x, freq: 1200, decay: 0.01), 0.4).map { Float($0) }
        case .custom:
            return samples(.classic, level: level, sampleRate: sampleRate)   // the app swaps in your samples
        }
        // normalise peak, apply level gain, 0.5 ms fade-in and 2 ms fade-out to avoid clicks
        let peak = out.map { abs($0) }.max() ?? 1
        let g = Float(gain) / max(peak, 1e-6) * 0.9
        let fade = Int(0.0005 * sr), tail = min(out.count, Int(0.002 * sr))
        for i in 0..<out.count {
            var v = out[i] * g
            if i < fade { v *= Float(i) / Float(fade) }
            if i >= out.count - tail { v *= Float(out.count - i) / Float(tail) }
            out[i] = v
        }
        return out
    }

    /// A user sample prepared as a click: mono, at most 1.5 s, peak-normalised for its level.
    public static func prepareSample(_ mono: [Float], level: Int, sampleRate: Double = Spec.sampleRate) -> [Float] {
        var x = Array(mono.prefix(Int(1.5 * sampleRate)))
        // skip leading silence so the click lands on the beat
        if let first = x.firstIndex(where: { abs($0) > 0.01 }) { x.removeFirst(max(0, first - Int(0.0005 * sampleRate))) }
        let peak = x.map { abs($0) }.max() ?? 0
        guard peak > 1e-6 else { return samples(.classic, level: level, sampleRate: sampleRate) }
        let gain = Float(level == 0 ? 1.0 : (level == 1 ? 0.72 : 0.42)) * 0.9 / peak
        let tail = min(x.count, Int(0.005 * sampleRate))
        for i in 0..<x.count {
            var v = x[i] * gain
            if i >= x.count - tail { v *= Float(x.count - i) / Float(tail) }
            x[i] = v
        }
        return x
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
    /// A beat the steady grid must go through, and its place in the bar (0 = "1"). Set when the
    /// tempo is tapped or typed during playback, so the click carries on from the beat being heard
    /// and the count doesn't restart.
    public struct SteadyAnchor: Equatable, Sendable {
        public var time: Double
        /// Place in the bar as heard (with the downbeat shift that was set at the time).
        public var barPosition: Int
        public var shiftAtAnchor: Int
        public init(time: Double, barPosition: Int, shiftAtAnchor: Int = 0) {
            self.time = time; self.barPosition = barPosition; self.shiftAtAnchor = shiftAtAnchor
        }
    }

    /// The beat at or after `t` in a schedule built from these beats, with its bar position.
    public static func anchor(after t: Double, beats b: [Double], downbeat d: Int, beatsPerBar: Int, shift: Int) -> SteadyAnchor? {
        let N = max(1, beatsPerBar)
        guard let i = b.firstIndex(where: { $0 >= t }) else { return nil }
        return SteadyAnchor(time: b[i], barPosition: ((i - d) % N + N) % N, shiftAtAnchor: shift)
    }

    public static func beats(_ a: BeatAnalysis, _ s: MetronomeSettings, duration: Double,
                             steadyAnchor: SteadyAnchor? = nil) -> (times: [Double], downbeat: Int) {
        let N = max(1, s.beatsPerBar)
        if s.mode == .steady || a.beats.count < 4 {
            let p = 60.0 / max(1, displayBPM(a, s))
            if let sa = steadyAnchor, s.mode == .steady {
                // a straight grid through the anchor beat; the anchor keeps its place in the bar
                let kmin = Int(floor((0 - sa.time) / p)), kmax = Int(ceil((duration - sa.time) / p))
                var t: [Double] = []
                var anchorIndex = 0
                for k in kmin...max(kmin, kmax) {
                    let x = sa.time + Double(k) * p
                    if x < -1e-9 || x > duration + 1e-9 { continue }
                    if k == 0 { anchorIndex = t.count }
                    t.append(x)
                }
                // the anchor keeps the bar position it had; a later "Shift 1" still moves beat 1
                let down = anchorIndex - sa.barPosition - sa.shiftAtAnchor + s.downbeatShift
                return (t, (down % N + N) % N)
            }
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
    public static func schedule(_ a: BeatAnalysis, _ s: MetronomeSettings, duration: Double,
                                steadyAnchor: SteadyAnchor? = nil) -> ClickSchedule {
        let (b, down) = beats(a, s, duration: duration, steadyAnchor: steadyAnchor)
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
/// Tap tempo. Taps are timestamped by the input event (not when the app gets round to handling
/// it), and the tempo is the median of the recent intervals, so one late or doubled tap can't
/// throw it off. A pause of more than 2 s, or a tap far off the running tempo, starts over.
public struct TapTempo {
    private var taps: [Double] = []
    public init() {}
    public var count: Int { taps.count }
    public mutating func reset() { taps.removeAll() }
    public mutating func tap(at t: Double) -> Double? {
        if let last = taps.last {
            let d = t - last
            if d <= 0.06 { return current }          // a bounce / double trigger
            if d > 2.0 { taps.removeAll() }
            else if taps.count >= 3, let m = medianInterval, abs(d / m - 1) > 0.45 {
                taps = [last]                        // a new tempo: start from the previous tap
            }
        }
        taps.append(t)
        if taps.count > 9 { taps.removeFirst(taps.count - 9) }
        return current
    }
    private var medianInterval: Double? {
        guard taps.count >= 2 else { return nil }
        let d = zip(taps.dropFirst(), taps).map { $0 - $1 }.sorted()
        return d.count % 2 == 1 ? d[d.count / 2] : 0.5 * (d[d.count / 2 - 1] + d[d.count / 2])
    }
    /// BPM from 3+ taps: median interval, refined by the mean of the intervals near it.
    public var current: Double? {
        guard taps.count >= 3, let m = medianInterval else { return nil }
        let d = zip(taps.dropFirst(), taps).map { $0 - $1 }.filter { abs($0 / m - 1) < 0.2 }
        let p = d.isEmpty ? m : d.reduce(0, +) / Double(d.count)
        return p > 0 ? 60 / p : nil
    }
}
