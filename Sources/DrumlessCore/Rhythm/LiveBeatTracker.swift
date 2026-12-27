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
    /// Stream time the analysis starts from: the song's start, or after a tempo change, shortly
    /// before it, so the old tempo doesn't hold the analysis back.
    private var segmentStart: Double?
    /// The probe: a tempo heard in the newest 10 s on their own that the click doesn't have.
    private var probeStrikes = 0
    private var probeBPM = 0.0
    /// The tempo the analysis looks for once the probe has found one (until the click takes it).
    private var changeTempo: Double?
    private var changeTries = 0
    private var segmentStartBeforeProbe: Double?
    private var seenRelocks = 0
    /// Tapped / typed tempo: a straight grid that continues the count from the click being heard.
    private var manual: (bpm: Double, start: Int, times: [Double])?
    private var halfParity: Int?

    // MARK: song structure (saved from an earlier play, or typed in)

    /// A saved tempo map (song time from the first audible sample). With more than one segment
    /// the click follows it ("map mode") while the analysis keeps checking it.
    private var tempoMap: [TempoSegment]?
    private var mapStrikes = 0
    public private(set) var mapDropped = false
    public var mapActive: Bool { tempoMap != nil && !mapDropped && fromSongStart && songStart != nil }
    /// Hold the click through the intro and outro (and leave them out of tempo detection).
    public private(set) var holdIntroOutro = false
    private var introEnd: Double?       // song time
    private var outroStart: Double?     // song time
    /// Stream time from which the analysis listens (the intro end, or where the drums came in).
    /// With the intro held: where the click may start (stream time), from the saved or typed
    /// intro end, or on a first play from where the drums come in. Nil until known.
    public private(set) var introHeldUntil: Double?
    static let debug = ProcessInfo.processInfo.environment["DL_LIVE_DEBUG"] != nil
    private var drumRun = 0, drumScan = 0
    private var drumSumM: Float = 0, drumSumD: Float = 0
    private var drumWindow: [(Float, Float)] = []

    /// Structure known before the song plays (all times in song time from the first audible
    /// sample). `hold`: keep the click quiet through intro and outro, and start detecting the
    /// tempo where the intro ends (or, if that isn't known, where the drums come in).
    public func setStructure(tempo: [TempoSegment]?, introEnd: Double?, outroStart: Double?, hold: Bool) {
        tempoMap = (tempo?.count ?? 0) > 1 ? tempo : nil
        mapDropped = false; mapStrikes = 0
        self.introEnd = introEnd; self.outroStart = outroStart
        holdIntroOutro = hold
        introHeldUntil = nil; drumScan = 0; drumRun = 0
        revision += 1
    }

    /// The stream time of song time t (nil until the song's start has been heard).
    private func stream(_ t: Double) -> Double? { songStart.map { $0 + t } }

    /// Copies of everything heard so far, for the whole-song analysis at the end.
    public func features() -> RhythmFeatures {
        var f = RhythmFeatures(frames: frames)
        f.mixBands = mixBands; f.drumBands = drumBands; f.chroma = chroma
        return f
    }

    /// Bar lines of the click (stream time), once beat 1 is known.
    public func barLines(_ s: MetronomeSettings) -> [Double] {
        if mapActive, let m = tempoMap, let st = songStart {
            let g = TempoMapGrid.beats(m.map { var x = $0; x.start += st; x.barLine += st; return x }, from: 0, to: horizon)
            return zip(g.times, g.barPositions).filter { $0.1 == 0 }.map(\.0)
        }
        guard let d = downbeatIndex else { return [] }
        let N = max(1, s.beatsPerBar)
        let g = lock.grid
        return g.indices.filter { (($0 - d - s.downbeatShift) % N + N) % N == 0 }.map { g[$0] }
    }

    private var horizon: Double { BeatTracker.frameToSeconds(Double(frames)) + 600 }

    public init() {}

    public func reset() {
        mixBands.removeAll(keepingCapacity: true)
        drumBands.removeAll(keepingCapacity: true)
        chroma.removeAll(keepingCapacity: true)
        frames = 0; separatedFrames = 0; beatTimes = []
        lock.reset(); songStart = nil; downbeatIndex = nil; downbeatVotes = []
        lastAnalysisFrame = Int.min / 2; manual = nil; halfParity = nil; pendingGrid = nil
        segmentStart = nil; probeStrikes = 0; probeBPM = 0; changeTempo = nil; changeTries = 0
        segmentStartBeforeProbe = nil; seenRelocks = 0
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
        // a grid that changed tempo during the song isn't the song's tempo from its start
        guard lock.verified, lock.state == .final, fromSongStart, let s = songStart, lock.period > 0, lock.relocks == 0,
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
        // Intro and outro held: the click stays quiet until the intro ends and stops where the
        // outro starts. The analysis still hears the intro: on the test songs, starting it at the
        // drums made the first lock slower or wrong (one song locked at 70 s instead of 7 s).
        var heldChanged = false
        if holdIntroOutro, let s = songStart {
            if introHeldUntil == nil {
                if let i = introEnd { introHeldUntil = s + i } else { detectDrumEntry(after: s) }
                heldChanged = introHeldUntil != nil
            }
        }
        // in a held outro the tempo lock stays as it is (outros often slow down or fade, and a
        // re-lock there would also be saved as the song's tempo); the click is quiet anyway
        let inOutro = holdIntroOutro && outroStart.flatMap(stream).map { head > $0 } == true
        let probing = probeStrikes > 0 || changeTempo != nil
        let interval = Int((lock.state == .final && !lock.wantsFrequentAnalysis && !probing ? 2.0 : 0.5) * Spec.frameRate)
        if !inOutro && F - lastAnalysisFrame >= interval && F >= Int(2.0 * Spec.frameRate) {
            lastAnalysisFrame = F
            beatTimes = analyzeBeats(head: head)
            if changeTempo != nil {
                // the probe heard a new tempo: re-lock to the beats analysed at it, or give up
                // after 3 s if they don't confirm it
                changeTries += 1
                if lock.changeNow(beats: beatTimes, head: head) || changeTries >= 6 {
                    if lock.relocks == seenRelocks { segmentStart = segmentStartBeforeProbe }
                    changeTempo = nil; changeTries = 0
                }
            }
            lock.update(beats: beatTimes, head: head, freezeBefore: freeze, follow: follow)
            if lock.relocks != seenRelocks {
                // a tempo change: analyse from just before it from now on
                seenRelocks = lock.relocks
                if Self.debug { print(String(format: "LIVEDBG change (%@) at %.1f s: now %.2f BPM", lock.lastChangeKind as NSString, head, lock.bpm ?? 0)) }
                let base = songStart ?? 0
                segmentStart = max(base, (lock.lastChangeAt ?? head) - 8)
                probeStrikes = 0
            }
            if Self.debug {
                let e = lock.lastEstimate
                print(String(format: "LIVEDBG head %.1f from %.1f beats %d state %@ bpm %.2f est %@", head, introHeldUntil ?? -1, beatTimes.count,
                             "\(lock.state)" as NSString, lock.bpm ?? 0,
                             (e.map { String(format: "%.2f region %d span %.1f rms %.3f", 60 / $0.period, $0.regionBeats, $0.span, $0.rms) } ?? "-") as NSString))
            }
            if downbeatIndex == nil { decideDownbeat() }
            checkMap(head: head)
        } else {
            lock.tick(head: head, freezeBefore: freeze)
        }
        let manualGrew = extendManual(head: head)
        if lock.revision != rev0 || dRev != downbeatIndex || manualGrew || heldChanged { revision += 1; return true }
        return false
    }

    /// First play with the intro unknown: the click starts where the drums come in. The test
    /// uses one-second means of the separated drums (single frames are too spiky): the drums
    /// count as playing when their mean band level is at least 0.1 and 12 % of the mix's, for
    /// 2 s in a row. Without drums by 20 s the click starts at once.
    private func detectDrumEntry(after s: Double) {
        let B = BandAnalyzer.bandCount
        let first = max(0, Int((s * Spec.sampleRate + Double(Spec.nFFT / 2)) / Double(Spec.hop)))
        let W = Int(Spec.frameRate)          // one-second window
        let need = Int(2.0 * Spec.frameRate)
        if drumScan < first { drumScan = first; drumRun = 0; drumSumM = 0; drumSumD = 0; drumWindow.removeAll(keepingCapacity: true) }
        while drumScan < separatedFrames {
            let i = drumScan
            var m: Float = 0, d: Float = 0
            for j in 0..<B { m += mixBands[i * B + j]; d += drumBands[i * B + j] }
            m /= Float(B); d /= Float(B)
            drumWindow.append((m, d)); drumSumM += m; drumSumD += d
            if drumWindow.count > W { let o = drumWindow.removeFirst(); drumSumM -= o.0; drumSumD -= o.1 }
            drumScan += 1
            guard drumWindow.count == W else { continue }
            let mm = drumSumM / Float(W), dd = drumSumD / Float(W)
            if dd >= 0.1 && dd >= 0.12 * mm { drumRun += 1 } else { drumRun = 0 }
            if drumRun >= need {
                // the drums came in inside the run's first window: at its first frame with at
                // least half the level the drums have now
                let runStart = i - need + 1
                var entry = runStart
                for j in max(first, runStart - W)...runStart {
                    var dj: Float = 0
                    for b in 0..<B { dj += drumBands[j * B + b] }
                    if dj / Float(B) >= 0.5 * dd { entry = j; break }
                }
                introHeldUntil = max(s, BeatTracker.frameToSeconds(Double(entry)))
                return
            }
        }
        if BeatTracker.frameToSeconds(Double(separatedFrames)) > s + 20 { introHeldUntil = s }
    }

    /// Map mode: drop the saved map if the beats heard stop matching it (fewer than 70 % of the
    /// last 10 s of beats within 60 ms of a map beat, three analyses in a row).
    private func checkMap(head: Double) {
        guard mapActive, let m = tempoMap, let st = songStart else { return }
        let recent = beatTimes.filter { $0 > head - 10.4 && $0 < head - 0.4 }
        guard recent.count >= 8 else { return }
        let g = TempoMapGrid.beats(m.map { var x = $0; x.start += st; x.barLine += st; return x }, from: head - 12, to: head + 1).times
        guard !g.isEmpty else { return }
        let hits = recent.filter { t in g.contains { abs($0 - t) < 0.06 } }.count
        if Double(hits) < 0.7 * Double(recent.count) { mapStrikes += 1 } else { mapStrikes = 0 }
        if mapStrikes >= 3 { mapDropped = true; revision += 1 }
    }

    public func setEnd(seconds t: Double) {
        lock.setEnd(t)
        if let m = manual { manual = (m.bpm, m.start, m.times.filter { $0 < t }) }
        revision += 1
    }

    // MARK: - analysis

    private func analyzeBeats(head: Double) -> [Double] {
        let F = frames
        let from = max(songStart ?? 0, (segmentStart ?? songStart ?? 0) - 1)
        let startFrame: Int = {
            guard songStart != nil else { return 0 }
            return max(0, Int((from * Spec.sampleRate + Double(Spec.nFFT / 2)) / Double(Spec.hop)) - 2)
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
        if let c = changeTempo {
            est = BeatTracker.estimateTempoMetrical(env, startBPM: c, stdOctaves: 0.05)
        } else if lock.period > 0 {
            est = BeatTracker.estimateTempoMetrical(env, startBPM: 60 / lock.period, stdOctaves: 0.1)
        } else if let p = prior?.bpm {
            est = BeatTracker.estimateTempoMetrical(env, startBPM: p, stdOctaves: priorConfident ? 0.06 : 0.15)
        } else {
            est = BeatTracker.estimateTempoMetrical(env)
        }
        lock.noteAnalysisTempo(est.bpm)
        probe(env, head: head, analysedFrom: from)
        let (bf, _) = BeatTracker.track(env, period: est.lag)
        guard bf.count >= 2 else { return [] }
        // the final DP beat (no successor) and the last 0.4 s are unreliable
        let refined = BeatTracker.refine(env, beats: bf).dropLast().map { BeatTracker.frameToSeconds($0 + Double(startFrame)) }
        let s0 = (songStart ?? -1) - 0.05
        return refined.filter { $0 >= s0 && $0 <= head - 0.4 }
    }

    /// A big tempo change late in a song: the analysis of everything since the last change is
    /// dominated by the old tempo, and its beats follow the old tempo through the new part, so
    /// the click would never re-lock. The probe estimates the tempo of the newest 10 s on their
    /// own; when four analyses in a row agree on a tempo that isn't the click's or a simple
    /// relative of it (half, double, 2:3, 3:4), the analysis restarts 10 s back, looking for that
    /// tempo, and the click re-locks once the beats confirm it.
    private func probe(_ env: [Double], head: Double, analysedFrom: Double) {
        guard changeTempo == nil, lock.state != .listening, lock.period > 0, manual == nil, head - analysedFrom >= 24 else { probeStrikes = 0; return }
        let tail = Array(env.suffix(Int(10 * Spec.frameRate)))
        let bpm = 60 / lock.period
        let r = BeatTracker.estimateTempoMetrical(tail, startBPM: bpm, stdOctaves: 0.5)
        let ratio = r.bpm / bpm
        let related = [0.5, 2.0 / 3, 0.75, 1, 4.0 / 3, 1.5, 2].contains { abs(ratio / $0 - 1) < 0.03 }
        if Self.debug && ProcessInfo.processInfo.environment["DL_PROBE_DEBUG"] != nil { print(String(format: "LIVEDBG probe %.1f s: newest 10 s %.2f BPM (click %.2f)%@", head, r.bpm, bpm, related ? " related" : "")) }
        if !related && (probeStrikes == 0 || abs(r.bpm / probeBPM - 1) < 0.02) {
            probeStrikes += 1
            probeBPM = r.bpm
        } else {
            probeStrikes = 0
        }
        if probeStrikes >= 4 {
            probeStrikes = 0
            // The onsets must agree. A real change: the click's tempo fitted the music well before
            // and fits it badly now, and the new tempo fits clearly better. Scores are the mean
            // onset strength on a grid at its best phase over 8 s. Measured on real songs joined
            // at a tempo change, the click's fit fell to 0.12 of what it was and the new tempo fit
            // 1.7 to 2.6 times better; on a fast song without a change (a short window pointing
            // 5 % off) the click's fit was as good as before or better.
            let w = Int(8 * Spec.frameRate)
            let recent = Array(env.suffix(w))
            let sNew = BeatTracker.gridScore(recent, period: 60 / probeBPM), sOld = BeatTracker.gridScore(recent, period: lock.period)
            var sBefore = 0.0   // the click's best fit 16 to 40 s ago (a quiet break mustn't decide)
            for k in 2...4 where env.count >= (k + 1) * w {
                sBefore = max(sBefore, BeatTracker.gridScore(Array(env[(env.count - (k + 1) * w)..<(env.count - k * w)]), period: lock.period))
            }
            if Self.debug { print(String(format: "LIVEDBG probe at %.1f s: %.2f BPM (click %.2f): grid score new %.3f old %.3f, old tempo 16-40 s ago %.3f", head, probeBPM, 60 / lock.period, sNew, sOld, sBefore)) }
            guard sNew >= 1.3 * sOld, sOld <= 0.5 * sBefore else { return }
            changeTempo = probeBPM
            changeTries = 0
            segmentStartBeforeProbe = segmentStart
            segmentStart = max(songStart ?? 0, head - 10)
        }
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
        var hold: [Range<Double>] = []
        if holdIntroOutro, let st = songStart {
            // before the intro's end is known, the whole start is held
            let a = introHeldUntil ?? .greatestFiniteMagnitude
            if a > st + 0.5 { hold.append(st..<a) }
            if let o = outroStart { hold.append((st + o)..<(.greatestFiniteMagnitude)) }
        }
        if mapActive, s.mode == .followSong, let m = tempoMap, let st = songStart {
            let g = TempoMapGrid.beats(m.map { var x = $0; x.start += st; x.barLine += st; return x }, from: st - 0.05,
                                       to: lock.endTime ?? horizon, multiplier: s.tempoMultiplier)
            return MetronomeBuilder.schedule(grid: g, s, hold: hold)
        }
        let full = lockedSchedule(s)
        guard !hold.isEmpty, full.count > 0 else { return full }
        // the click waits through the held stretches, except one bar before each ends
        let N = max(1, s.beatsPerBar)
        let beats = full.beatTimes
        // each held stretch with the time from which its last bar plays (its end if it never ends)
        let quiet: [(range: Range<Double>, keepFrom: Double)] = hold.map { h in
            guard h.upperBound < .greatestFiniteMagnitude, let i = beats.firstIndex(where: { $0 >= h.upperBound - 1e-6 }) else { return (h, h.upperBound) }
            return (h, beats[max(0, i - N)])
        }
        var t: [Double] = [], l: [UInt8] = []
        let off = s.offsetMs / 1000
        for (x, lv) in zip(full.times, full.levels) {
            let raw = x - off
            let held = quiet.contains { q in q.range.contains(raw) && raw < q.keepFrom - 1e-6 }
            if !held { t.append(x); l.append(lv) }
        }
        return ClickSchedule(times: t, levels: l)
    }

    private func lockedSchedule(_ s: MetronomeSettings) -> ClickSchedule {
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
