import Foundation

/// Finds a song's form from its rhythm features: tempo changes (a tempo map), free-time stretches,
/// sections and their kinds, intro and outro. Steps:
///
/// 1. A tempogram: the metrical tempo scores of 10 s windows every 2.5 s.
/// 2. A Viterbi path through it, with a fixed cost for every tempo change, so the tempo only
///    changes where the music keeps a new tempo for a while. Windows without a clear pulse and
///    without drums are free time.
/// 3. Each tempo segment gets its own beat tracking, least-squares grid and beat 1, and the change
///    point is refined to the beat where the new grid fits the onsets better than the old one.
/// 4. Bars from the tempo map; one feature vector per bar (chroma, timbre, drums, loudness); a
///    bar self-similarity matrix and its novelty curve give section boundaries.
/// 5. Sections are grouped by how alike they are, then named: the loudest repeated group is the
///    chorus, another repeated group the verse, and so on. Intro and outro come from where the
///    drums come in and stop, or from a quiet first or last section.
///
/// A song in one steady tempo gets a one-segment map from the existing analysis, so its click
/// is exactly what it was before.
public enum StructureAnalyzer {
    static let window = 10.0
    static let hopSeconds = 2.5
    static let minBPM = 50.0
    static let maxBPM = 220.0
    /// Log-score cost of a tempo change in the Viterbi path.
    static let changeCost = 6.0

    /// Bumped when the analysis improves, so saved maps of files are made again (keeping your
    /// edits). 2: small tempo steps between sections (`splitSteps`).
    public static let version = 2

    public static func analyze(_ f: RhythmFeatures, analysis a: BeatAnalysis, beatsPerBar: Int, duration: Double) -> SongStructure {
        let env = envelope(f)
        let N = max(1, beatsPerBar)
        var s = SongStructure(duration: duration)
        s.analysisVersion = version
        s.tempo = tempoMap(env: env, features: f, analysis: a, beatsPerBar: N, duration: duration)
        let bars = barStarts(s.tempo, duration: duration)
        let feats = barFeatures(f, bars: bars, duration: duration)
        let (sections, intro, outro) = sectionsAndEnds(bars: bars, feats: feats, tempo: s.tempo, duration: duration)
        s.sections = sections
        s.introEnd = intro
        s.outroStart = outro
        s.normalize()
        return s
    }

    static func envelope(_ f: RhythmFeatures) -> [Double] {
        let m = OnsetEnvelope.normalize(OnsetEnvelope.flux(bands: f.mixBands, frames: f.frames))
        let d = OnsetEnvelope.normalize(OnsetEnvelope.flux(bands: f.drumBands, frames: f.frames))
        return (0..<f.frames).map { m[$0] + d[$0] }
    }

    @inline(__always) static func frameOf(_ t: Double) -> Double {
        ((t - BeatTracker.fluxLeadSeconds) * Spec.sampleRate + Double(Spec.nFFT / 2)) / Double(Spec.hop)
    }

    // MARK: - tempo map

    struct WindowTempo { var center: Double; var bpm: Double?; var clarity: Double; var drums: Double }

    /// Per-window tempo along the cheapest path (nil = free time).
    static func tempoPath(env: [Double], features f: RhythmFeatures, globalBPM: Double) -> [WindowTempo] {
        let fr = Spec.frameRate
        let W = Int(window * fr), H = Int(hopSeconds * fr)
        let n = env.count
        guard n >= W else { return [] }
        var starts = Array(stride(from: 0, through: n - W, by: H))
        if let last = starts.last, last + W < n - H / 2 { starts.append(n - W) }
        let B = BandAnalyzer.bandCount
        var drumLevel: [Double] = []
        var scores: [[Double]] = []
        var clarity: [Double] = []
        for w in starts {
            let sc = BeatTracker.metricalScores(Array(env[w..<(w + W)]), minBPM: minBPM, maxBPM: maxBPM) ?? []
            scores.append(sc)
            let mx = sc.max() ?? 0, mean = sc.isEmpty ? 0 : sc.reduce(0, +) / Double(sc.count)
            clarity.append(mean > 0 ? mx / mean : 0)
            var e = 0.0
            for fr in w..<min(w + W, f.frames) { for j in 0..<B { e += Double(f.drumBands[fr * B + j]) } }
            drumLevel.append(e / Double(W * B))
        }
        let sortedDrums = drumLevel.sorted()
        let drumRef = max(1e-12, sortedDrums[Int(Double(sortedDrums.count - 1) * 0.75)])
        let count = scores.first?.count ?? 0
        guard count > 0 else { return [] }
        let step = BeatTracker.metricalStep
        let bpmOf = { (c: Int) in minBPM + Double(c) * step }
        // the same log-normal prior as the song tempo estimate (centred on 120 BPM), applied to
        // each window, so each part gets its natural metrical level
        _ = globalBPM
        let prior = (0..<count).map { c -> Double in let z = (log2(bpmOf(c)) - log2(120)) / 0.8; return -0.5 * z * z }
        // only staying on the same tempo is free: any move costs a change, so the path jumps once
        // at a real tempo change instead of creeping there in free little steps (the per-segment
        // grid fit refines the exact tempo afterwards)
        let reach = [Int](repeating: 0, count: count)
        // the backbeat: a tempo whose beat is the kick-to-snare delay gets a bonus, so a fast punk
        // part isn't read at half speed while a real half-time part keeps its tempo
        let ks = kickSnare(f)
        let lags = (0..<count).map { BeatTracker.bpmToLag(bpmOf($0)) }
        var V = [Double](repeating: 0, count: count)
        var back: [[Int32]] = []
        for (t, sc) in scores.enumerated() {
            let mx = max(1e-9, sc.max() ?? 0)
            var bb = [Double](repeating: 0, count: count)
            var cache: [Int: Double] = [:]
            for c in 0..<count {
                let L = Int(lags[c].rounded())
                if let v = cache[L] { bb[c] = v; continue }
                let v = backbeat(ks, lag: lags[c], from: starts[t], to: min(n, starts[t] + W))
                cache[L] = v; bb[c] = v
            }
            let bbMax = bb.max() ?? 0
            let e = (0..<count).map { log(max(sc[$0], 1e-6 * mx) / mx) + prior[$0] + (bbMax > 1e-9 ? 1.5 * bb[$0] / bbMax : 0) }
            if t == 0 { V = e; back.append([Int32](repeating: -1, count: count)); continue }
            var bestAny = 0
            for c in 1..<count where V[c] > V[bestAny] { bestAny = c }
            var nv = [Double](repeating: 0, count: count)
            var bp = [Int32](repeating: 0, count: count)
            for c in 0..<count {
                var best = c
                let r = reach[c]
                for d in max(0, c - r)...min(count - 1, c + r) where V[d] > V[best] { best = d }
                if V[bestAny] - changeCost > V[best] { best = bestAny; nv[c] = e[c] + V[bestAny] - changeCost }
                else { nv[c] = e[c] + V[best] }
                bp[c] = Int32(best)
            }
            V = nv
            back.append(bp)
        }
        var c = 0
        for i in 1..<count where V[i] > V[c] { c = i }
        var path = [Int](repeating: 0, count: scores.count)
        for t in stride(from: scores.count - 1, through: 0, by: -1) {
            path[t] = c
            if t > 0 { c = Int(back[t][c]) }
        }
        return starts.enumerated().map { (i, w) in
            let center = BeatTracker.frameToSeconds(Double(w + W / 2))
            // no clear pulse and no drums: free time
            let free = clarity[i] < 3.2 && drumLevel[i] / drumRef < 0.2
            return WindowTempo(center: center, bpm: free ? nil : bpmOf(path[i]), clarity: clarity[i], drums: drumLevel[i] / drumRef)
        }
    }

    /// The tempo map: big changes from the tempogram path (`coarseTempoMap`), then each segment
    /// split where its beats keep a slightly different tempo for at least 8 bars (`splitSteps`).
    static func tempoMap(env: [Double], features f: RhythmFeatures, analysis a: BeatAnalysis, beatsPerBar N: Int, duration: Double) -> [TempoSegment] {
        let split = splitSteps(coarseTempoMap(env: env, features: f, analysis: a, beatsPerBar: N, duration: duration),
                               env: env, features: f, beatsPerBar: N, duration: duration)
        return refineChanges(split, env: env, duration: duration)
    }

    /// Places each big tempo change (3 % or more) again, now that both sides have their own exact
    /// grid: the time where the old grid's beats stop and the new grid's beats start to match the
    /// onsets best, within 1.5 bars, on a bar line of the new grid. (The first placement used the
    /// grids of whole tempogram runs, which a small step inside a run can pull off by half a bar.)
    static func refineChanges(_ segs: [TempoSegment], env: [Double], duration: Double) -> [TempoSegment] {
        guard segs.count > 1 else { return segs }
        var out = segs
        func envAt(_ t: Double) -> Double {
            let i = Int(frameOf(t).rounded())
            return i >= 0 && i < env.count ? env[i] : 0
        }
        func beats(_ s: TempoSegment, _ a: Double, _ b: Double) -> [Double] {
            guard let bpm = s.bpm else { return [] }
            let p = 60 / bpm
            var k = ((a - s.barLine) / p).rounded(.up), r: [Double] = []
            while true { let t = s.barLine + k * p; if t >= b { break }; r.append(t); k += 1 }
            return r
        }
        for i in 1..<out.count {
            guard let pb = out[i - 1].bpm, let nb = out[i].bpm, abs(nb / pb - 1) >= 0.03 else { continue }
            let next = i + 1 < out.count ? out[i + 1].start : duration
            let bar = 240 / nb
            let lo = max(out[i - 1].start + 1, out[i].start - 1.5 * bar), hi = min(next - 1, out[i].start + 1.5 * bar)
            guard hi > lo else { continue }
            let a0 = max(0, Int(frameOf(lo))), b0 = min(env.count, Int(frameOf(hi)))
            guard b0 > a0 else { continue }
            let mean = env[a0..<b0].reduce(0, +) / Double(b0 - a0)
            var bestT = out[i].start, bestScore = -Double.infinity
            var t = lo
            while t <= hi {
                let sc = beats(out[i - 1], lo, t).reduce(0) { $0 + envAt($1) - mean } + beats(out[i], t, hi).reduce(0) { $0 + envAt($1) - mean }
                if sc > bestScore { bestScore = sc; bestT = t }
                t += 0.05
            }
            // the first beat of the new grid at or after that time, moved to a bar line within a beat
            let p = 60 / nb, n = Double(out[i].beatsPerBar)
            var start = out[i].barLine + ((bestT - out[i].barLine) / p - 0.02).rounded(.up) * p
            let nearestBar = out[i].barLine + ((start - out[i].barLine) / (p * n)).rounded() * p * n
            if abs(nearestBar - start) <= p * 1.01 { start = nearestBar }
            if start > out[i - 1].start + 1 && start < next - 1 { out[i].start = start }
        }
        return out
    }

    static func coarseTempoMap(env: [Double], features f: RhythmFeatures, analysis a: BeatAnalysis, beatsPerBar N: Int, duration: Double) -> [TempoSegment] {
        let single: [TempoSegment] = {
            let st = MetronomeBuilder.stabilizedBeats(a)
            guard !st.beats.isEmpty else { return [TempoSegment(start: 0, bpm: a.bpm > 0 ? a.bpm : nil, beatsPerBar: N, barLine: a.gridOrigin)] }
            var bpm = a.bpm
            if st.locked, st.beats.count >= 2 { bpm = 60 / ((st.beats.last! - st.beats.first!) / Double(st.beats.count - 1)) }
            let di = min(max(0, st.downbeat), st.beats.count - 1)
            return [TempoSegment(start: 0, bpm: bpm, beatsPerBar: N, barLine: st.beats[di])]
        }()
        let path = tempoPath(env: env, features: f, globalBPM: a.bpm)
        if ProcessInfo.processInfo.environment["DL_STRUCTURE_DEBUG"] != nil {
            for w in path { print(String(format: "    %6.1f s  %@  clarity %.2f  drums %.2f", w.center, w.bpm.map { String(format: "%6.1f", $0) } ?? "  free", w.clarity, w.drums)) }
        }
        guard path.count >= 3 else { return single }
        // runs of the same tempo (within 2 %) or of free time
        struct Run { var first: Int; var last: Int; var bpm: Double? }
        func same(_ x: Double?, _ y: Double?) -> Bool {
            switch (x, y) {
            case (nil, nil): return true
            case let (p?, q?): return abs(log2(p / q)) < 0.03
            default: return false
            }
        }
        var runs: [Run] = []
        for (i, w) in path.enumerated() {
            if let r = runs.last, same(r.bpm, w.bpm) { runs[runs.count - 1].last = i } else { runs.append(Run(first: i, last: i, bpm: w.bpm)) }
        }
        // a run shorter than ~12 s isn't a tempo of its own: give it to the closer neighbour
        func length(_ r: Run) -> Double { Double(r.last - r.first + 1) * hopSeconds }
        var changed = true
        while changed && runs.count > 1 {
            changed = false
            guard let k = runs.indices.filter({ length(runs[$0]) < 12 }).min(by: { length(runs[$0]) < length(runs[$1]) }) else { break }
            let r = runs[k]
            var target: Int
            if k == 0 { target = 1 } else if k == runs.count - 1 { target = k - 1 } else {
                let lb = runs[k - 1].bpm, rb = runs[k + 1].bpm
                let dl = (lb != nil && r.bpm != nil) ? abs(log2(lb! / r.bpm!)) : 9
                let dr = (rb != nil && r.bpm != nil) ? abs(log2(rb! / r.bpm!)) : 9
                target = dl <= dr ? k - 1 : k + 1
            }
            runs[target].first = min(runs[target].first, r.first)
            runs[target].last = max(runs[target].last, r.last)
            runs.remove(at: k)
            // neighbours that now touch and agree become one
            var merged: [Run] = []
            for x in runs {
                if let m = merged.last, same(m.bpm, x.bpm) { merged[merged.count - 1].last = x.last } else { merged.append(x) }
            }
            runs = merged
            changed = true
        }
        if runs.count == 1 && runs[0].bpm != nil { return single }
        // the median tempo of each run
        for i in runs.indices where runs[i].bpm != nil {
            let v = (runs[i].first...runs[i].last).compactMap { path[$0].bpm }
            runs[i].bpm = BeatTracker.median(v)
        }
        // half or double? Drummers count the beat that puts the snare after the kick (the
        // backbeat): pick the octave whose beat matches the kick-to-snare distance
        for i in runs.indices {
            guard let bpm = runs[i].bpm else { continue }
            let a0 = max(0, Int(frameOf(path[runs[i].first].center - window / 2)))
            let b0 = min(f.frames, Int(frameOf(path[runs[i].last].center + window / 2)))
            runs[i].bpm = backbeatOctave(bpm, features: f, from: a0, to: b0)
            // a run's tempo can also be a 2:3 or 3:4 relative of the real one (a dotted or
            // syncopated part fits both): take the relative whose grid lands on clearly stronger
            // onsets (after the octave, which this leaves alone)
            runs[i].bpm = metricalRelative(runs[i].bpm!, env: env, from: max(0, Int(frameOf(path[runs[i].first].center - window / 2))),
                                           to: min(env.count, Int(frameOf(path[runs[i].last].center + window / 2))))
        }
        // a corrected octave can make neighbours agree: they are one segment
        var joined: [Run] = []
        for r in runs {
            if let m = joined.last, same(m.bpm, r.bpm) {
                let wa = Double(m.last - m.first + 1), wb = Double(r.last - r.first + 1)
                joined[joined.count - 1].last = r.last
                if let x = m.bpm, let y = r.bpm { joined[joined.count - 1].bpm = (x * wa + y * wb) / (wa + wb) }
            } else { joined.append(r) }
        }
        runs = joined
        if runs.count == 1 && runs[0].bpm != nil { return single }
        // coarse boundaries halfway between the last window of one run and the first of the next
        var bounds: [Double] = [0]
        for i in 1..<runs.count { bounds.append(0.5 * (path[runs[i - 1].last].center + path[runs[i].first].center)) }
        bounds.append(duration)
        // per segment: beats, grid, beat 1
        struct Fit { var origin: Double; var period: Double; var barLine: Double }
        var fits: [Fit?] = []
        for (i, r) in runs.enumerated() {
            guard let bpm = r.bpm else { fits.append(nil); continue }
            let fa = max(0, Int(frameOf(bounds[i]))), fb = min(env.count, Int(frameOf(bounds[i + 1])))
            guard fb - fa > Int(4 * Spec.frameRate) else { fits.append(Fit(origin: bounds[i], period: 60 / bpm, barLine: bounds[i])); continue }
            let slice = Array(env[fa..<fb])
            let (bf, _) = BeatTracker.track(slice, period: BeatTracker.bpmToLag(bpm))
            let refined = BeatTracker.refine(slice, beats: bf).map { $0 + Double(fa) }
            let times = refined.map { BeatTracker.frameToSeconds($0) }
            guard times.count >= 4 else { fits.append(Fit(origin: bounds[i], period: 60 / bpm, barLine: bounds[i])); continue }
            var (o, p) = BeatTracker.fitGrid(times)
            if !(p > 0) || abs(60 / p / bpm - 1) > 0.04 { p = 60 / bpm; o = times[0] }
            var bar = o
            if times.count >= 8 {
                let d = DownbeatEstimator.estimate(beatFrames: refined, features: f, beatsPerBar: N)
                let t = times[min(max(0, d), times.count - 1)]
                bar = o + (((t - o) / p).rounded()) * p
            }
            fits.append(Fit(origin: o, period: p, barLine: bar))
        }
        // refine each change to a beat of the new grid
        func envAt(_ t: Double) -> Double {
            let i = Int(frameOf(t).rounded())   // the envelope frame of time t
            return i >= 0 && i < env.count ? env[i] : 0
        }
        var segs: [TempoSegment] = []
        for i in runs.indices {
            var start = bounds[i]
            if i > 0 {
                let b = bounds[i]
                let lo = max(bounds[i - 1] + 2, b - 6), hi = min(bounds[i + 1] - 2, b + 6)
                if hi > lo {
                    let regionMean: Double = {
                        let a0 = max(0, Int(frameOf(lo))), b0 = min(env.count, Int(frameOf(hi)))
                        return b0 > a0 ? env[a0..<b0].reduce(0, +) / Double(b0 - a0) : 0
                    }()
                    func gridBeats(_ g: Fit?, _ a: Double, _ b: Double) -> [Double] {
                        guard let g = g else { return [] }
                        var out: [Double] = []
                        var k = Int(ceil((a - g.origin) / g.period))
                        while true { let t = g.origin + Double(k) * g.period; if t >= b { break }; out.append(t); k += 1 }
                        return out
                    }
                    var bestT = b, bestScore = -Double.infinity
                    var t = lo
                    while t <= hi {
                        let s1 = gridBeats(fits[i - 1], lo, t).reduce(0) { $0 + envAt($1) - regionMean }
                        let s2 = gridBeats(fits[i], t, hi).reduce(0) { $0 + envAt($1) - regionMean }
                        if s1 + s2 > bestScore { bestScore = s1 + s2; bestT = t }
                        t += 0.05
                    }
                    start = bestT
                    if let g = fits[i] {
                        start = g.origin + ceil((bestT - g.origin) / g.period - 0.02) * g.period
                        // tempo changes land on bar lines: take the nearest one within a beat
                        let barLen = g.period * Double(N)
                        let nearestBar = g.barLine + ((start - g.barLine) / barLen).rounded() * barLen
                        if abs(nearestBar - start) <= g.period * 1.01 { start = nearestBar }
                    }
                }
            }
            if let g = fits[i] {
                segs.append(TempoSegment(start: i == 0 ? 0 : start, bpm: 60 / g.period, beatsPerBar: N, barLine: g.barLine))
            } else {
                segs.append(TempoSegment(start: i == 0 ? 0 : start, bpm: nil, beatsPerBar: N, barLine: start))
            }
        }
        // neighbours whose fitted grids agree within 1 % are one segment (the path can wobble
        // at a section change without the tempo changing)
        var out: [TempoSegment] = []
        for seg in segs {
            if let last = out.last, let a = last.bpm, let b = seg.bpm, abs(log2(a / b)) < 0.015 { continue }
            if let last = out.last, last.bpm == nil, seg.bpm == nil { continue }
            out.append(seg)
        }
        return out.count == 1 && out[0].bpm != nil ? single : out
    }

    /// The tempo, or the 3:2, 2:3, 4:3 or 3:4 relative of it whose grid hits the onsets of
    /// env[a..<b] at least 15 % harder (half and double time are left to the backbeat rule).
    static func metricalRelative(_ bpm: Double, env: [Double], from a: Int, to b: Int) -> Double {
        let base = BeatTracker.windowedGridScore(env, from: a, to: b, period: 60 / bpm)
        var best = bpm, bestScore = base * 1.15
        for r in [1.5, 2.0 / 3, 4.0 / 3, 0.75] {
            let x = bpm * r
            guard x >= minBPM, x <= maxBPM else { continue }
            let sc = BeatTracker.windowedGridScore(env, from: a, to: b, period: 60 / x)
            if sc > bestScore { best = x; bestScore = sc }
        }
        return best
    }

    /// Smallest tempo step `splitSteps` keeps (0.4 %: 112.5 against 112.0 BPM), and the shortest
    /// stretch at one tempo (8 bars).
    static let minStep = 0.004
    static let minPieceBars = 8

    /// Splits segments whose tempo moves by a small, lasting step: sections a little apart in
    /// tempo (a verse at 112.5 and a chorus at 111 BPM) are one run on the tempogram, whose
    /// windows can't tell 1 % apart, but the beats can. Steps:
    /// 1. Beats of the segment at its tempo, and its bar lines.
    /// 2. The local period of every bar: a line through the beats of the 4 bars around it.
    /// 3. The local periods split into pieces of at least 8 bars at one tempo, by dynamic
    ///    programming on the absolute deviation (robust against the odd bar a tracking slip
    ///    spoils), with a cost per piece.
    /// 4. Each piece gets its own grid; neighbours less than 0.4 % apart become one again.
    /// A segment that stays one piece is returned unchanged.
    static func splitSteps(_ segs: [TempoSegment], env: [Double], features f: RhythmFeatures, beatsPerBar N: Int, duration: Double) -> [TempoSegment] {
        var out: [TempoSegment] = []
        for (i, seg) in segs.enumerated() {
            let end = i + 1 < segs.count ? segs[i + 1].start : duration
            guard let bpm = seg.bpm else { out.append(seg); continue }
            let p0 = 60 / bpm, barLen = p0 * Double(N)
            guard end - seg.start >= Double(2 * minPieceBars) * barLen else { out.append(seg); continue }
            let fa = max(0, Int(frameOf(seg.start))), fb = min(env.count, Int(frameOf(end)))
            guard fb - fa > Int(8 * Spec.frameRate) else { out.append(seg); continue }
            let slice = Array(env[fa..<fb])
            let (bf, _) = BeatTracker.track(slice, period: BeatTracker.bpmToLag(bpm))
            let times = BeatTracker.refine(slice, beats: bf).map { BeatTracker.frameToSeconds($0 + Double(fa)) }
            guard times.count >= 2 * minPieceBars * N else { out.append(seg); continue }
            // beat 1: the beat nearest to the segment's first bar line
            let m = ((max(seg.start, times[0]) - seg.barLine) / barLen).rounded(.up)
            let firstBar = seg.barLine + m * barLen
            let d0 = times.indices.min { abs(times[$0] - firstBar) < abs(times[$1] - firstBar) } ?? 0
            let d = ((d0 % N) + N) % N
            let barBeat = Array(stride(from: d, to: times.count - N + 1, by: N))   // first beat of each whole bar
            let B = barBeat.count
            guard B >= 2 * minPieceBars else { out.append(seg); continue }
            // local period per bar (log): beats of bars j-1 ... j+2
            var x = [Double](repeating: 0, count: B)
            for j in 0..<B {
                let a0 = barBeat[max(0, j - 1)], b0 = min(times.count, barBeat[min(B - 1, j + 2)] + N)
                let ts = Array(times[a0..<b0])
                let k = (0..<ts.count).map(Double.init)
                let mk = k.reduce(0, +) / Double(k.count), mt = ts.reduce(0, +) / Double(ts.count)
                var num = 0.0, den = 0.0
                for q in 0..<ts.count { num += (k[q] - mk) * (ts[q] - mt); den += (k[q] - mk) * (k[q] - mk) }
                x[j] = log(den > 0 && num > 0 ? num / den : p0)
            }
            // noise of the local periods, from bar-to-bar differences (a step barely moves it)
            let diffs = (1..<B).map { abs(x[$0] - x[$0 - 1]) }
            let noise = max(0.0004, 1.4826 * BeatTracker.median(diffs) / 2.0.squareRoot())
            let penalty = 12 * noise
            func cost(_ a: Int, _ b: Int) -> Double {
                let med = BeatTracker.median(Array(x[a..<b]))
                return x[a..<b].reduce(0) { $0 + abs($1 - med) }
            }
            // best[j]: cheapest split of bars 0..<j
            let L = minPieceBars
            var best = [Double](repeating: .infinity, count: B + 1), from = [Int](repeating: -1, count: B + 1)
            best[0] = 0
            for j in stride(from: L, through: B, by: 1) {
                for a in stride(from: 0, through: j - L, by: 1) where best[a] < .infinity {
                    if a > 0 && a < L { continue }
                    let c = best[a] + cost(a, j) + penalty
                    if c < best[j] { best[j] = c; from[j] = a }
                }
            }
            guard best[B] < .infinity else { out.append(seg); continue }
            var cuts: [Int] = []   // first bar of each piece
            var j = B
            while j > 0 { let a = from[j]; guard a >= 0 else { break }; cuts.append(a); j = a }
            cuts.reverse()
            guard cuts.count > 1 else { out.append(seg); continue }
            // a grid per piece; neighbours closer than the smallest step join
            struct Piece { var firstBar: Int; var lastBar: Int; var origin: Double; var period: Double }
            func fit(_ a: Int, _ b: Int) -> Piece {
                let lo = barBeat[a], hi = b < B ? barBeat[b] : times.count
                let (o, p) = BeatTracker.fitGrid(Array(times[lo..<hi]))
                return Piece(firstBar: a, lastBar: b, origin: o, period: p > 0 ? p : p0)
            }
            var pieces: [Piece] = []
            for (q, a) in cuts.enumerated() { pieces.append(fit(a, q + 1 < cuts.count ? cuts[q + 1] : B)) }
            var joined = true
            while joined && pieces.count > 1 {
                joined = false
                for q in 1..<pieces.count where abs(pieces[q].period / pieces[q - 1].period - 1) < minStep {
                    pieces[q - 1] = fit(pieces[q - 1].firstBar, pieces[q].lastBar)
                    pieces.remove(at: q)
                    joined = true
                    break
                }
            }
            guard pieces.count > 1 else { out.append(seg); continue }
            for (q, pc) in pieces.enumerated() {
                let tb = times[barBeat[pc.firstBar]]
                let bar = pc.origin + ((tb - pc.origin) / pc.period).rounded() * pc.period
                out.append(TempoSegment(start: q == 0 ? seg.start : bar, bpm: 60 / pc.period, beatsPerBar: seg.beatsPerBar, barLine: bar))
            }
        }
        return out
    }

    /// Kick and snare evidence per frame, from the drum bands: a kick puts more new energy below
    /// 120 Hz than at 160 Hz to 1.2 kHz, a snare the other way round (a snare's noise reaches the
    /// low bands too, so plain band fluxes can't tell them apart).
    static func kickSnare(_ f: RhythmFeatures) -> (kick: [Double], snare: [Double]) {
        let B = BandAnalyzer.bandCount
        var kick = [Double](repeating: 0, count: f.frames), snare = kick
        guard f.frames > 1 else { return (kick, snare) }
        for fr in 1..<f.frames {
            var lo = 0.0, mi = 0.0
            for j in 0..<11 { lo += max(0, Double(f.drumBands[fr * B + j] - f.drumBands[(fr - 1) * B + j])) }
            for j in 13..<28 { mi += max(0, Double(f.drumBands[fr * B + j] - f.drumBands[(fr - 1) * B + j])) }
            lo /= 11; mi /= 15
            kick[fr] = max(0, lo - mi); snare[fr] = max(0, mi - lo)
        }
        return (kick, snare)
    }

    /// How often a snare follows a kick `lag` frames later, over frames a..<b.
    static func backbeat(_ ks: (kick: [Double], snare: [Double]), lag: Double, from a: Int, to b: Int) -> Double {
        let L = Int(lag.rounded())
        let n = ks.kick.count
        guard L > 0, b - a > 2 * L else { return 0 }
        var s = 0.0
        for i in a..<min(b - L, n - L - 1) where ks.kick[i] > 0 {
            s += ks.kick[i] * max(ks.snare[i + L - 1], ks.snare[i + L], ks.snare[i + L + 1])
        }
        return s / Double(b - a - L)
    }

    /// The octave (bpm/2, bpm, 2·bpm) whose beat best matches the delay from kick to snare.
    static func backbeatOctave(_ bpm: Double, features f: RhythmFeatures, from a: Int, to b: Int) -> Double {
        guard b - a > Int(8 * Spec.frameRate) else { return bpm }
        let ks = kickSnare(f)
        func corr(_ lag: Double) -> Double { backbeat(ks, lag: lag, from: a, to: b) }
        var best = bpm, bestC = corr(BeatTracker.bpmToLag(bpm))
        guard bestC > 0 else { return bpm }
        for c in [bpm * 2, bpm / 2] where c >= minBPM && c <= maxBPM {
            let v = corr(BeatTracker.bpmToLag(c))
            if v > 1.3 * bestC { best = c; bestC = v }
        }
        return best
    }

    // MARK: - bars and sections

    /// Bar start times: bar lines of the tempo map, and 2 s pseudo-bars through free time and
    /// any stretch before the first bar line.
    static func barStarts(_ map: [TempoSegment], duration: Double) -> [Double] {
        var bars: [Double] = []
        for (i, seg) in map.enumerated() {
            let end = i + 1 < map.count ? map[i + 1].start : duration
            if seg.bpm == nil {
                var t = seg.start
                while t < end - 0.5 { bars.append(t); t += 2 }
                continue
            }
            let g = TempoMapGrid.beats([seg], from: seg.start, to: end)
            var first = true
            for (t, p) in zip(g.times, g.barPositions) where p == 0 {
                if first && t - seg.start > 1.0 {   // a pickup before the first bar line
                    var x = seg.start
                    while x < t - 0.5 { bars.append(x); x += min(2, t - x) }
                }
                first = false
                bars.append(t)
            }
            if first { var x = seg.start; while x < end - 0.5 { bars.append(x); x += 2 } }
        }
        bars.sort()
        var out: [Double] = []
        for b in bars where b < duration - 0.25 { if let l = out.last, b - l < 0.25 { continue }; out.append(b) }
        if let f = out.first, f > 1.0 {
            var pre: [Double] = []
            var x = 0.0
            while x < f - 0.5 { pre.append(x); x += 2 }
            out = pre + out
        }
        return out
    }

    struct BarFeature { var chroma: [Double]; var timbre: [Double]; var drums: Double; var loud: Double }

    static func barFeatures(_ f: RhythmFeatures, bars: [Double], duration: Double) -> [BarFeature] {
        let B = BandAnalyzer.bandCount
        let groups = 8, per = B / groups
        var out: [BarFeature] = []
        for (i, t) in bars.enumerated() {
            let end = i + 1 < bars.count ? bars[i + 1] : duration
            let a = max(0, Int(frameOf(t))), b = min(f.frames, max(a + 1, Int(frameOf(end))))
            var ch = [Double](repeating: 0, count: 12), tb = [Double](repeating: 0, count: groups)
            // band features are already log energies: averages of them are levels
            var dr = 0.0, ld = 0.0
            if b > a {
                for fr in a..<b {
                    for j in 0..<12 { ch[j] += Double(f.chroma[fr * 12 + j]) }
                    for j in 0..<B {
                        let m = Double(f.mixBands[fr * B + j])
                        tb[min(groups - 1, j / per)] += m; ld += m
                        dr += Double(f.drumBands[fr * B + j])
                    }
                }
            }
            let n = Double(max(1, b - a))
            let norm = max(1e-12, ch.map { $0 * $0 }.reduce(0, +).squareRoot())
            out.append(BarFeature(chroma: ch.map { $0 / norm }, timbre: tb.map { $0 / (n * Double(per)) },
                                  drums: dr / (n * Double(B)), loud: ld / (n * Double(B))))
        }
        return out
    }

    static func zscores(_ x: [Double]) -> [Double] {
        guard x.count > 1 else { return x.map { _ in 0 } }
        let m = x.reduce(0, +) / Double(x.count)
        let sd = max(1e-9, (x.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(x.count)).squareRoot())
        return x.map { ($0 - m) / sd }
    }

    static func sectionsAndEnds(bars: [Double], feats: [BarFeature], tempo: [TempoSegment], duration: Double)
        -> (sections: [SongSection], intro: Double?, outro: Double?) {
        let n = bars.count
        guard n >= 4 else { return ([SongSection(start: 0, kind: .verse)], nil, nil) }
        // bar vectors: chroma, song-normalised timbre, drums and loudness
        let G = feats[0].timbre.count
        var tz = [[Double]](repeating: [], count: n)
        for g in 0..<G {
            let z = zscores(feats.map { $0.timbre[g] })
            for i in 0..<n { tz[i].append(z[i]) }
        }
        let dz = zscores(feats.map { $0.drums }), lz = zscores(feats.map { $0.loud })
        let vec: [[Double]] = (0..<n).map { i in feats[i].chroma + tz[i].map { $0 * 0.35 } + [dz[i] * 0.5, lz[i] * 0.5] }
        func cos(_ a: [Double], _ b: [Double]) -> Double {
            var d = 0.0, na = 0.0, nb = 0.0
            for k in 0..<a.count { d += a[k] * b[k]; na += a[k] * a[k]; nb += b[k] * b[k] }
            return d / max(1e-12, (na * nb).squareRoot())
        }
        var S = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
        for i in 0..<n { for j in i..<n { let c = cos(vec[i], vec[j]); S[i][j] = c; S[j][i] = c } }
        // novelty at the start of bar i: checkerboard over 4 bars each side
        let K = 4
        var nov = [Double](repeating: 0, count: n)
        for i in 1..<n {
            let a = max(0, i - K), b = min(n, i + K)
            var within = 0.0, across = 0.0, cw = 0.0, ca = 0.0
            for x in a..<b { for y in a..<b where x != y {
                if (x < i) == (y < i) { within += S[x][y]; cw += 1 } else { across += S[x][y]; ca += 1 }
            } }
            nov[i] = (cw > 0 ? within / cw : 0) - (ca > 0 ? across / ca : 0)
        }
        let nm = nov.dropFirst().reduce(0, +) / Double(n - 1)
        let nsd = (nov.dropFirst().map { ($0 - nm) * ($0 - nm) }.reduce(0, +) / Double(n - 1)).squareRoot()
        // forced boundaries: tempo changes
        var forced = Set<Int>()
        for seg in tempo.dropFirst() {
            if let i = bars.firstIndex(where: { $0 >= seg.start - 0.3 }), i > 0 { forced.insert(i) }
        }
        var cand = (1..<n).filter { i in nov[i] > nm + 0.5 * nsd && nov[i] >= nov[i - 1] && (i + 1 >= n || nov[i] >= nov[i + 1]) }
        cand.sort { nov[$0] > nov[$1] }
        var chosen = forced
        for i in cand where chosen.allSatisfy({ abs($0 - i) >= 4 }) && i >= 2 && i <= n - 2 { chosen.insert(i) }
        // drums: where the band is playing
        let drumLevel = feats.map { $0.drums }
        let playing = drumLevel.sorted()[Int(Double(n - 1) * 0.6)]
        let drumOn = drumLevel.map { $0 > 0.4 * playing }
        func sustained(from i: Int, _ dir: Int) -> Bool {
            var k = 0, j = i
            while k < 4 && j >= 0 && j < n { if !drumOn[j] { return false }; k += 1; j += dir }
            return true
        }
        let firstFull = (0..<n).first { sustained(from: $0, 1) }
        let lastFull = (0..<n).reversed().first { sustained(from: $0, -1) }
        // an intro or outro without drums: the drums must be clearly off there (their level under
        // 30 % of where they play; quiet band levels are close to linear, so this is about 10 dB,
        // and a song without drums has no level to compare with) and it must be a part of the
        // song, not most of it
        func mean(_ r: Range<Int>) -> Double { r.isEmpty ? 0 : r.map { drumLevel[$0] }.reduce(0, +) / Double(r.count) }
        let playingLevel = BeatTracker.median(drumLevel.filter { $0 >= playing })
        var introBar: Int? = nil, outroBar: Int? = nil
        let drumsOff = 0.3 * playingLevel
        if let ff = firstFull, ff >= 2, playingLevel > 0.1, mean(0..<ff) <= drumsOff, bars[ff] <= 0.35 * duration {
            introBar = ff
            if let c = chosen.min(by: { abs($0 - ff) < abs($1 - ff) }), abs(c - ff) <= 2 { introBar = c }
        }
        if let lf = lastFull, n - 1 - lf >= 2, playingLevel > 0.1, mean((lf + 1)..<n) <= drumsOff, duration - bars[lf + 1] <= 0.3 * duration {
            outroBar = lf + 1
            if let c = chosen.min(by: { abs($0 - (lf + 1)) < abs($1 - (lf + 1)) }), abs(c - (lf + 1)) <= 2 { outroBar = c }
        }
        if let i = introBar { chosen.insert(i) }
        if let o = outroBar, o < n { chosen.insert(o) }
        var starts = ([0] + chosen.sorted()).filter { $0 < n }
        starts = Array(Set(starts)).sorted()
        // sections as bar ranges
        var segs: [(a: Int, b: Int)] = []
        for (k, s) in starts.enumerated() { segs.append((s, k + 1 < starts.count ? starts[k + 1] : n)) }
        // similarity of two sections: aligned bars (repetition shows on the diagonal)
        func sim(_ x: (a: Int, b: Int), _ y: (a: Int, b: Int)) -> Double {
            let L = min(x.b - x.a, y.b - y.a)
            guard L > 0 else { return 0 }
            var s = 0.0
            for k in 0..<L { s += S[x.a + k][y.a + k] }
            return s / Double(L)
        }
        var cluster = [Int](repeating: -1, count: segs.count)
        var nextCluster = 0
        for i in segs.indices where cluster[i] < 0 {
            cluster[i] = nextCluster
            for j in (i + 1)..<segs.count where cluster[j] < 0 {
                let la = segs[i].b - segs[i].a, lb = segs[j].b - segs[j].a
                if Double(min(la, lb)) / Double(max(la, lb)) >= 0.5 && sim(segs[i], segs[j]) >= 0.9 { cluster[j] = nextCluster }
            }
            nextCluster += 1
        }
        let energy: [Double] = segs.map { s in (s.a..<s.b).map { lz[$0] + dz[$0] }.reduce(0, +) / Double(max(1, s.b - s.a)) }
        let drums: [Double] = segs.map { s in (s.a..<s.b).map { dz[$0] }.reduce(0, +) / Double(max(1, s.b - s.a)) }
        var occurrences: [Int: Int] = [:]
        for c in cluster { occurrences[c, default: 0] += 1 }
        let repeated = Set(occurrences.filter { $0.value >= 2 }.map(\.key))
        var clusterEnergy: [Int: Double] = [:]
        for (i, c) in cluster.enumerated() { clusterEnergy[c, default: 0] += energy[i] / Double(occurrences[c]!) }
        let chorusCluster = repeated.max { clusterEnergy[$0]! < clusterEnergy[$1]! }
        var kinds = [SongSection.Kind](repeating: .verse, count: segs.count)
        var bridgeUsed = false
        for i in segs.indices {
            let c = cluster[i]
            let t = bars[segs[i].a]
            if c == chorusCluster { kinds[i] = .chorus; continue }
            if repeated.contains(c) {
                let len = segs[i].b - segs[i].a
                if len <= 8, i + 1 < segs.count, cluster[i + 1] == chorusCluster, occurrences[c]! >= 2,
                   cluster.enumerated().filter({ $0.element == c }).allSatisfy({ $0.offset + 1 < segs.count && cluster[$0.offset + 1] == chorusCluster }) {
                    kinds[i] = .preChorus
                } else {
                    kinds[i] = .verse
                }
                continue
            }
            // a one-off section
            if drums[i] < -1.0 && i > 0 && i < segs.count - 1 { kinds[i] = .breakdown }
            else if t > 0.4 * duration && !bridgeUsed { kinds[i] = .bridge; bridgeUsed = true }
            else if t > 0.4 * duration { kinds[i] = .instrumental }
            else { kinds[i] = .verse }
        }
        // intro and outro
        var introEnd: Double? = nil, outroStart: Double? = nil
        if let ib = introBar, ib < n {
            introEnd = bars[min(ib, n - 1)]
            for i in segs.indices where segs[i].a < ib { kinds[i] = .intro }
        } else if segs.count >= 3, occurrences[cluster[0]] == 1, segs[0].b - segs[0].a <= 16, bars[segs[0].b] <= 0.25 * duration, energy[0] < -0.3 {
            introEnd = bars[segs[0].b]
            kinds[0] = .intro
        }
        if let ob = outroBar, ob < n, starts.contains(ob) {
            outroStart = bars[ob]
            for i in segs.indices where segs[i].a >= ob { kinds[i] = .outro }
        } else if segs.count >= 3, let last = segs.last, occurrences[cluster[segs.count - 1]] == 1, last.b - last.a <= 16,
                  bars[last.a] >= 0.75 * duration, energy[segs.count - 1] < -0.3 {
            outroStart = bars[last.a]
            kinds[segs.count - 1] = .outro
        }
        // an intro or outro is one section
        var sections: [SongSection] = []
        for i in segs.indices {
            if let last = sections.last, last.kind == kinds[i], kinds[i] == .intro || kinds[i] == .outro { continue }
            sections.append(SongSection(start: bars[segs[i].a], kind: kinds[i]))
        }
        return (sections, introEnd, outroStart)
    }
}
