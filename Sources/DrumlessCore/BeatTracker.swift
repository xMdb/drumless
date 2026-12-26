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
public enum BeatTracker {
    public static let minBPM = 50.0
    public static let maxBPM = 220.0
    /// Onsets detected by spectral flux lead the perceived attack by ~10 ms with a 4096 window.
    public static let fluxLeadSeconds = 0.010

    @inline(__always) static func bpmToLag(_ bpm: Double) -> Double { 60.0 * Spec.frameRate / bpm }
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

    /// Dynamic-programming beat tracker. `period` in frames. Returns beat frame indices and the local score.
    public static func track(_ env: [Double], period: Double, tightness: Double = 100) -> (beats: [Int], local: [Double]) {
        let n = env.count
        if n < 4 || period < 2 { return ([], env) }
        // local score: gaussian of width period/32 (radius round(period))
        let R = roundHalfUp(period)
        var w = [Double](repeating: 0, count: 2 * R + 1)
        for k in -R...R { w[k + R] = exp(-0.5 * pow(Double(k) * 32.0 / period, 2)) }
        var local = [Double](repeating: 0, count: n)
        for i in 0..<n {
            var s = 0.0
            let lo = max(-R, -i), hi = min(R, n - 1 - i)
            if lo <= hi { for k in lo...hi { s += env[i + k] * w[k + R] } }
            local[i] = s
        }
        let lo = roundHalfUp(-2 * period)
        let hi = roundHalfUp(-period / 2)
        var offsets: [Int] = []
        var txwt: [Double] = []
        if lo <= hi {
            for o in lo...hi {
                offsets.append(o)
                let r = log(Double(-o) / period)
                txwt.append(-tightness * r * r)
            }
        }
        var cum = local
        var backlink = [Int](repeating: -1, count: n)
        var first = true
        let maxLocal = local.max() ?? 0
        let thresh = 0.01 * maxLocal
        for i in 0..<n {
            var best = -Double.infinity
            var arg = -1
            for (idx, o) in offsets.enumerated() {
                let j = i + o
                if j < 0 { continue }
                let v = cum[j] + txwt[idx]
                if v > best { best = v; arg = j }
            }
            if arg >= 0 && !(first && local[i] < thresh) {
                cum[i] = local[i] + best
                backlink[i] = arg
            } else {
                cum[i] = local[i]
                backlink[i] = -1
            }
            if first && local[i] >= thresh { first = false }
        }
        // last beat: last local max of cum that is >= half the median local-max value
        var lm: [Int] = []
        if n >= 3 {
            for i in 1..<(n - 1) where cum[i] >= cum[i - 1] && cum[i] >= cum[i + 1] { lm.append(i) }
        }
        if lm.isEmpty { lm = [n - 1] }
        let med = median(lm.map { cum[$0] })
        var tail = -1
        for i in lm where cum[i] >= 0.5 * med { tail = i }
        if tail < 0 {
            var am = 0
            for i in 1..<n where cum[i] > cum[am] { am = i }
            tail = am
        }
        var beats = [tail]
        var guardCount = 0
        while backlink[beats[beats.count - 1]] >= 0 && guardCount < n {
            beats.append(backlink[beats[beats.count - 1]])
            guardCount += 1
        }
        beats.reverse()
        // trim weak leading / trailing beats
        if beats.count > 2 {
            let k: [Double] = [0, 0.5, 1, 0.5, 0]
            let vals = beats.map { local[$0] }
            var sm = [Double](repeating: 0, count: vals.count)
            for i in 0..<vals.count {
                var s = 0.0
                for m in -2...2 {
                    let j = i + m
                    if j >= 0 && j < vals.count { s += vals[j] * k[m + 2] }
                }
                sm[i] = s
            }
            let th = 0.5 * (sm.map { $0 * $0 }.reduce(0, +) / Double(sm.count)).squareRoot()
            var a = 0
            while a < sm.count && sm[a] <= th { a += 1 }
            var b = sm.count - 1
            while b > a && sm[b] <= th { b -= 1 }
            if a <= b { beats = Array(beats[a...b]) } else { beats = [] }
        }
        return (beats, local)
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
        // Tempo from the full-mix envelope (the drum stem alone over-weights the kick/snare alternation,
        // which pulls fast songs to half time); beat placement uses mix + drums for sharper onsets.
        return analyze(envelope: env, tempoEnvelope: mixEnv, features: f, beatsPerBar: beatsPerBar, metadataBPM: metadataBPM)
    }

    public static func analyze(envelope env: [Double], tempoEnvelope: [Double]? = nil, features f: RhythmFeatures?,
                               beatsPerBar: Int, metadataBPM: Double?) -> BeatAnalysis {
        var (acf, lag) = BeatTracker.estimateTempo(tempoEnvelope ?? env)
        // If the library has a BPM tag at a simple ratio of our estimate, use that metrical level.
        if let tag = metadataBPM, tag >= 40, tag <= 260 {
            for r in [0.5, 2.0, 1.0 / 3.0, 3.0, 2.0 / 3.0, 1.5, 1.0] {
                let cand = acf * r
                if abs(cand - tag) / tag < 0.04 { acf = cand; lag = BeatTracker.bpmToLag(cand); break }
            }
        }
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
        let nb = beatFrames.count
        if nb < 2 * N || N < 2 { return 0 }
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
        var bestPhase = 0
        var bestScore = -Double.infinity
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
            if score > bestScore { bestScore = score; bestPhase = phase }
        }
        return bestPhase
    }
}
