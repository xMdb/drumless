import CDrumlessEngine
import Foundation

/// Result of analysing a song's rhythm. Times are in seconds of the original audio.
public struct BeatAnalysis: Codable, Equatable, Sendable {
    /// Tempo from a least-squares fit of the tracked beats (BPM).
    public var bpm: Double
    /// Raw autocorrelation tempo (BPM).
    public var acfBPM: Double
    /// Tracked beat times (follow-the-song mode).
    public var beats: [Double]
    /// Straight-grid fit: beat k at gridOrigin + k*gridPeriod (steady mode).
    public var gridOrigin: Double
    public var gridPeriod: Double
    /// Index into `beats` (mod beatsPerBar) of beat "1".
    public var downbeatIndex: Int
    public var beatsPerBar: Int
    /// 0…1, how regular the tracked beats are.
    public var confidence: Double

    public init(bpm: Double, acfBPM: Double, beats: [Double], gridOrigin: Double, gridPeriod: Double,
                downbeatIndex: Int, beatsPerBar: Int, confidence: Double) {
        self.bpm = bpm; self.acfBPM = acfBPM; self.beats = beats
        self.gridOrigin = gridOrigin; self.gridPeriod = gridPeriod
        self.downbeatIndex = downbeatIndex; self.beatsPerBar = beatsPerBar; self.confidence = confidence
    }
}

/// Tempo estimation + Ellis-style dynamic-programming beat tracking on an onset envelope.
/// A 1:1 port of the validated Python reference (beats.py).
/// Hot loops of the tempo analysis.
public enum TempoKernels {
    /// Unbiased autocorrelation r[l] = Σ x[t]·x[t+l] / (n − l), l = 0 ..< count (Rust engine).
    public static func autocorrelation(_ x: [Double], count: Int) -> [Double] {
        let m = min(count, x.count)
        guard m > 0 else { return [] }
        var ac = [Double](repeating: 0, count: m)
        x.withUnsafeBufferPointer { p in ac.withUnsafeMutableBufferPointer { o in dl_autocorrelation(p.baseAddress!, x.count, m, o.baseAddress!) } }
        return ac
    }
}

public enum BeatTracker {
    public static let minBPM = 50.0
    public static let maxBPM = 220.0
    /// Onsets detected by spectral flux lead the perceived attack by ~10 ms with a 4096 window.
    public static let fluxLeadSeconds = 0.010

    @inline(__always) public static func bpmToLag(_ bpm: Double) -> Double { 60.0 * Spec.frameRate / bpm }
    @inline(__always) static func lagToBPM(_ lag: Double) -> Double { 60.0 * Spec.frameRate / lag }

    @inline(__always) static func roundHalfUp(_ x: Double) -> Int { Int(floor(x + 0.5)) }

    /// Global tempo via autocorrelation with a log-normal prior (centre 120 BPM, σ = 1 octave).
    /// Returns (bpm, lag in frames).
    public static func estimateTempo(_ env: [Double], startBPM: Double = 120, stdOctaves: Double = 1.0) -> (bpm: Double, lag: Double) {
        let n = env.count
        if n < 16 { return (120, bpmToLag(120)) }
        // gaussian smoothing, sigma 1.5 frames, 11 taps, zero padded ("same" convolution)
        var g = [Double](repeating: 0, count: 11)
        var gs = 0.0
        for i in 0..<11 { g[i] = exp(-0.5 * pow(Double(i - 5) / 1.5, 2)); gs += g[i] }
        for i in 0..<11 { g[i] /= gs }
        var xs = [Double](repeating: 0, count: n)
        for i in 0..<n {
            var s = 0.0
            for k in -5...5 {
                let j = i + k
                if j >= 0 && j < n { s += env[j] * g[k + 5] }
            }
            xs[i] = s
        }
        let mean = xs.reduce(0, +) / Double(n)
        for i in 0..<n { xs[i] -= mean }
        let maxLag = Int(ceil(bpmToLag(minBPM))) + 2
        let minLag = Int(floor(bpmToLag(maxBPM)))
        let upper = min(maxLag, n - 1)            // exclusive
        if upper <= minLag + 2 { return (120, bpmToLag(120)) }
        let acLen = min(n, 2 * upper + 2)
        var ac = [Double](repeating: 0, count: acLen)
        xs.withUnsafeBufferPointer { x in
            for l in 0..<acLen {
                var s = 0.0
                let m = n - l
                var t = 0
                while t < m { s += x[t] * x[t + l]; t += 1 }
                ac[l] = s / Double(m)
            }
        }
        func acAt(_ l: Int) -> Double { ac[min(max(l, 0), acLen - 1)] }
        var scores: [Double] = []
        var lags: [Int] = []
        for l in minLag..<upper {
            let l2 = min(2 * l, n - 2)
            let s = acAt(l) + 0.5 * acAt(l2)
            let bpm = lagToBPM(Double(l))
            let prior = exp(-0.5 * pow((log2(bpm) - log2(startBPM)) / stdOctaves, 2))
            scores.append(max(s, 0) * prior)
            lags.append(l)
        }
        var k = 0
        for i in 1..<scores.count where scores[i] > scores[k] { k = i }
        var off = 0.0
        if k > 0 && k < scores.count - 1 {
            let a = scores[k - 1], b = scores[k], c = scores[k + 1]
            let den = a - 2 * b + c
            if den != 0 { off = min(max(0.5 * (a - c) / den, -0.5), 0.5) }
        }
        let lag = Double(lags[k]) + off
        return (lagToBPM(lag), lag)
    }

    /// Tempo from the whole metrical ladder. A beat period P is credited with the envelope's
    /// autocorrelation at P/4, P/2, P, 2P, 4P and 8P (sixteenths, eighths, beats, half bars, bars,
    /// two bars), so a syncopated "3 + 3 + 2" kick pattern, whose own repetition is 1.5 beats, can't
    /// win against the beat (a common error of plain autocorrelation: 2/3 of the real tempo).
    /// `startBPM`/`stdOctaves`: log-normal prior. Returns (bpm, lag in frames).
    public static func estimateTempoMetrical(_ env: [Double], startBPM: Double = 120, stdOctaves: Double = 0.8,
                                             minBPM lo: Double = 60, maxBPM hi: Double = 200) -> (bpm: Double, lag: Double) {
        let fallback = (startBPM, bpmToLag(startBPM))
        guard var scores = metricalScores(env, minBPM: lo, maxBPM: hi) else { return fallback }
        let step = metricalStep
        let count = scores.count
        let l2s = log2(startBPM)
        for c in 0..<count {
            let bpm = lo + Double(c) * step
            let z = (log2(bpm) - l2s) / stdOctaves
            scores[c] = scores[c] * exp(-0.5 * z * z)
        }
        var k = 0
        for i in 1..<count where scores[i] > scores[k] { k = i }
        var off = 0.0
        if k > 0 && k < count - 1 {
            let a = scores[k - 1], b = scores[k], c = scores[k + 1]
            let den = a - 2 * b + c
            if den < 0 { off = min(max(0.5 * (a - c) / den, -0.5), 0.5) }
        }
        let bpm = lo + (Double(k) + off) * step
        return (bpm, bpmToLag(bpm))
    }

    /// BPM spacing of `metricalScores`.
    public static let metricalStep = 0.25

    /// The metrical tempo score of every BPM from lo to hi in `metricalStep` steps, before any
    /// prior: autocorrelation credited at ¼, ½, 1, 2, 4 and 8 beats. Nil if the envelope is too
    /// short or silent.
    public static func metricalScores(_ env: [Double], minBPM lo: Double = 60, maxBPM hi: Double = 200) -> [Double]? {
        let n = env.count
        if n < 32 { return nil }
        let xs = smoothedCentred(env)
        // lags up to 4 bars at 40 BPM (~6 s): the 8P term only counts for tempos above ~80 BPM
        let acLen = min(n - 1, Int(4 * bpmToLag(40)) + 4)
        if acLen < Int(bpmToLag(hi)) * 2 { return nil }
        var ac = TempoKernels.autocorrelation(xs, count: acLen)
        guard ac[0] > 0 else { return nil }
        let a0 = ac[0]
        for i in 0..<ac.count { ac[i] = max(0, ac[i] / a0) }
        @inline(__always) func at(_ lag: Double) -> Double {
            let i = Int(lag)
            if i + 1 >= ac.count || lag < 1.5 { return 0 }
            let f = lag - Double(i)
            return ac[i] * (1 - f) + ac[i + 1] * f
        }
        let mults: [Double] = [0.25, 0.5, 1, 2, 4, 8]
        let weights: [Double] = [0.5, 1, 1.5, 1, 0.7, 0.4]
        let step = metricalStep
        let count = Int(((hi - lo) / step).rounded()) + 1
        var scores = [Double](repeating: 0, count: count)
        for c in 0..<count {
            let L = bpmToLag(lo + Double(c) * step)
            var s = 0.0
            for (m, w) in zip(mults, weights) where m * L < Double(ac.count - 2) { s += w * at(m * L) }
            scores[c] = s
        }
        return scores
    }

    /// Gaussian-smoothed (σ 1.5 frames), mean-removed envelope.
    static func smoothedCentred(_ env: [Double]) -> [Double] {
        let n = env.count
        var g = [Double](repeating: 0, count: 11)
        var gs = 0.0
        for i in 0..<11 { g[i] = exp(-0.5 * pow(Double(i - 5) / 1.5, 2)); gs += g[i] }
        var xs = [Double](repeating: 0, count: n)
        env.withUnsafeBufferPointer { e in
            for i in 0..<n {
                var s = 0.0
                for k in -5...5 {
                    let j = i + k
                    if j >= 0 && j < n { s += e[j] * g[k + 5] }
                }
                xs[i] = s / gs
            }
        }
        let mean = xs.reduce(0, +) / Double(max(n, 1))
        for i in 0..<n { xs[i] -= mean }
        return xs
    }

    /// Dynamic-programming beat tracker. `period` in frames. Returns beat frame indices and the local score.
    public static func track(_ env: [Double], period: Double, tightness: Double = 100) -> (beats: [Int], local: [Double]) {
        let n = env.count
        if n < 4 || period < 2 { return ([], env) }
        // the Ellis DP runs in the Rust engine (a straight port of the Swift original)
        var local = [Double](repeating: 0, count: n)
        var beats = [Int64](repeating: 0, count: max(16, Int(Double(n) / max(period * 0.4, 1)) + 16))
        var count = 0
        env.withUnsafeBufferPointer { e in
            local.withUnsafeMutableBufferPointer { l in
                count = beats.withUnsafeMutableBufferPointer { b in
                    dl_beat_track(e.baseAddress!, n, period, tightness, b.baseAddress!, b.count, l.baseAddress!)
                }
                if count > beats.count {
                    beats = [Int64](repeating: 0, count: count)
                    count = beats.withUnsafeMutableBufferPointer { b in
                        dl_beat_track(e.baseAddress!, n, period, tightness, b.baseAddress!, b.count, l.baseAddress!)
                    }
                }
            }
        }
        return (beats.prefix(min(count, beats.count)).map { Int($0) }, local)
    }

    /// Sub-frame beat positions: parabolic interpolation of the onset peak within ±2 frames.
    public static func refine(_ env: [Double], beats: [Int], radius: Int = 2) -> [Double] {
        let n = env.count
        if n < 3 { return beats.map(Double.init) }
        return beats.map { b in
            let a0 = max(1, b - radius), a1 = min(n - 2, b + radius)
            if a0 > a1 { return Double(b) }
            var k = a0
            for i in a0...a1 where env[i] > env[k] { k = i }
            let y0 = env[k - 1], y1 = env[k], y2 = env[k + 1]
            let den = y0 - 2 * y1 + y2
            var off = 0.0
            if den < 0 { off = min(max(0.5 * (y0 - y2) / den, -0.5), 0.5) }
            return Double(k) + off
        }
    }

    /// Frame index (with fraction) to seconds of the original audio.
    public static func frameToSeconds(_ f: Double) -> Double {
        Spec.frameCenterSeconds(f) + fluxLeadSeconds
    }

    /// Least-squares straight line through beat times with outlier rejection → (t0, period).
    /// How well a constant grid of `period` seconds fits an onset envelope: the mean onset
    /// strength on its beats (each beat taking the strongest of 3 frames), at the best phase.
    public static func gridScore(_ env: [Double], period: Double) -> Double {
        let L = period * Spec.frameRate
        guard L >= 2, env.count > Int(2 * L) else { return 0 }
        var best = 0.0
        var phase = 0.0
        while phase < L {
            var sum = 0.0, n = 0
            var x = phase
            while Int(x.rounded()) + 1 < env.count {
                let i = Int(x.rounded())
                sum += max(env[max(0, i - 1)], env[i], env[i + 1]); n += 1
                x += L
            }
            if n > 0 { best = max(best, sum / Double(n)) }
            phase += 1
        }
        return best
    }

    /// `gridScore` averaged over 8 s windows of env[from..<to] (each window at its own best
    /// phase, so a tempo a little off still scores well over a long stretch).
    public static func windowedGridScore(_ env: [Double], from a: Int, to b: Int, period: Double) -> Double {
        let w = Int(8 * Spec.frameRate)
        var start = max(0, a), total = 0.0, n = 0
        while start + w / 2 < min(b, env.count) {
            let end = min(min(b, env.count), start + w)
            total += gridScore(Array(env[start..<end]), period: period); n += 1
            start += w
        }
        return n > 0 ? total / Double(n) : 0
    }

    public static func fitGrid(_ times: [Double], iterations: Int = 3) -> (origin: Double, period: Double) {
        if times.count < 2 { return (times.first ?? 0, 0.5) }
        func lstsq(_ ks: [Double], _ ts: [Double]) -> (Double, Double) {
            let m = Double(ks.count)
            let sk = ks.reduce(0, +), st = ts.reduce(0, +)
            var skk = 0.0, skt = 0.0
            for i in 0..<ks.count { skk += ks[i] * ks[i]; skt += ks[i] * ts[i] }
            let den = m * skk - sk * sk
            if abs(den) < 1e-12 { return (st / m, 0.5) }
            let p = (m * skt - sk * st) / den
            let t0 = (st - p * sk) / m
            return (t0, p)
        }
        var (t0, p) = lstsq((0..<times.count).map(Double.init), times)
        if p <= 0 { return (times[0], 0.5) }
        for _ in 0..<iterations {
            var ks: [Double] = [], ts: [Double] = []
            for t in times {
                let k = ((t - t0) / p).rounded()
                let res = t - (t0 + k * p)
                if abs(res) < 0.15 * p { ks.append(k); ts.append(t) }
            }
            if ks.count < 4 { break }
            let r = lstsq(ks, ts)
            if r.1 <= 0 { break }
            (t0, p) = r
        }
        return (t0, p)
    }

    public static func median(_ v: [Double]) -> Double {
        if v.isEmpty { return 0 }
        let s = v.sorted()
        let m = s.count / 2
        return s.count % 2 == 1 ? s[m] : 0.5 * (s[m - 1] + s[m])
    }

    /// Beat regularity: 1 - normalized spread of inter-beat intervals (clamped 0…1).
    static func regularity(_ times: [Double]) -> Double {
        if times.count < 4 { return 0 }
        var d: [Double] = []
        for i in 1..<times.count { d.append(times[i] - times[i - 1]) }
        let med = median(d)
        if med <= 0 { return 0 }
        let mad = median(d.map { abs($0 - med) })
        return max(0, min(1, 1 - 4 * mad / med))
    }
}

/// Per-frame rhythm features collected while separating.
public struct RhythmFeatures: Sendable {
    public var frames: Int
    public var mixBands: [Float]      // frames × 48
    public var drumBands: [Float]     // frames × 48
    public var chroma: [Float]        // frames × 12 (drumless)
    public init(frames: Int) {
        self.frames = frames
        mixBands = [Float](repeating: 0, count: frames * BandAnalyzer.bandCount)
        drumBands = [Float](repeating: 0, count: frames * BandAnalyzer.bandCount)
        chroma = [Float](repeating: 0, count: frames * 12)
    }
}

public enum RhythmAnalyzer {
    /// Full analysis of a separated song.
    public static func analyze(_ f: RhythmFeatures, beatsPerBar: Int = 4, metadataBPM: Double? = nil) -> BeatAnalysis {
        let mixEnv = OnsetEnvelope.normalize(OnsetEnvelope.flux(bands: f.mixBands, frames: f.frames))
        let drumEnv = OnsetEnvelope.normalize(OnsetEnvelope.flux(bands: f.drumBands, frames: f.frames))
        var env = [Double](repeating: 0, count: f.frames)
        for i in 0..<f.frames { env[i] = mixEnv[i] + drumEnv[i] }
        // Tempo from the whole metrical ladder of mix + drums (see estimateTempoMetrical); beat
        // placement uses the same envelope (the drums make the onsets sharper).
        return analyze(envelope: env, features: f, beatsPerBar: beatsPerBar, metadataBPM: metadataBPM)
    }

    public static func analyze(envelope env: [Double], tempoEnvelope: [Double]? = nil, features f: RhythmFeatures?,
                               beatsPerBar: Int, metadataBPM: Double?) -> BeatAnalysis {
        // A known BPM (library tag, saved or online) only picks the metrical level and centres the
        // search; the beats themselves still come from the audio.
        let known = metadataBPM.flatMap { $0 >= 40 && $0 <= 260 ? $0 : nil }
        let (acf, lag) = known.map { BeatTracker.estimateTempoMetrical(tempoEnvelope ?? env, startBPM: $0, stdOctaves: 0.1, minBPM: 40, maxBPM: 260) }
            ?? BeatTracker.estimateTempoMetrical(tempoEnvelope ?? env)
        let (beatFrames, _) = BeatTracker.track(env, period: lag)
        let refined = BeatTracker.refine(env, beats: beatFrames)
        let times = refined.map { BeatTracker.frameToSeconds($0) }
        var (t0, p) = BeatTracker.fitGrid(times)
        if p <= 0 || !p.isFinite { p = 60.0 / max(acf, 1); t0 = times.first ?? 0 }
        let bpm = 60.0 / p
        var down = 0
        if let f = f, times.count >= 8 {
            down = DownbeatEstimator.estimate(beatFrames: refined, features: f, beatsPerBar: beatsPerBar)
        }
        return BeatAnalysis(bpm: bpm, acfBPM: acf, beats: times, gridOrigin: t0, gridPeriod: p,
                            downbeatIndex: down, beatsPerBar: beatsPerBar, confidence: BeatTracker.regularity(times))
    }
}

/// Picks which beat is "1": kick on 1 (and 3), snare on the backbeat, harmonic change and crashes on 1.
public enum DownbeatEstimator {
    public static func estimate(beatFrames: [Double], features f: RhythmFeatures, beatsPerBar N: Int) -> Int {
        let sc = scores(beatFrames: beatFrames, features: f, beatsPerBar: N)
        var best = 0
        for i in 0..<sc.count where sc[i] > sc[best] { best = i }
        return best
    }

    /// Evidence for each beat position being "1" (index k: beat k of `beatFrames` is a downbeat).
    /// Empty when there are too few beats.
    public static func scores(beatFrames: [Double], features f: RhythmFeatures, beatsPerBar N: Int) -> [Double] {
        let nb = beatFrames.count
        if nb < 2 * N || N < 2 { return [] }
        let B = BandAnalyzer.bandCount
        let analyzer = BandAnalyzer()
        let binHz = Spec.sampleRate / Double(Spec.nFFT)
        // band index groups by centre frequency
        var kickBands: [Int] = [], snareBands: [Int] = [], cymBands: [Int] = []
        for (j, e) in analyzer.edges.enumerated() {
            let fc = Double(e.0 + e.1) * 0.5 * binHz
            if fc < 150 { kickBands.append(j) } else if fc >= 180 && fc < 4_000 { snareBands.append(j) } else if fc >= 7_000 { cymBands.append(j) }
        }
        func bandFlux(_ bands: [Int]) -> [Double] {
            var out = [Double](repeating: 0, count: f.frames)
            if f.frames < 2 { return out }
            for i in 1..<f.frames {
                var s: Float = 0
                for j in bands {
                    let d = f.drumBands[i * B + j] - f.drumBands[(i - 1) * B + j]
                    if d > 0 { s += d }
                }
                out[i] = Double(s)
            }
            return out
        }
        let kick = bandFlux(kickBands), snare = bandFlux(snareBands), cym = bandFlux(cymBands)
        func atBeat(_ x: [Double], _ b: Double) -> Double {
            let c = Int(b.rounded())
            let lo = max(0, c - 1), hi = min(x.count - 1, c + 2)
            if lo > hi { return 0 }
            var m = 0.0
            for i in lo...hi { m = max(m, x[i]) }
            return m
        }
        // harmonic novelty: chroma change between consecutive inter-beat spans
        var chromaSpan = [[Double]](repeating: [Double](repeating: 0, count: 12), count: nb)
        for k in 0..<nb {
            let a = max(0, Int(beatFrames[k].rounded()))
            let b = k + 1 < nb ? Int(beatFrames[k + 1].rounded()) : a + 20
            let end = min(b, f.frames)
            if end <= a { continue }
            for i in a..<end { for c in 0..<12 { chromaSpan[k][c] += Double(f.chroma[i * 12 + c]) } }
        }
        var novelty = [Double](repeating: 0, count: nb)
        for k in 1..<nb {
            var dot = 0.0, na = 0.0, nbb = 0.0
            for c in 0..<12 { dot += chromaSpan[k][c] * chromaSpan[k - 1][c]; na += chromaSpan[k][c] * chromaSpan[k][c]; nbb += chromaSpan[k - 1][c] * chromaSpan[k - 1][c] }
            novelty[k] = (na > 0 && nbb > 0) ? 1 - dot / (na * nbb).squareRoot() : 0
        }
        func z(_ v: [Double]) -> [Double] {
            let m = v.reduce(0, +) / Double(v.count)
            let sd = (v.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(v.count)).squareRoot()
            return sd > 1e-12 ? v.map { ($0 - m) / sd } : v.map { _ in 0 }
        }
        let K = z(beatFrames.map { atBeat(kick, $0) })
        let S = z(beatFrames.map { atBeat(snare, $0) })
        let C = z(beatFrames.map { atBeat(cym, $0) })
        let H = z(novelty)
        var all = [Double](repeating: 0, count: N)
        for phase in 0..<N {
            var sum = [Double](repeating: 0, count: N * 4)   // per position: kick, snare, cym, harm
            var cnt = [Double](repeating: 0, count: N)
            for k in 0..<nb {
                let pos = ((k - phase) % N + N) % N
                sum[pos * 4 + 0] += K[k]; sum[pos * 4 + 1] += S[k]; sum[pos * 4 + 2] += C[k]; sum[pos * 4 + 3] += H[k]
                cnt[pos] += 1
            }
            func mean(_ pos: Int, _ feat: Int) -> Double { cnt[pos] > 0 ? sum[pos * 4 + feat] / cnt[pos] : 0 }
            func meanOthers(_ feat: Int) -> Double {
                var s = 0.0
                for p in 1..<N { s += mean(p, feat) }
                return s / Double(N - 1)
            }
            var score = (mean(0, 0) - meanOthers(0))
                + 1.0 * (mean(0, 3) - meanOthers(3))
                + 0.5 * (mean(0, 2) - meanOthers(2))
            if N == 4 {
                score += 0.6 * (mean(1, 1) + mean(3, 1) - mean(0, 1) - mean(2, 1))
                score += 0.3 * (mean(2, 0) - 0.5 * (mean(1, 0) + mean(3, 0)))
            }
            if phase == 0 { score += 0.05 }   // tiny tie-break towards the song's first beat
            all[phase] = score
        }
        return all
    }
}
