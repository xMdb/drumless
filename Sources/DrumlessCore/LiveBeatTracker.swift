import Foundation

/// Beat tracking for live mode, done the way DJ software analyses a track: the whole song heard so
/// far is re-analysed (onset envelope → tempo → dynamic-programming beats → constant-tempo grid),
/// and `SongGridLock` turns those analyses into a click that locks once and then stays put.
///
/// Mix band energies arrive at capture time (about a second before they are heard); drum bands and
/// chroma arrive when the frame has been separated.
public final class LiveBeatTracker {
    public let lock = SongGridLock()

    private var mixBands: [Float] = []
    private var drumBands: [Float] = []
    private var chroma: [Float] = []
    public private(set) var frames = 0
    private var separatedFrames = 0

    /// Beats of the latest analysis (seconds of stream time).
    public private(set) var beatTimes: [Double] = []
    public private(set) var revision = 0
    /// Stream time being heard right now (the host updates it); beats just after it never move.
    public var playbackSeconds: Double = 0
    /// Stream time of the song's first audible sample.
    public private(set) var songStart: Double?
    /// The stream started at the beginning of the song (so song times can be cached).
    public var fromSongStart = true

    private var prior: TempoPrior?
    private var pendingGrid: CachedTempo?
    private var downbeatTime: Double?
    private var downbeatFixed = false
    private var lastAnalysisFrame = Int.min / 2
    private var manualAnchor: (bpm: Double, index: Int)? = nil

    public init() {}

    public func reset() {
        mixBands.removeAll(keepingCapacity: true)
        drumBands.removeAll(keepingCapacity: true)
        chroma.removeAll(keepingCapacity: true)
        frames = 0; separatedFrames = 0; beatTimes = []
        lock.reset(); songStart = nil; downbeatTime = nil; downbeatFixed = false
        lastAnalysisFrame = Int.min / 2; manualAnchor = nil
        revision += 1
    }

    /// Tempo known before listening (cache or Deezer). Set before or during the song.
    public func setPrior(_ p: TempoPrior?) {
        prior = p
        lock.priorBPM = p?.bpm
        if case .grid(let g)? = p, fromSongStart, lock.state == .listening { pendingGrid = g }
    }

    /// The song's first audible sample was captured at stream time `t`.
    public func setSongStart(_ t: Double) {
        guard songStart == nil else { return }
        songStart = t
    }

    public var bpm: Double? { lock.bpm }
    public var isLocked: Bool { lock.state != .listening }
    public var isFinal: Bool { lock.state == .final }

    /// The verified grid in song time, ready to cache (nil until the grid is confirmed).
    public var verifiedTempo: CachedTempo? {
        guard lock.verified, lock.state == .final, fromSongStart, let s = songStart, lock.period > 0,
              let d = downbeatTime, downbeatFixed else { return nil }
        let bar = lock.period * 4
        var first = (d - s).truncatingRemainder(dividingBy: bar)
        if first < 0 { first += bar }
        return CachedTempo(bpm: 60 / lock.period, firstDownbeat: first)
    }

    /// Frames must arrive in order starting at 0.
    public func addMixBands(frame: Int, _ b: UnsafePointer<Float>) {
        let B = BandAnalyzer.bandCount
        if frame < frames { return }
        while frames < frame {
            mixBands.append(contentsOf: [Float](repeating: 0, count: B))
            drumBands.append(contentsOf: [Float](repeating: 0, count: B))
            chroma.append(contentsOf: [Float](repeating: 0, count: 12))
            frames += 1
        }
        mixBands.append(contentsOf: UnsafeBufferPointer(start: b, count: B))
        drumBands.append(contentsOf: [Float](repeating: 0, count: B))
        chroma.append(contentsOf: [Float](repeating: 0, count: 12))
        frames += 1
    }

    public func addSeparated(frame: Int, drumBands d: UnsafePointer<Float>, chroma c: UnsafePointer<Float>) {
        let B = BandAnalyzer.bandCount
        guard frame >= 0 && frame < frames else { return }
        for j in 0..<B { drumBands[frame * B + j] = d[j] }
        for j in 0..<12 { chroma[frame * 12 + j] = c[j] }
        separatedFrames = max(separatedFrames, frame + 1)
    }

    /// Advance the click grid; re-analyse the song every 0.5 s (every 2 s once the tempo is final).
    /// Returns true if the click schedule changed.
    @discardableResult
    public func update(follow: Bool = true) -> Bool {
        let rev0 = lock.revision
        let F = frames
        guard F > 8 else { return false }
        let head = BeatTracker.frameToSeconds(Double(F - 1))
        let freeze = playbackSeconds + 0.6
        if let g = pendingGrid, let s = songStart {
            pendingGrid = nil
            lock.startFromCache(period: g.period, firstBeat: s + g.firstDownbeat, songStart: s, head: head, freezeBefore: freeze)
            downbeatTime = s + g.firstDownbeat
            downbeatFixed = true
        }
        let interval = Int((lock.state == .final && !lock.wantsFrequentAnalysis ? 2.0 : 0.5) * Spec.frameRate)
        if F - lastAnalysisFrame >= interval && F >= Int(2.0 * Spec.frameRate) {
            lastAnalysisFrame = F
            beatTimes = analyzeBeats(head: head)
            lock.update(beats: beatTimes, head: head, freezeBefore: freeze, follow: follow)
            if !downbeatFixed { estimateDownbeat() }
        } else {
            lock.tick(head: head, freezeBefore: freeze)
        }
        if lock.revision != rev0 { revision += 1; return true }
        return false
    }

    public func setEnd(seconds t: Double) {
        lock.setEnd(t)
        revision += 1
    }

    // MARK: - analysis

    private func analyzeBeats(head: Double) -> [Double] {
        let F = frames
        let startFrame: Int = {
            guard let s = songStart else { return 0 }
            return max(0, Int((s * Spec.sampleRate + Double(Spec.nFFT / 2)) / Double(Spec.hop)) - 2)
        }()
        let W = F - startFrame
        guard W >= Int(1.5 * Spec.frameRate) else { return [] }
        let B = BandAnalyzer.bandCount
        let slice = Array(mixBands[(startFrame * B)..<(F * B)])
        let env = OnsetEnvelope.normalize(OnsetEnvelope.flux(bands: slice, frames: W))
        let est: (bpm: Double, lag: Double)
        if lock.period > 0 {
            est = BeatTracker.estimateTempo(env, startBPM: 60 / lock.period, stdOctaves: 0.1)
        } else if let p = prior?.bpm {
            est = BeatTracker.estimateTempo(env, startBPM: p, stdOctaves: 0.15)
        } else {
            est = BeatTracker.estimateTempo(env)
        }
        let (bf, _) = BeatTracker.track(env, period: est.lag)
        guard bf.count >= 2 else { return [] }
        // the final DP beat (no successor) and the last 0.4 s are unreliable
        let refined = BeatTracker.refine(env, beats: bf).dropLast().map { BeatTracker.frameToSeconds($0 + Double(startFrame)) }
        let s0 = (songStart ?? -1) - 0.05
        return refined.filter { $0 >= s0 && $0 <= head - 0.4 }
    }

    private func estimateDownbeat() {
        guard lock.state != .listening, lock.period > 0 else { return }
        let sepLimit = BeatTracker.frameToSeconds(Double(separatedFrames))
        let usable = beatTimes.filter { $0 < sepLimit }
        guard usable.count >= 8 else { return }
        let frameOf = { (t: Double) -> Double in ((t - BeatTracker.fluxLeadSeconds) * Spec.sampleRate + Double(Spec.nFFT / 2)) / Double(Spec.hop) }
        var feat = RhythmFeatures(frames: frames)
        feat.mixBands = mixBands; feat.drumBands = drumBands; feat.chroma = chroma
        let idx = DownbeatEstimator.estimate(beatFrames: usable.map(frameOf), features: feat, beatsPerBar: 4)
        guard idx >= 0 && idx < usable.count else { return }
        downbeatTime = usable[idx]
        if lock.state == .final && usable.count >= 24 { downbeatFixed = true }
    }

    /// Grid index of a bar line.
    private func downbeatGridIndex() -> Int {
        let g = lock.grid
        guard !g.isEmpty, let t = downbeatTime else { return 0 }
        var lo = 0, hi = g.count
        while lo < hi { let m = (lo + hi) / 2; if g[m] < t { lo = m + 1 } else { hi = m } }
        var best = min(lo, g.count - 1)
        if lo > 0 && abs(g[lo - 1] - t) < abs(g[best] - t) { best = lo - 1 }
        return best
    }

    /// Click schedule from the grid (empty until the tempo is locked).
    public func schedule(_ s: MetronomeSettings) -> ClickSchedule {
        let g = lock.grid
        guard lock.state != .listening, g.count >= 2 else { return .empty }
        let N = max(1, s.beatsPerBar)
        let dIdx = downbeatGridIndex()
        var bb = g
        var d = ((dIdx % N) + N) % N            // bb[i] is a bar line when (i - d) % N == 0
        if s.mode == .steady, let manual = s.manualBPM, manual > 0 {
            // a straight grid at the typed / tapped tempo from the next bar line that can still change
            if manualAnchor?.bpm != manual {
                var i = max(lock.frozenCount, 0)
                while i < g.count && ((i - d) % N + N) % N != 0 { i += 1 }
                manualAnchor = (manual, min(i, g.count - 1))
            }
            if let a = manualAnchor, a.index < g.count {
                let p = 60 / manual
                let end = (g.last ?? 0) + lock.period
                bb = Array(g[0..<a.index])
                var t = g[a.index]
                while t <= end { bb.append(t); t += p }
            }
        } else {
            manualAnchor = nil
        }
        if let e = lock.endTime { bb = bb.filter { $0 < e } }
        if bb.isEmpty { return .empty }
        if abs(s.tempoMultiplier - 2) < 1e-9 {
            var x: [Double] = []
            for i in 0..<bb.count { x.append(bb[i]); if i + 1 < bb.count { x.append(0.5 * (bb[i] + bb[i + 1])) } }
            bb = x; d *= 2
        } else if abs(s.tempoMultiplier - 0.5) < 1e-9 {
            let st = ((d % 2) + 2) % 2
            bb = stride(from: st, to: bb.count, by: 2).map { bb[$0] }
            d = (d - st) / 2
        }
        d = ((d + s.downbeatShift) % N + N) % N
        let sub = max(1, min(8, s.subdivision))
        let off = s.offsetMs / 1000
        var times: [Double] = [], levels: [UInt8] = []
        times.reserveCapacity(bb.count * sub); levels.reserveCapacity(bb.count * sub)
        for i in 0..<bb.count {
            let pos = ((i - d) % N + N) % N
            times.append(bb[i] + off)
            levels.append((pos == 0 && s.accentDownbeat && N > 1) ? 0 : 1)
            if sub > 1 && i + 1 < bb.count {
                for j in 1..<sub {
                    times.append(bb[i] + (bb[i + 1] - bb[i]) * Double(j) / Double(sub) + off)
                    levels.append(2)
                }
            }
        }
        return ClickSchedule(times: times, levels: levels)
    }
}
