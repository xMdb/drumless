import Foundation

// MARK: - Constant-tempo grid analysis (DJ-software style)

/// One constant tempo and a phase anchor for a list of tracked beat times, the way DJ software
/// builds a beatgrid (Mixxx, rekordbox, Traktor: one BPM for the track, one anchor, tempo rounded to
/// a whole BPM when the measurement allows it, anchor on the average phase of the beats that fit).
public struct ConstantGridEstimate: Equatable, Sendable {
    /// Seconds per beat (of the rounded BPM when `snapped`).
    public var period: Double
    /// Time of a beat on the grid (seconds).
    public var origin: Double
    public var minBPM: Double
    public var maxBPM: Double
    /// Beats covered by the constant stretch the tempo was measured on.
    public var regionBeats: Int
    public var regionStart: Double
    public var regionEnd: Double
    /// The tempo was rounded to a whole / simple fractional BPM.
    public var snapped: Bool
    /// RMS distance (seconds) of the stretch's beats from the grid.
    public var rms: Double
    /// The whole stretch keeps one tempo (false: the tempo has moved; this describes the newest part).
    public var constant: Bool = true
    /// Standard error of the beat length (seconds).
    public var periodSE: Double = 0
    public var bpm: Double { 60 / period }
    public var span: Double { regionEnd - regionStart }
}

public enum ConstantGridAnalyzer {
    public static let maxPhaseError = 0.025
    /// Widest measurement window (BPM) in which rounding to a whole BPM is trusted.
    public static var wholeBPMWindow = 0.25

    /// Mixxx's BPM rounding: the simplest value (whole, half, 1.5-multiple, third, twelfth BPM)
    /// strictly inside (minBPM, maxBPM); otherwise the centre.
    public static func roundBPM(min lo: Double, center: Double, max hi: Double) -> (bpm: Double, snapped: Bool) {
        guard lo.isFinite, hi.isFinite, center.isFinite, lo < hi else { return (center, false) }
        func trySnap(_ fraction: Double) -> Double? {
            let v = (center * fraction).rounded() / fraction
            return (v > lo && v < hi) ? v : nil
        }
        if let v = trySnap(1) { return (v, true) }
        if center < 85, let v = trySnap(2) { return (v, true) }
        if center > 127, let v = trySnap(2.0 / 3.0) { return (v, true) }
        if let v = trySnap(3) { return (v, true) }
        if let v = trySnap(12) { return (v, true) }
        return (center, false)
    }

    /// Shift `origin` by the mean offset of the beats within 25 ms of the grid.
    public static func adjustPhase(origin: Double, period: Double, beats: [Double]) -> Double {
        var sum = 0.0, count = 0
        for t in beats {
            var off = (t - origin).truncatingRemainder(dividingBy: period)
            if off < 0 { off += period }
            if off > period / 2 { off -= period }
            if abs(off) < maxPhaseError { sum += off; count += 1 }
        }
        return count > 0 ? origin + sum / Double(count) : origin
    }

    /// The constant grid for beat times `b` (seconds, ascending).
    ///
    /// Live beat detections are noisier than a DJ program's whole-file analysis, so instead of
    /// Mixxx's strict 25 ms stretches this numbers the beats (median beat length, off-beat
    /// detections skipped), fits beat time against beat number by robust least squares (outliers
    /// beyond 3 robust sigmas rejected), and takes the tempo's error window from the fit's
    /// standard error. The tempo counts as constant when the newest half of the beats agrees with
    /// the whole within the errors; otherwise the estimate describes that newest half.
    public static func estimate(_ b: [Double], minRegionBeats: Int = 16) -> ConstantGridEstimate? {
        guard let whole = fit(b, minBeats: minRegionBeats) else { return nil }
        if whole.k.count >= 2 * minRegionBeats, let lastK = whole.k.last, let firstK = whole.k.first {
            let half = (firstK + lastK) / 2
            let tail = zip(whole.k, whole.t).filter { $0.0 >= half }.map { $0.1 }
            if let recent = fit(tail, minBeats: minRegionBeats) {
                let tol = 3 * (whole.se * whole.se + recent.se * recent.se).squareRoot() + 0.0004 * whole.period
                if abs(recent.period - whole.period) > tol { return finish(recent, constant: false) }
            }
        }
        return finish(whole, constant: true)
    }

    struct LineFit { var period: Double; var origin: Double; var se: Double; var sigma: Double; var k: [Double]; var t: [Double] }

    static func fit(_ b: [Double], minBeats: Int) -> LineFit? {
        guard b.count >= max(4, minBeats) else { return nil }
        let diffs = zip(b.dropFirst(), b).map { $0 - $1 }.filter { $0 > 0.2 && $0 < 2.0 }
        guard diffs.count >= 3 else { return nil }
        var p = BeatTracker.median(diffs)
        var singles: [Double] = []
        for d in diffs { let k = max(1, (d / p).rounded()); if abs(d / k / p - 1) < 0.15 { singles.append(d / k) } }
        if singles.count >= 3 { p = BeatTracker.median(singles) }
        // number the beats, starting at the first beat followed by two whole-beat intervals (so an
        // off-beat detection can't become the reference); detections between beats are skipped
        func whole(_ d: Double) -> Bool { let r = d / p; return r >= 0.7 && abs(r - r.rounded()) < 0.2 }
        var s0 = 0
        while s0 + 2 < b.count && !(whole(b[s0 + 1] - b[s0]) && whole(b[s0 + 2] - b[s0 + 1])) { s0 += 1 }
        guard s0 + 2 < b.count else { return nil }
        var ks: [Double] = [0], ts: [Double] = [b[s0]]
        var lastT = b[s0], lastK = 0.0
        for t in b[(s0 + 1)...] {
            let r = (t - lastT) / p
            let k = r.rounded()
            if k < 1 || abs(r - k) > 0.3 { continue }
            lastK += k; lastT = t
            ks.append(lastK); ts.append(t)
        }
        guard ks.count >= max(4, minBeats) else { return nil }
        // robust line: start from the median period and median phase (one stray detection can't
        // pull it), then alternate rejecting points beyond 3 MADs (≥ 20 ms) and least squares
        var x = ks, y = ts
        var line = (intercept: BeatTracker.median(zip(ks, ts).map { $1 - p * $0 }), slope: p)
        var kept = -1
        for _ in 0..<4 {
            let res = (0..<ks.count).map { ts[$0] - (line.intercept + line.slope * ks[$0]) }
            let med = BeatTracker.median(res)
            let mad = BeatTracker.median(res.map { abs($0 - med) })
            let limit = max(0.02, 3 * 1.4826 * mad)
            var nx: [Double] = [], ny: [Double] = []
            for i in 0..<ks.count where abs(res[i]) <= limit { nx.append(ks[i]); ny.append(ts[i]) }
            if nx.count < max(4, minBeats) {
                if kept < 0 { line = MetronomeBuilder.lineFit(x, y) }   // too few to reject any: plain least squares
                break
            }
            x = nx; y = ny
            line = MetronomeBuilder.lineFit(x, y)
            if nx.count == kept { break }
            kept = nx.count
        }
        guard line.slope > 60.0 / 240, line.slope < 60.0 / 40 else { return nil }
        let n = Double(x.count)
        let mx = x.reduce(0, +) / n
        var sxx = 0.0, ssr = 0.0
        for i in 0..<x.count {
            sxx += (x[i] - mx) * (x[i] - mx)
            let r = y[i] - (line.intercept + line.slope * x[i]); ssr += r * r
        }
        let sigma = (ssr / max(1, n - 2)).squareRoot()
        let se = sxx > 0 ? max(sigma, 0.004) / sxx.squareRoot() : line.slope
        return LineFit(period: line.slope, origin: line.intercept, se: se, sigma: sigma, k: x, t: y)
    }

    static func finish(_ f: LineFit, constant: Bool) -> ConstantGridEstimate {
        let length = f.period
        let half = max(2.5 * f.se, 1e-6)
        let lo = 60 / (length + half), hi = 60 / (length - half)
        var bpm = 60 / length, snapped = false
        if hi - lo <= wholeBPMWindow {
            // the whole BPM must lie inside the ±2.5σ window and within 1.5σ of the measurement
            let r = roundBPM(min: lo, center: bpm, max: hi)
            let sigmaBPM = (hi - lo) / 5
            if r.snapped && abs(r.bpm - r.bpm.rounded()) < 1e-9 && abs(r.bpm - bpm) <= 1.5 * sigmaBPM { bpm = r.bpm; snapped = true }
        }
        let period = 60 / bpm
        let first = f.t.first ?? f.origin, last = f.t.last ?? f.origin
        // anchor: least-squares phase for the chosen period
        var acc = 0.0
        for t in f.t {
            var off = (t - first).truncatingRemainder(dividingBy: period)
            if off > period / 2 { off -= period } else if off < -period / 2 { off += period }
            acc += off
        }
        let origin = first + acc / Double(max(1, f.t.count))
        return ConstantGridEstimate(period: period, origin: origin, minBPM: lo, maxBPM: hi, regionBeats: f.t.count,
                                    regionStart: first, regionEnd: last, snapped: snapped, rms: f.sigma, constant: constant, periodSE: f.se)
    }
}

// MARK: - Tempo knowledge from outside the audio

/// A song's verified beatgrid, saved after it has been confirmed over a long stretch of the song.
public struct CachedTempo: Codable, Equatable, Sendable {
    public var bpm: Double
    /// Time of the first downbeat, in seconds after the song's first audible sample (0 ≤ x < one bar).
    public var firstDownbeat: Double
    public var beatsPerBar: Int
    public var savedAt: Date
    public init(bpm: Double, firstDownbeat: Double, beatsPerBar: Int = 4, savedAt: Date = Date()) {
        self.bpm = bpm; self.firstDownbeat = firstDownbeat; self.beatsPerBar = beatsPerBar; self.savedAt = savedAt
    }
    public var period: Double { 60 / bpm }
}

/// What is known about a song's tempo before listening.
public enum TempoPrior: Equatable, Sendable {
    /// Only the BPM (e.g. from Deezer, or a cached grid when the song isn't played from its start).
    case bpm(Double)
    /// A verified grid: the click can start with the song's first beat.
    case grid(CachedTempo)
    public var bpm: Double {
        switch self { case .bpm(let b): return b; case .grid(let g): return g.bpm }
    }
}

/// Verified beatgrids per song, stored as JSON (Application Support/Drumless/tempos.json).
public final class TempoCache: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var entries: [String: CachedTempo] = [:]

    public init(directory: URL) {
        url = directory.appendingPathComponent("tempos.json")
        if let d = try? Data(contentsOf: url), let e = try? JSONDecoder().decode([String: CachedTempo].self, from: d) {
            entries = e
        }
    }

    public static func key(persistentID: String?, title: String, artist: String, duration: Double) -> String {
        if let p = persistentID, !p.isEmpty { return "pid:" + p }
        return "meta:\(title.lowercased())|\(artist.lowercased())|\(Int(duration.rounded()))"
    }

    public func get(_ key: String) -> CachedTempo? { lock.lock(); defer { lock.unlock() }; return entries[key] }

    public func set(_ key: String, _ t: CachedTempo) {
        lock.lock()
        entries[key] = t
        let snapshot = entries
        lock.unlock()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(snapshot) { try? d.write(to: url, options: .atomic) }
    }

    public func removeAll() {
        lock.lock(); entries = [:]; lock.unlock()
        try? FileManager.default.removeItem(at: url)
    }

    public var count: Int { lock.lock(); defer { lock.unlock() }; return entries.count }
}

// MARK: - The live click grid

/// Turns repeated whole-song tempo analyses into the click grid for live mode.
///
/// * listening   — nothing is played until the beat is clear (a steady stretch of 8+ beats, or 4
///                 beats matching a known BPM).
/// * provisional — the click plays; the tempo may still be refined by tiny amounts as more of the
///                 song is heard (shown as "≈ 128").
/// * final       — the tempo is fixed for the rest of the song and never changes. "Follow the
///                 song" only nudges the phase if a band drifts more than ~22 ms off the click.
///                 A cached, verified grid starts here directly, from the song's first beat.
///
/// Beats before `freezeBefore` (just ahead of what is being heard) never move, so nothing audible
/// can jump.
public final class SongGridLock {
    public enum State: Equatable, Sendable { case listening, provisional, final }

    public private(set) var state: State = .listening
    public private(set) var period: Double = 0
    /// Click beat times (seconds of stream time), ascending.
    public private(set) var grid: [Double] = []
    public private(set) var frozenCount = 0
    public private(set) var revision = 0
    public private(set) var relocks = 0
    public private(set) var endTime: Double?
    /// The grid came from the tempo cache.
    public private(set) var fromCache = false
    /// The grid has matched the song for a long stretch (≥ 30 s): safe to cache.
    public private(set) var verified = false
    public private(set) var lastEstimate: ConstantGridEstimate?
    /// BPM known before listening (Deezer / cache); helps the first lock.
    public var priorBPM: Double?
    /// The latest whole-song tempo reading of the analysis, and whether the last three agree (≤ 1 %).
    public private(set) var analysisTempo: Double?
    public private(set) var analysisTempoStable = false
    private var tempoReadings: [Double] = []
    public func noteAnalysisTempo(_ bpm: Double) {
        tempoReadings.append(bpm)
        if tempoReadings.count > 3 { tempoReadings.removeFirst() }
        analysisTempo = bpm
        analysisTempoStable = tempoReadings.count == 3 && (tempoReadings.max()! / tempoReadings.min()! - 1) < 0.01
    }
    /// Seconds of audio ahead of the capture head that the grid extends to.
    public var ahead = 3.0

    private var pendingShift = 0.0        // phase nudge still to spread over coming beats
    private var shiftPerBeat = 0.002      // how much of it each beat may take (2 ms: inaudible)
    private var stateSince = 0.0
    private var driftStrikes = 0
    private var changeStrikes = 0
    private var cacheChecked = false
    private var gridStart: Double = 0
    /// Beats before this belong to an earlier grid (before a re-lock) and aren't used for tracking.
    private var trackFrom: Double = -Double.infinity

    public init() {}

    public var bpm: Double? { state == .listening || period <= 0 ? nil : 60 / period }

    /// Index of the grid beat nearest to `t` (grid indices never change once a beat exists).
    public func nearestGridIndex(_ t: Double) -> Int? { nearestIndex(t) }

    /// The click runs at the tempo known before listening (or a half / double of it).
    private var priorConfirmed: Bool {
        guard let pb = priorBPM, period > 0 else { return false }
        return Self.octaveVariants(pb).prefix(3).contains { abs($0 / (60 / period) - 1) < 0.02 }
    }
    /// Something looks off (possible drift or tempo change): analyse more often than usual.
    public var wantsFrequentAnalysis: Bool { changeStrikes > 0 || driftStrikes > 0 }

    public func reset() {
        state = .listening; period = 0; grid = []; frozenCount = 0; relocks = 0; endTime = nil
        fromCache = false; verified = false; lastEstimate = nil; pendingShift = 0; shiftPerBeat = 0.002; driftStrikes = 0
        changeStrikes = 0; cacheChecked = false; trackFrom = -.infinity
        tempoReadings = []; analysisTempo = nil; analysisTempoStable = false
        revision += 1
    }

    /// Start from a verified grid: beats at firstBeat + k·period (none before `songStart`).
    public func startFromCache(period p: Double, firstBeat: Double, songStart: Double, head: Double, freezeBefore: Double) {
        period = p
        state = .final
        fromCache = true
        verified = true
        stateSince = head
        gridStart = songStart - 0.02
        var t = firstBeat
        while t - p >= gridStart { t -= p }
        grid = [t]
        frozenCount = 0
        extend(head: head)
        freeze(before: freezeBefore)
        revision += 1
    }

    public func setEnd(_ t: Double) {
        endTime = t
        let n = grid.firstIndex(where: { $0 >= t }) ?? grid.count
        if n != grid.count { grid.removeSubrange(n...); frozenCount = min(frozenCount, n); revision += 1 }
    }

    /// Keep the grid ahead of the capture head and freeze what is about to be heard (cheap; call often).
    @discardableResult
    public func tick(head: Double, freezeBefore: Double) -> Bool {
        let before = grid.count
        freeze(before: freezeBefore)
        extend(head: head)
        if grid.count != before { revision += 1; return true }
        return false
    }

    /// Feed the latest whole-song analysis: tracked beats (seconds) up to the capture head.
    @discardableResult
    public func update(beats b: [Double], head: Double, freezeBefore: Double, follow: Bool) -> Bool {
        let rev = revision
        freeze(before: freezeBefore)
        let est = ConstantGridAnalyzer.estimate(b, minRegionBeats: 8)
        lastEstimate = est
        switch state {
        case .listening: acquire(b, est, head)
        case .provisional:
            if !finalize(b, est, head) {
                trackSmooth(b, head)
            }
        case .final: monitor(b, head, follow)
        }
        extend(head: head)
        if revision != rev { return true }
        return false
    }

    // MARK: internals

    private func freeze(before t: Double) {
        while frozenCount < grid.count && grid[frozenCount] < t { frozenCount += 1 }
    }

    private func extend(head: Double) {
        guard state != .listening, period > 0, let last = grid.last else { return }
        var t = last
        let limit = head + ahead
        var added = false
        while true {
            var step = period
            if pendingShift != 0 {
                let s = max(-shiftPerBeat, min(shiftPerBeat, pendingShift))   // 2 ms per beat: inaudible
                if abs(pendingShift) <= shiftPerBeat { shiftPerBeat = 0.002 }
                step += s
                pendingShift -= s
                if abs(pendingShift) < 1e-6 { pendingShift = 0 }
            }
            t += step
            if t > limit { pendingShift += step - period; break }   // keep the unused part
            if let e = endTime, t >= e { break }
            grid.append(t)
            added = true
        }
        if added { revision += 1 }
    }

    /// Replace everything after the frozen beats by the grid origin + k·p.
    private func rebuild(period p: Double, origin: Double) {
        period = p
        pendingShift = 0
        grid.removeSubrange(frozenCount...)
        let after = (grid.last ?? (gridStart - p)) + 0.5 * p
        let k = ((after - origin) / p).rounded(.up)
        var t = origin + k * p
        if grid.isEmpty { while t - p >= gridStart { t -= p } }
        grid.append(t)
        revision += 1
    }

    /// Regenerate the beats after the frozen ones with the current period, spreading `pendingShift`
    /// (≤ 2 ms per beat), so corrections take effect right after what is about to be heard.
    private func retail(head: Double) {
        guard frozenCount > 0 else { return }
        if frozenCount < grid.count { grid.removeSubrange(frozenCount...); revision += 1 }
        extend(head: head)
    }

    /// Move to period `p` and the phase of `origin` without a jump: the beats after the frozen ones
    /// continue from the last frozen beat and the phase difference is spread over the next beats.
    private func glide(period p: Double, origin: Double, head: Double) {
        guard frozenCount > 0, let last = grid.prefix(frozenCount).last else { rebuild(period: p, origin: origin); return }
        period = p
        let next = last + p
        let d = Self.offset(of: origin, period: p, from: next)
        pendingShift = max(-0.04, min(0.04, d))
        shiftPerBeat = 0.002
        retail(head: head)
        if frozenCount == grid.count { extend(head: head) }
    }

    /// Re-lock to a new tempo/phase without breaking the count: the next beat comes one new
    /// period after the last frozen one and the phase difference is taken up over about four beats
    /// (a real tempo change, so a quick move is wanted, but never an extra or a missing beat).
    private func relockRebuild(period p: Double, origin: Double, head: Double) {
        if frozenCount > 0, let last = grid.prefix(frozenCount).last {
            period = p
            grid.removeSubrange(frozenCount...)
            let d = Self.offset(of: origin, period: p, from: last + p)
            pendingShift = d
            shiftPerBeat = max(0.002, abs(d) / 4)
            revision += 1
            extend(head: head)
        } else {
            rebuild(period: p, origin: origin)
        }
        trackFrom = (grid.first(where: { $0 > head - 1 }) ?? (grid.last ?? head)) - 0.25 * p
    }

    private static func octaveVariants(_ bpm: Double) -> [Double] { [bpm, bpm * 2, bpm / 2, bpm * 1.5, bpm / 1.5] }

    private func acquire(_ b: [Double], _ est: ConstantGridEstimate?, _ head: Double) {
        if let prior = priorBPM, b.count >= 4 {
            // a known BPM: lock as soon as a few beats confirm it (picking its octave from the beats)
            let recent = Array(b.suffix(10))
            let intervals = zip(recent.dropFirst(), recent).map { $0 - $1 }
            let med = BeatTracker.median(intervals)
            if med > 0, let p = Self.octaveVariants(prior).map({ 60 / $0 }).min(by: { abs($0 - med) < abs($1 - med) }),
               abs(p / med - 1) < 0.1 {
                // phase: circular mean of the recent beats
                var sx = 0.0, sy = 0.0
                for t in recent { let a = 2 * Double.pi * t / p; sx += cos(a); sy += sin(a) }
                let phase = atan2(sy, sx) / (2 * Double.pi) * p
                var origin = phase
                origin = ConstantGridAnalyzer.adjustPhase(origin: origin, period: p, beats: recent)
                let fits = recent.filter { t in
                    var o = (t - origin).truncatingRemainder(dividingBy: p); if o < 0 { o += p }; if o > p / 2 { o -= p }
                    return abs(o) < 0.12 * p
                }.count
                if fits >= 4 && Double(fits) >= 0.7 * Double(recent.count) {
                    gridStart = (b.first ?? 0) - 0.5 * p
                    state = .provisional
                    stateSince = head
                    rebuild(period: p, origin: origin)
                    return
                }
            }
        }
        // no prior: lock once the beats pin the tempo down (drift < 12 ms over the next 4 s): after
        // 8 beats, or after 6 when they are very regular (a studio tempo), so the click starts sooner
        let quick = est == nil ? ConstantGridAnalyzer.estimate(b, minRegionBeats: 6) : nil
        let normalOK = est.map { e in e.regionBeats >= 8 && e.span >= 3.5 && e.rms <= 0.035 && e.periodSE * (4 / e.period) < 0.012 } ?? false
        var quickOK = quick.map { e in e.regionBeats >= 6 && e.span >= 2.4 && e.rms <= 0.015 && e.periodSE * (4 / e.period) < 0.012 } ?? false
        // the song's tempo has read the same over the last three analyses (1.5 s): six beats that
        // fit it reasonably are enough to start
        if !quickOK && !normalOK, analysisTempoStable, let e = est ?? quick, let a = analysisTempo,
           abs(60 / e.period / a - 1) < 0.01, e.regionBeats >= 6, e.span >= 2.4, e.rms <= 0.03, e.periodSE * (4 / e.period) < 0.02 {
            quickOK = true
        }
        if let e = normalOK ? est : (quickOK ? quick : nil) {
            gridStart = e.regionStart - 0.5 * e.period
            state = .provisional
            stateSince = head
            rebuild(period: e.period, origin: e.origin)
        }
    }

    /// The estimate's tempo expressed at the click's current octave (nil if it isn't the same tempo).
    private func sameTempo(_ e: ConstantGridEstimate) -> Double? {
        guard period > 0 else { return e.period }
        let v = Self.octaveVariants(60 / e.period).map { 60 / $0 }.min(by: { abs($0 / period - 1) < abs($1 / period - 1) })!
        return abs(v / period - 1) < 0.03 ? v : nil
    }

    /// Phase for period `p` that keeps the click where it is unless the beats sit consistently
    /// (within 25 ms) to one side of it — off-beats and fills can't drag it away.
    private func keptPhase(period p: Double, beats: [Double]) -> Double {
        let ref = grid.last ?? (beats.last ?? 0)
        return ConstantGridAnalyzer.adjustPhase(origin: ref, period: p, beats: beats)
    }

    /// Provisional → final once the tempo is measured precisely enough: a whole BPM that the
    /// measurement singles out, or a window narrower than 0.15 BPM.
    private func finalize(_ b: [Double], _ est: ConstantGridEstimate?, _ head: Double) -> Bool {
        guard let e = est, e.constant, let p0 = sameTempo(e), e.regionEnd >= (b.last ?? 0) - 3 else { return false }
        let window = e.maxBPM - e.minBPM
        var ok = e.regionBeats >= 24 && e.span >= 10 && (e.snapped || window <= 0.08)
        if !ok, let prior = priorBPM, e.regionBeats >= 16, e.snapped {
            ok = Self.octaveVariants(prior).contains { abs($0 - 60 / e.period) < 0.05 }
        }
        if !ok && head - stateSince >= 45 && e.regionBeats >= 24 && window <= 0.2 { ok = true }
        guard ok else { return false }
        let recent = b.filter { $0 > head - 20 }
        state = .final
        stateSince = head
        glide(period: p0, origin: keptPhase(period: p0, beats: recent), head: head)
        return true
    }

    /// While provisional: follow the improving measurement in steps too small to hear.
    private func refine(_ b: [Double], _ est: ConstantGridEstimate?, _ head: Double) {
        guard let e = est, e.regionBeats >= 12, e.regionEnd >= (b.last ?? 0) - 3, let p = sameTempo(e) else { return }
        let recent = b.filter { $0 > head - 12 }
        let origin = keptPhase(period: p, beats: recent)
        let phaseOff = Self.offset(of: origin, period: p, from: grid.last ?? origin)
        // keeping the current tempo would drift more than 4 ms over the next ~8 beats
        if abs(p - period) * 8 > 0.004 || abs(phaseOff) > 0.006 {
            glide(period: p, origin: origin, head: head)
        }
    }

    private static func offset(of t: Double, period p: Double, from ref: Double) -> Double {
        var o = (t - ref).truncatingRemainder(dividingBy: p)
        if o < 0 { o += p }
        if o > p / 2 { o -= p }
        return o
    }

    private func nearestIndex(_ t: Double) -> Int? {
        if grid.isEmpty { return nil }
        var lo = 0, hi = grid.count
        while lo < hi { let m = (lo + hi) / 2; if grid[m] < t { lo = m + 1 } else { hi = m } }
        var best = min(lo, grid.count - 1)
        if lo > 0 && abs(grid[lo - 1] - t) < abs(grid[best] - t) { best = lo - 1 }
        return best
    }

    private func nearest(_ t: Double) -> Double? {
        if grid.isEmpty { return nil }
        var lo = 0, hi = grid.count
        while lo < hi { let m = (lo + hi) / 2; if grid[m] < t { lo = m + 1 } else { hi = m } }
        var best = min(lo, grid.count - 1)
        if lo > 0 && abs(grid[lo - 1] - t) < abs(grid[best] - t) { best = lo - 1 }
        return grid[best]
    }

    /// While provisional: follow the band continuously. A fitted curve t(j) through the recent beats
    /// (against the click's own beat numbers j) predicts where beat j really falls — a long straight
    /// line for a steady band, a local quadratic when the tempo is clearly moving. Tempo and phase are
    /// corrected only by statistically significant amounts, in steps too small to hear, and the fit
    /// doesn't depend on the click's own timing, so corrections never wind up.
    private func trackSmooth(_ b: [Double], _ head: Double, strict: Bool = false) {
        guard period > 0, frozenCount > 0 || !grid.isEmpty else { return }
        let jf = max(0, min(frozenCount, grid.count) - 1)
        let gf = grid[jf]
        let recent = b.filter { $0 > max(head - 40, trackFrom) && $0 < head - 0.4 }
        var x: [Double] = [], y: [Double] = []
        for t in recent.suffix(96) {
            guard let j = nearestIndex(t), abs(t - grid[j]) < 0.2 * period else { continue }
            x.append(Double(j - jf)); y.append(t)
        }
        guard x.count >= 8 else { return }
        let settling = !strict && head - stateSince < 10
        var est = GridMath.robustPolyFit(x: x, y: y, weights: nil, degree: 1)
        if x.count >= 16 {
            let n = min(64, x.count)
            let tLast = y.last!
            let w = y.suffix(n).map { pow(0.5, (tLast - $0) / 16) }
            if let q = GridMath.robustPolyFit(x: Array(x.suffix(n)), y: Array(y.suffix(n)), weights: w, degree: 2),
               abs(q.curvature) > 3 * q.curvatureSE {
                est = q
            }
        }
        guard let f = est else { return }
        // final + follow: only clearly significant differences (4 standard errors) and small steps
        let gate = strict ? 4.0 : (settling ? 1.0 : 2.5)
        let dP = f.slope - period
        if abs(dP) > max((strict ? 0.0008 : 0.00015) * period, gate * f.slopeSE) && abs(dP) < 0.05 * period {
            let cap = strict ? 0.002 : (settling ? 0.006 : 0.003)
            period += max(-cap * period, min(cap * period, dP))
        }
        let e = f.value - gf
        if abs(e) > max(strict ? 0.012 : (settling ? 0.005 : 0.007), gate * f.valueSE) && abs(e) < 0.17 * period {
            let cap = settling ? 0.012 : 0.008
            pendingShift = max(-cap, min(cap, 0.5 * e))
        }
        retail(head: head)
    }

    private func monitor(_ b: [Double], _ head: Double, _ follow: Bool) {
        let recent = b.filter { $0 > head - 12 && $0 < head - 0.4 }
        var res: [Double] = []
        for t in recent { if let g = nearest(t), abs(t - g) < 0.2 * period { res.append(t - g) } }
        let inlierFraction = recent.isEmpty ? 1 : Double(res.count) / Double(recent.count)
        let med = res.count >= 8 ? BeatTracker.median(res) : 0
        // a cached grid that doesn't match this playback (other version, odd start) is dropped
        if fromCache && !cacheChecked && head - stateSince > 4 && recent.count >= 6 {
            cacheChecked = true
            let tight = recent.filter { t in nearest(t).map { abs(t - $0) < 0.12 * period } ?? false }.count
            if Double(tight) < 0.6 * Double(recent.count) || abs(med) > 0.04 {
                fromCache = false
                verified = false
                state = .provisional
                stateSince = head
                let fresh = b.filter { $0 > head - 8 }
                if let e = ConstantGridAnalyzer.estimate(fresh, minRegionBeats: 8) ?? lastEstimate {
                    relockRebuild(period: e.period, origin: e.origin, head: head)
                }
                return
            }
        }
        if !verified && head - stateSince >= 30 && recent.count >= 16 && inlierFraction >= 0.8 && abs(med) <= 0.02 {
            verified = true
        }
        // the tempo keeps getting more precise as more of the song is heard: refine by amounts far
        // too small to hear (< 0.1 %), keeping the phase
        if let e = lastEstimate, e.constant, e.regionBeats >= 32, changeStrikes == 0, let p = sameTempo(e) {
            let d = p - period
            let wholeBPM = abs(60 / period - (60 / period).rounded()) < 1e-9
            // a whole-BPM lock only changes if the measurement rules that BPM out (> 4 standard errors);
            // any other lock gets more precise in steps far too small to hear
            let wrongSnap = abs(d) > 4 * e.periodSE && abs(d) < 0.004 * period
            let tiny = !wholeBPM && abs(d) > 2.5 * e.periodSE && abs(d) < 0.001 * period
            if (tiny || wrongSnap) && !(e.snapped && abs(60 / period - 60 / p) < 1e-9) {
                glide(period: p, origin: keptPhase(period: p, beats: b.filter { $0 > head - 20 }), head: head)
            }
        }
        if follow { trackSmooth(b, head, strict: true) }
        // a real tempo change: the beats stop fitting the click closely, and the newest ones agree on
        // another tempo (an off-beat stretch or a double-time feel is not a change)
        let close = b.filter { $0 > head - 8 && $0 < head - 0.4 }
        var fit = 0
        for t in close { if let g = nearest(t), abs(t - g) < 0.12 * period { fit += 1 } }
        if close.count >= 10 && Double(fit) < 0.45 * Double(close.count) { changeStrikes += 1 } else { changeStrikes = 0 }
        // a breakdown, a fill or a half-time bridge often stops fitting for a few seconds: only a
        // sustained change (4 s, or 8 s when the tempo was known in advance) to a tempo that the
        // newest beats fit well re-locks
        let needed = priorConfirmed ? 16 : 8
        if changeStrikes >= needed, let e = ConstantGridAnalyzer.estimate(b.filter { $0 > head - 8 }, minRegionBeats: 12),
           e.constant, e.rms <= 0.03 {
            let ratio = e.period / period
            let octave = Self.octaveVariants(1).contains { abs(ratio / $0 - 1) < 0.04 }
            let newFit = close.filter { t in abs(Self.offset(of: t, period: e.period, from: e.origin)) < 0.12 * e.period }.count
            if !octave && abs(ratio - 1) > 0.04 && Double(newFit) >= 0.75 * Double(close.count) {
                relocks += 1
                changeStrikes = 0
                driftStrikes = 0
                verified = false
                fromCache = false
                state = .provisional
                stateSince = head
                relockRebuild(period: e.period, origin: e.origin, head: head)
            }
        }
    }
}

// MARK: - fitting helpers

enum GridMath {
    struct PolyEstimate { var value: Double; var valueSE: Double; var slope: Double; var slopeSE: Double; var curvature: Double; var curvatureSE: Double }

    /// Weighted least squares y = a + b x (+ c x²): value and slope at x = 0 with standard errors.
    static func polyFit(x: [Double], y: [Double], weights: [Double]?, degree: Int) -> PolyEstimate? {
        let n = x.count
        let m = degree + 1
        guard n >= m + 3 else { return nil }
        let w = weights ?? [Double](repeating: 1, count: n)
        var A = [Double](repeating: 0, count: m * m), r = [Double](repeating: 0, count: m)
        for i in 0..<n {
            var pw = [Double](repeating: 1, count: m)
            for k in 1..<m { pw[k] = pw[k - 1] * x[i] }
            for a in 0..<m {
                r[a] += w[i] * pw[a] * y[i]
                for c in 0..<m { A[a * m + c] += w[i] * pw[a] * pw[c] }
            }
        }
        guard let inv = invert(A, m) else { return nil }
        var c = [Double](repeating: 0, count: m)
        for a in 0..<m { for k in 0..<m { c[a] += inv[a * m + k] * r[k] } }
        var ssr = 0.0, sw = 0.0, sw2 = 0.0
        for i in 0..<n {
            var f = 0.0, pw = 1.0
            for k in 0..<m { f += c[k] * pw; pw *= x[i] }
            ssr += w[i] * (y[i] - f) * (y[i] - f); sw += w[i]; sw2 += w[i] * w[i]
        }
        let neff = sw * sw / sw2
        let s2 = ssr / sw * neff / max(1, neff - Double(m))
        let scale = s2 * sw / neff
        func se(_ k: Int) -> Double { (max(0, inv[k * m + k]) * scale).squareRoot() }
        return PolyEstimate(value: c[0], valueSE: se(0), slope: c[1], slopeSE: se(1),
                            curvature: m > 2 ? c[2] : 0, curvatureSE: m > 2 ? se(2) : .infinity)
    }

    /// polyFit without outliers (beyond 3 robust sigmas, at least 12 ms).
    static func robustPolyFit(x: [Double], y: [Double], weights: [Double]?, degree: Int) -> PolyEstimate? {
        var xs = x, ys = y, ws = weights
        var est = polyFit(x: xs, y: ys, weights: ws, degree: degree)
        for _ in 0..<2 {
            guard let e = est else { return nil }
            let res = (0..<xs.count).map { ys[$0] - (e.value + e.slope * xs[$0] + e.curvature * xs[$0] * xs[$0]) }
            let med = BeatTracker.median(res)
            let mad = BeatTracker.median(res.map { abs($0 - med) })
            let limit = max(0.012, 3 * 1.4826 * mad)
            var nx: [Double] = [], ny: [Double] = [], nw: [Double] = []
            for i in 0..<xs.count where abs(res[i]) <= limit {
                nx.append(xs[i]); ny.append(ys[i]); if let w = ws { nw.append(w[i]) }
            }
            if nx.count == xs.count || nx.count < degree + 4 { break }
            xs = nx; ys = ny; ws = ws == nil ? nil : nw
            est = polyFit(x: xs, y: ys, weights: ws, degree: degree)
        }
        return est
    }

    private static func invert(_ a: [Double], _ n: Int) -> [Double]? {
        var m = a, inv = [Double](repeating: 0, count: n * n)
        for i in 0..<n { inv[i * n + i] = 1 }
        for col in 0..<n {
            var piv = col
            for r in col..<n where abs(m[r * n + col]) > abs(m[piv * n + col]) { piv = r }
            if abs(m[piv * n + col]) < 1e-12 { return nil }
            if piv != col { for k in 0..<n { m.swapAt(piv * n + k, col * n + k); inv.swapAt(piv * n + k, col * n + k) } }
            let d = m[col * n + col]
            for k in 0..<n { m[col * n + k] /= d; inv[col * n + k] /= d }
            for r in 0..<n where r != col {
                let f = m[r * n + col]
                if f == 0 { continue }
                for k in 0..<n { m[r * n + k] -= f * m[col * n + k]; inv[r * n + k] -= f * inv[col * n + k] }
            }
        }
        return inv
    }
}

/// Tempos you set for a song yourself, and the online databases' answers (cached for 30 days,
/// "not found" included, so a song isn't looked up again every time it plays).
public final class SongTempoStore: @unchecked Sendable {
    public struct Online: Codable, Equatable, Sendable {
        public var bpm: Double?
        public var sources: [String]
        public var confirmed: Bool
        public var at: Date
        public init(bpm: Double?, sources: [String], confirmed: Bool, at: Date = Date()) {
            self.bpm = bpm; self.sources = sources; self.confirmed = confirmed; self.at = at
        }
    }
    private struct File: Codable { var overrides: [String: Double] = [:]; var online: [String: Online] = [:] }
    private let url: URL
    private let lock = NSLock()
    private var data = File()
    public static let onlineLifetime: TimeInterval = 30 * 24 * 3600

    public init(directory: URL) {
        url = directory.appendingPathComponent("tempo-extra.json")
        if let d = try? Data(contentsOf: url), let f = try? JSONDecoder().decode(File.self, from: d) { data = f }
    }

    public func override(_ key: String) -> Double? { lock.lock(); defer { lock.unlock() }; return data.overrides[key] }
    public func setOverride(_ key: String, _ bpm: Double?) {
        lock.lock()
        if let b = bpm, b >= 30, b <= 300 { data.overrides[key] = b } else { data.overrides[key] = nil }
        let snap = data
        lock.unlock()
        save(snap)
    }
    public var overrideCount: Int { lock.lock(); defer { lock.unlock() }; return data.overrides.count }

    public func online(_ key: String, now: Date = Date()) -> Online? {
        lock.lock(); defer { lock.unlock() }
        // "not found" may have been a network problem: ask again after two days
        guard let o = data.online[key], now.timeIntervalSince(o.at) < (o.bpm == nil ? 2 * 24 * 3600 : Self.onlineLifetime) else { return nil }
        return o
    }
    public func setOnline(_ key: String, _ o: Online) {
        lock.lock()
        data.online[key] = o
        if data.online.count > 5000 {   // keep the file small: drop the oldest answers
            let old = data.online.sorted { $0.value.at < $1.value.at }.prefix(data.online.count - 4000).map(\.key)
            for k in old { data.online[k] = nil }
        }
        let snap = data
        lock.unlock()
        save(snap)
    }

    public func removeAll() {
        lock.lock(); data = File(); lock.unlock()
        try? FileManager.default.removeItem(at: url)
    }

    private func save(_ f: File) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(f) { try? d.write(to: url, options: .atomic) }
    }
}
