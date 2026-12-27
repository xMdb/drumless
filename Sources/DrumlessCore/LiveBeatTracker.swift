import Foundation

/// Beat tracking for live mode, done the way DJ software analyses a track: the whole song heard so
/// far is re-analysed (onset envelope → metrical tempo → dynamic-programming beats → constant-tempo
/// grid), and `SongGridLock` turns those analyses into a click that locks once and then stays put.
///
/// Counting never breaks: every click has a fixed number (its index in the grid), bar lines are a
/// fixed residue of that number, and the downbeat is decided once. Until it has been decided the
/// click plays without accents, so no bar is ever three or five beats long.
///
/// Mix band energies arrive at capture time (about a second before they are heard); drum bands and
/// chroma arrive when the frame has been separated (~0.8 s later).
public final class LiveBeatTracker {
    public let lock = SongGridLock()

    private var mixBands: [Float] = []
    private var drumBands: [Float] = []
    private var chroma: [Float] = []
    public private(set) var frames = 0
    public private(set) var separatedFrames = 0

    /// Beats of the latest analysis (seconds of stream time).
    public private(set) var beatTimes: [Double] = []
    public private(set) var revision = 0
    /// Stream time being heard right now (the host updates it); beats just after it never move.
    public var playbackSeconds: Double = 0
    /// Stream time of the song's first audible sample.
    public private(set) var songStart: Double?
    /// The stream started at the beginning of the song (so song times can be cached).
    public var fromSongStart = true
    /// Beats per bar used to decide the downbeat (the metronome's setting).
    public var beatsPerBar = 4 { didSet { if beatsPerBar != oldValue { downbeatVotes.removeAll() } } }

    private var prior: TempoPrior?
    private var pendingGrid: CachedTempo?
    /// Grid index of a bar line, decided once (nil: not decided yet, the click has no accents).
    public private(set) var downbeatIndex: Int?
    private var downbeatVotes: [Int] = []
    private var voteSince = 0.0
    private var lastAnalysisFrame = Int.min / 2
    /// Tapped / typed tempo: a straight grid that continues the count from the click being heard.
    private var manual: (bpm: Double, start: Int, times: [Double])?
    private var halfParity: Int?

    public init() {}

    public func reset() {
        mixBands.removeAll(keepingCapacity: true)
        drumBands.removeAll(keepingCapacity: true)
        chroma.removeAll(keepingCapacity: true)
        frames = 0; separatedFrames = 0; beatTimes = []
        lock.reset(); songStart = nil; downbeatIndex = nil; downbeatVotes = []
        lastAnalysisFrame = Int.min / 2; manual = nil; halfParity = nil; pendingGrid = nil
        revision += 1
    }

    /// The prior is trustworthy (your own tempo for the song, or two databases agreeing): the
    /// analysis keeps to its tempo level more tightly.
    public private(set) var priorConfident = false

    /// Tempo known before listening (saved, typed, library tag or online). Set before or during the song.
    public func setPrior(_ p: TempoPrior?, confident: Bool = false) {
        prior = p
        priorConfident = confident || { if case .grid? = p { return true }; return false }()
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
    public var downbeatDecided: Bool { downbeatIndex != nil }

    /// The verified grid in song time, ready to cache (nil until the grid and its downbeat are
    /// confirmed). `shift`: the listener's "Shift 1" correction, folded into the saved downbeat.
    public func verifiedTempo(shift: Int = 0) -> CachedTempo? {
        guard lock.verified, lock.state == .final, fromSongStart, let s = songStart, lock.period > 0,
              let di = downbeatIndex, !lock.grid.isEmpty else { return nil }
        let N = max(1, beatsPerBar)
        let g = lock.grid
        var i = di + shift
        while i >= g.count { i -= N }
        while i < 0 { i += N }
        guard i < g.count else { return nil }
        let bar = lock.period * Double(N)
        var first = (g[i] - s).truncatingRemainder(dividingBy: bar)
        if first < 0 { first += bar }
        return CachedTempo(bpm: 60 / lock.period, firstDownbeat: first, beatsPerBar: N)
    }

    /// Frames must arrive in order starting at 0.
    public func addMixBands(frame: Int, _ b: UnsafePointer<Float>) {
        let B = BandAnalyzer.bandCount
        if frame < frames { return }
        while frames < frame {
            mixBands.append(contentsOf: repeatElement(0, count: B))
            drumBands.append(contentsOf: repeatElement(0, count: B))
            chroma.append(contentsOf: repeatElement(0, count: 12))
            frames += 1
        }
        mixBands.append(contentsOf: UnsafeBufferPointer(start: b, count: B))
        drumBands.append(contentsOf: repeatElement(0, count: B))
        chroma.append(contentsOf: repeatElement(0, count: 12))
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
        let dRev = downbeatIndex
        let F = frames
        guard F > 8 else { return false }
        let head = BeatTracker.frameToSeconds(Double(F - 1))
        let freeze = playbackSeconds + 0.6
        if let g = pendingGrid, let s = songStart {
            pendingGrid = nil
            lock.startFromCache(period: g.period, firstBeat: s + g.firstDownbeat, songStart: s, head: head, freezeBefore: freeze)
            // the cached first downbeat is a bar line; grid[0] lies k0 whole beats before it
            let N = max(1, g.beatsPerBar)
            if let first = lock.grid.first {
                let k0 = Int(((s + g.firstDownbeat - first) / lock.period).rounded())
                downbeatIndex = ((k0 % N) + N) % N
            }
        }
        let interval = Int((lock.state == .final && !lock.wantsFrequentAnalysis ? 2.0 : 0.5) * Spec.frameRate)
        if F - lastAnalysisFrame >= interval && F >= Int(2.0 * Spec.frameRate) {
            lastAnalysisFrame = F
            beatTimes = analyzeBeats(head: head)
            lock.update(beats: beatTimes, head: head, freezeBefore: freeze, follow: follow)
            if downbeatIndex == nil { decideDownbeat() }
        } else {
            lock.tick(head: head, freezeBefore: freeze)
        }
        let manualGrew = extendManual(head: head)
        if lock.revision != rev0 || dRev != downbeatIndex || manualGrew { revision += 1; return true }
        return false
    }

    public func setEnd(seconds t: Double) {
        lock.setEnd(t)
        if let m = manual { manual = (m.bpm, m.start, m.times.filter { $0 < t }) }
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
        var env = OnsetEnvelope.normalize(OnsetEnvelope.flux(bands: Array(mixBands[(startFrame * B)..<(F * B)]), frames: W))
        // the separated drums sharpen the onsets (kick and snare stand out from the mix); they lag
        // the mix by ~0.8 s, so the newest frames rely on the mix alone
        let S = min(separatedFrames, F) - startFrame
        if S >= Int(1.5 * Spec.frameRate) {
            let d = OnsetEnvelope.normalize(OnsetEnvelope.flux(bands: Array(drumBands[(startFrame * B)..<((startFrame + S) * B)]), frames: S))
            for i in 0..<S { env[i] += d[i] }
        }
        let est: (bpm: Double, lag: Double)
        if lock.period > 0 {
            est = BeatTracker.estimateTempoMetrical(env, startBPM: 60 / lock.period, stdOctaves: 0.1)
        } else if let p = prior?.bpm {
            est = BeatTracker.estimateTempoMetrical(env, startBPM: p, stdOctaves: priorConfident ? 0.06 : 0.15)
        } else {
            est = BeatTracker.estimateTempoMetrical(env)
        }
        lock.noteAnalysisTempo(est.bpm)
        let (bf, _) = BeatTracker.track(env, period: est.lag)
        guard bf.count >= 2 else { return [] }
        // the final DP beat (no successor) and the last 0.4 s are unreliable
        let refined = BeatTracker.refine(env, beats: bf).dropLast().map { BeatTracker.frameToSeconds($0 + Double(startFrame)) }
        let s0 = (songStart ?? -1) - 0.05
        return refined.filter { $0 >= s0 && $0 <= head - 0.4 }
    }

    /// Decide which grid beats are bar lines, once. The grid beats themselves are scored (so the
    /// answer is a grid number), and the answer has to hold for 6 s of music after at least 12
    /// bars, because intros and pickups often point at the wrong beat; after 24 bars the best
    /// guess is taken. The listener can always set it ("Beat 1 here").
    private func decideDownbeat() {
        guard lock.state != .listening, lock.period > 0, !lock.grid.isEmpty else { return }
        let N = max(1, beatsPerBar)
        if N == 1 { downbeatIndex = 0; return }
        let sepLimit = BeatTracker.frameToSeconds(Double(separatedFrames)) - 0.3
        let g = lock.grid
        let s0 = (songStart ?? 0) - 0.05
        guard let first = g.firstIndex(where: { $0 >= s0 }), let last = g.lastIndex(where: { $0 < sepLimit }), last - first + 1 >= 2 * N else { return }
        let beats = Array(g[first...last])
        let frameOf = { (t: Double) -> Double in ((t - BeatTracker.fluxLeadSeconds) * Spec.sampleRate + Double(Spec.nFFT / 2)) / Double(Spec.hop) }
        var feat = RhythmFeatures(frames: frames)
        feat.mixBands = mixBands; feat.drumBands = drumBands; feat.chroma = chroma
        let sc = DownbeatEstimator.scores(beatFrames: beats.map(frameOf), features: feat, beatsPerBar: N)
        guard sc.count == N else { return }
        var best = 0
        for i in 1..<N where sc[i] > sc[best] { best = i }
        let vote = ((first + best) % N + N) % N
        let now = beats.last ?? 0
        if downbeatVotes.last != vote { downbeatVotes = [vote]; voteSince = now }
        else { downbeatVotes.append(vote) }
        let bars = beats.count / N
        if (bars >= 12 && now - voteSince >= 6) || bars >= 24 {
            downbeatIndex = first + best
        }
    }

    /// Make the click beat nearest to stream time `t` (what is being heard) beat "1".
    public func setDownbeat(near t: Double) {
        guard let i = lock.nearestGridIndex(t) else { return }
        if let m = manual, i >= m.start {
            // a tapped grid: its own beats are numbered from m.start
            let j = m.times.indices.min(by: { abs(m.times[$0] - t) < abs(m.times[$1] - t) }) ?? 0
            downbeatIndex = m.start + j
        } else {
            downbeatIndex = i
        }
        revision += 1
    }

    // MARK: - click schedule

    /// Grid index of a bar line for numbering (0 until decided; accents are off until then).
    private var barPhase: Int {
        let N = max(1, beatsPerBar)
        guard let d = downbeatIndex else { return 0 }
        return ((d % N) + N) % N
    }

    /// Keep the tapped grid as far ahead as the song grid (and the capture head) reach.
    @discardableResult
    private func extendManual(head: Double) -> Bool {
        guard var m = manual else { return false }
        let p = 60 / m.bpm
        let limit = max(head + lock.ahead, lock.grid.last ?? 0)
        var t = m.times.last ?? (lock.grid.last ?? head)
        var added = false
        while t + p <= limit {
            t += p
            if let e = lock.endTime, t >= e { break }
            m.times.append(t); added = true
        }
        if added { manual = m }
        return added
    }

    /// The beats the click plays, numbered by grid index: the song grid, or for a tapped / typed
    /// tempo the song grid up to `manual.start` followed by the straight tapped grid.
    private func clickBeats(_ s: MetronomeSettings) -> [Double] {
        let g = lock.grid
        guard s.mode == .steady, let bpm = s.manualBPM, bpm > 0, !g.isEmpty else {
            manual = nil
            return g
        }
        if manual?.bpm != bpm {
            // carry on from the last beat that can no longer change, keeping its number: the count
            // never restarts, whatever tempo is tapped
            let current = manual.map { Array(g.prefix($0.start)) + $0.times } ?? g
            let freeze = playbackSeconds + 0.6
            let j = current.lastIndex(where: { $0 < freeze }) ?? -1
            let p = 60 / bpm
            if let m = manual, j + 1 > m.start {
                // the beats being heard come from the previous tapped grid: keep them
                manual = (bpm, m.start, Array(m.times.prefix(j + 1 - m.start)) + [current[j] + p])
            } else if j >= 0 {
                manual = (bpm, j + 1, [current[j] + p])
            } else {
                manual = (bpm, 0, [current.first ?? freeze])
            }
        }
        extendManual(head: BeatTracker.frameToSeconds(Double(max(frames - 1, 0))))
        guard let m = manual else { return g }
        return Array(g.prefix(m.start)) + m.times
    }

    /// Click schedule from the grid (empty until the tempo is locked).
    public func schedule(_ s: MetronomeSettings) -> ClickSchedule {
        guard lock.state != .listening, lock.grid.count >= 2 else { return .empty }
        if s.beatsPerBar != beatsPerBar { beatsPerBar = s.beatsPerBar }
        let N = max(1, s.beatsPerBar)
        var bb = clickBeats(s)
        var d = barPhase                       // bb[i] is a bar line when (i - d) % N == 0
        let accents = downbeatIndex != nil && s.accentDownbeat && N > 1
        if let e = lock.endTime { bb = bb.filter { $0 < e } }
        if bb.isEmpty { return .empty }
        if abs(s.tempoMultiplier - 2) < 1e-9 {
            var x: [Double] = []
            x.reserveCapacity(bb.count * 2)
            for i in 0..<bb.count { x.append(bb[i]); if i + 1 < bb.count { x.append(0.5 * (bb[i] + bb[i + 1])) } }
            bb = x; d *= 2
            halfParity = nil
        } else if abs(s.tempoMultiplier - 0.5) < 1e-9 {
            // the half-time click keeps the beats it started on (no jump when the downbeat is decided)
            if halfParity == nil { halfParity = ((d % 2) + 2) % 2 }
            let st = halfParity!
            bb = stride(from: st, to: bb.count, by: 2).map { bb[$0] }
            d = (d - st) >= 0 ? (d - st) / 2 : (d - st - 1) / 2
        } else {
            halfParity = nil
        }
        d = ((d + s.downbeatShift) % N + N) % N
        let sub = max(1, min(8, s.subdivision))
        let off = s.offsetMs / 1000
        var times: [Double] = [], levels: [UInt8] = []
        times.reserveCapacity(bb.count * sub); levels.reserveCapacity(bb.count * sub)
        for i in 0..<bb.count {
            let pos = ((i - d) % N + N) % N
            times.append(bb[i] + off)
            levels.append((pos == 0 && accents) ? 0 : 1)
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
