import DrumlessCore
import Foundation

/// Snapshot of the live pipeline for the UI.
struct LiveStatus: Equatable {
    var inputLevel: Double = 0          // RMS of captured audio over the last ~0.5 s
    var bpm: Double? = nil
    var beats = 0
    var streamSeconds: Double = 0       // how much audio has been captured
    var playedSeconds: Double = 0       // position of what you hear
    var bufferedSeconds: Double = 0
    var underruns = 0
    var error: String? = nil
    /// The click is playing (provisional or final tempo).
    var locked = false
    /// The tempo is final for this song (it won't change any more).
    var final = false
    /// The grid came from the tempo cache (the click started with the song's first beat).
    var fromCache = false
    /// A verified grid, ready to be saved for next time.
    var verified: CachedTempo? = nil
    /// The click plays, but beat "1" hasn't been decided yet (no accents until it is).
    var accentsPending = false
    /// Average network inference time per window (seconds).
    var inferenceSeconds: Double = 0
    /// The song's end is known (seconds of stream time) …
    var endSeconds: Double? = nil
    /// … and everything up to it has been played.
    var ended = false
    /// Stream time of the song's first audible sample (nil until heard).
    var songStart: Double? = nil
    /// With the intro held: where the click starts (stream time), once known.
    var introHeldUntil: Double? = nil
}

/// The whole song as heard, for the structure analysis at its end (no audio, only features).
struct LiveSongFeatures {
    let features: RhythmFeatures
    /// Stream time of the song's first audible sample.
    let songStart: Double
    /// Heard from its start to its end.
    let complete: Bool
}

/// Live mode: capture another app's audio, remove the drums in real time (Rust engine + Core ML),
/// play it back about a second later with a song-locked metronome. Nothing is written to disk.
final class LiveSession {
    let engine: PlaybackEngine
    let model: DrumMaskPredictor
    let layout: LiveEngine.Layout
    private(set) var source: CaptureSource
    var onStatus: (@MainActor (LiveStatus) -> Void)?
    /// A new click schedule (stream time), its bar lines (without the click offset) and the
    /// stream time of the song's first sound, once known.
    var onSchedule: (@MainActor (ClickSchedule, [Double], Double?) -> Void)?
    /// The song has ended: its features, for the structure analysis.
    var onSongFeatures: (@MainActor (LiveSongFeatures) -> Void)?
    /// The count-in's clicks (stream time, with the click offset), once decided: for its
    /// spoken count. Empty when this stream has none.
    var onCountIn: (@MainActor (ClickSchedule) -> Void)?
    /// Play a bar of clicks before the song when it starts from the beginning and its tempo and
    /// beat 1 are saved (set before `start` or a restart). Adds a bar of delay behind Music.
    var countInWanted = false

    private var tap: ProcessTap?
    private let captureRing = SPSCRing(channels: 2, minimumCapacity: 48_000 * 30)
    private var outputRing = SPSCRing(channels: 4, minimumCapacity: Int(Spec.sampleRate) * 40)
    private var worker: Thread?
    private let stopFlag = AtomicInt64(0)
    private let paused = AtomicInt64(0)
    private let settingsLock = NSLock()
    private var settings = MetronomeSettings()
    private let settingsVersion = AtomicInt64(0)
    private var prior: TempoPrior?
    private var priorConfident = false
    private let priorVersion = AtomicInt64(0)
    private let strength = AtomicDouble(1)
    private let finished = DispatchSemaphore(value: 0)
    /// Raw capture frames the worker has taken from the capture ring (this pipeline run).
    private let consumedRaw = AtomicInt64(0)
    /// … of which were dropped while paused (not part of the stream).
    private let droppedRaw = AtomicInt64(0)
    /// End of the song in raw capture frames (-1: still playing).
    private let endRaw = AtomicInt64(-1)
    private(set) var inputRate: Double = 48_000
    /// The capture starts at the beginning of the song (set before `start`): only then do song
    /// times line up with a cached grid, and only then is a verified grid worth saving.
    var fromSongStart = true
    /// Bumped for every pipeline run: statuses and schedules of an earlier run are dropped.
    private let runID = AtomicInt64(0)
    /// "Beat 1 here" requests (handled on the worker, which owns the tracker).
    private let downbeatRequests = AtomicInt64(0)
    /// The song's saved intro and outro for the tracker (song time from the first audible sample),
    /// and whether the click holds through them. Apple Music songs don't use a saved tempo map:
    /// the click follows what it hears.
    private var structure: (introEnd: Double?, outroStart: Double?, hold: Bool) = (nil, nil, false)
    private let structureVersion = AtomicInt64(0)

    /// Intro and outro known before the song plays, and whether the click holds through them.
    func setStructure(introEnd: Double?, outroStart: Double?, hold: Bool) {
        settingsLock.lock()
        structure = (introEnd, outroStart, hold)
        settingsLock.unlock()
        structureVersion.add(1)
    }
    private func currentStructure() -> (introEnd: Double?, outroStart: Double?, hold: Bool) {
        settingsLock.lock(); defer { settingsLock.unlock() }
        return structure
    }

    init(engine: PlaybackEngine, model: DrumMaskPredictor, source: CaptureSource, layout: LiveEngine.Layout = .lowLatency,
         inferenceSeconds: Double = 0.05) {
        self.engine = engine
        self.model = model
        self.source = source
        self.layout = layout
        // the first output chunk is (C − 4) frames long and the next one arrives C frames later,
        // plus however long the network takes: buffer enough to bridge that
        let gap = Double(4 * Spec.hop) / Spec.sampleRate
        // short window steps leave little slack when one window runs slow: add half a step
        let slack = layout.center <= 8 ? 0.5 * layout.stepSeconds : 0
        engine.setLiveSafety(seconds: gap + 1.5 * inferenceSeconds + 0.03 + slack)
    }

    deinit { stop() }

    /// Starts capturing. Call on the main thread after the playback engine is running.
    func start(settings s: MetronomeSettings) throws {
        updateSettings(s)
        let t = ProcessTap(source: source)
        let ring = captureRing
        try t.start { l, r, n in
            ring.write(l, r, count: n)
        }
        tap = t
        inputRate = t.sampleRate
        startPipeline(inputRate: t.sampleRate)
    }

    /// Seconds of audio captured so far in this pipeline run (main thread; approximate).
    var capturedSeconds: Double {
        Double(consumedRaw.load() + Int64(captureRing.availableToRead)) / inputRate
    }

    /// The song ended at `seconds` of captured audio (nil: at everything captured so far).
    /// What is still in flight is separated and played to the end; nothing after it is played.
    func finishStream(atCapturedSeconds seconds: Double? = nil) {
        let captured = consumedRaw.load() + Int64(captureRing.availableToRead)
        var e = seconds.map { Int64(max(0, $0) * inputRate) } ?? captured
        e = min(e, captured)
        let streamEnd = Int(Double(max(0, e - droppedRaw.load())) * Spec.sampleRate / inputRate)
        engine.setLiveEnd(frame: streamEnd)   // the renderer never plays past it, even if already separated
        endRaw.store(e)
    }

    /// The capture tap is running (the captured app is muted).
    var isCapturing: Bool { tap != nil }

    /// Stops separating and playing (the renderer fades out) but keeps the capture tap, so the
    /// captured app stays muted until `releaseTap`. Releasing the tap while Music still plays would
    /// let the original song through at full volume.
    func detachOutput() {
        runID.add(1)
        stopWorker()
        // only if this session's stream is still the one playing (a newer session may own it)
        if engine.shared.liveRing === outputRing { engine.stopLive() }
    }

    /// Ends the capture: the captured app is no longer muted.
    func releaseTap() {
        tap?.stop()
        tap = nil
    }

    func stop() {
        detachOutput()
        releaseTap()
    }

    /// Discard everything in flight and start a fresh stream (after a seek / song restart).
    /// `fromSongStart`: the stream now starts at the beginning of the song (a cached grid applies).
    func restartPipeline(fromSongStart: Bool = true) {
        guard let t = tap else { return }
        stopWorker()
        captureRing.discardAll()
        self.fromSongStart = fromSongStart
        startPipeline(inputRate: t.sampleRate)
    }

    func setPaused(_ p: Bool) {
        paused.store(p ? 1 : 0)
        engine.setLivePlaying(!p)
    }

    func updateSettings(_ s: MetronomeSettings) {
        settingsLock.lock(); settings = s; settingsLock.unlock()
        settingsVersion.add(1)
    }

    /// Tempo known before listening (saved grid, your tempo, library tag or online). Any thread.
    func setTempoPrior(_ p: TempoPrior?, confident: Bool = false) {
        settingsLock.lock(); prior = p; priorConfident = confident; settingsLock.unlock()
        priorVersion.add(1)
    }

    /// Drum removal strength (drumless gain = (1 − mask)^strength). Any thread.
    func setStrength(_ s: Double) { strength.store(s) }

    /// Make the click beat being heard right now beat "1" (any thread).
    func setDownbeatHere() { downbeatRequests.add(1) }

    private func currentSettings() -> MetronomeSettings {
        settingsLock.lock(); defer { settingsLock.unlock() }
        return settings
    }

    private func currentPrior() -> (TempoPrior?, Bool) {
        settingsLock.lock(); defer { settingsLock.unlock() }
        return (prior, priorConfident)
    }

    private func stopWorker() {
        if worker != nil {
            stopFlag.store(1)
            _ = finished.wait(timeout: .now() + 3)
            worker = nil
        }
        stopFlag.store(0)
    }

    private func startPipeline(inputRate: Double) {
        outputRing = SPSCRing(channels: 4, minimumCapacity: Int(Spec.sampleRate) * 40)
        consumedRaw.store(0)
        droppedRaw.store(0)
        endRaw.store(-1)
        // the stream waits until the count-in is decided (the song's first sound is heard)
        let wantCountIn = countInWanted && fromSongStart
        engine.shared.livePrerollFrames.store(0)
        engine.shared.liveHold.store(wantCountIn ? 1 : 0)
        let out = outputRing
        let consumed = consumedRaw
        let dropped = droppedRaw
        let endRequest = endRaw
        engine.startLive(ring: out)
        if paused.load() != 0 { engine.setLivePlaying(false) }
        let capture = captureRing
        let model = self.model
        let layout = self.layout
        let stop = stopFlag
        let pausedFlag = paused
        let done = finished
        let engine = self.engine
        let shared = engine.shared
        let strengthValue = strength
        let priorVer = priorVersion
        let downbeatReq = downbeatRequests
        let fromStart = fromSongStart
        runID.add(1)
        let run = runID.load()
        let runs = runID
        // callbacks are installed before start(); capture them once (they are @MainActor, hence Sendable)
        let statusCallback = onStatus
        let scheduleCallback = onSchedule
        let featuresCallback = onSongFeatures
        let countInCallback = onCountIn
        let structVer = structureVersion
        let structureSource = { [weak self] () -> (introEnd: Double?, outroStart: Double?, hold: Bool) in
            self?.currentStructure() ?? (nil, nil, false)
        }
        let statusSink = { (st: LiveStatus) in
            DispatchQueue.main.async {
                guard runs.load() == run else { return }
                MainActor.assumeIsolated { statusCallback?(st) }
            }
        }
        let countInSink = { (ci: ClickSchedule) in
            DispatchQueue.main.async {
                guard runs.load() == run else { return }
                MainActor.assumeIsolated { countInCallback?(ci) }
            }
        }
        let scheduleSink = { (sched: ClickSchedule, bars: [Double], songStart: Double?, release: Bool) in
            // beats within 0.6 s of playback never change, which covers the hop to the main thread
            DispatchQueue.main.async {
                guard runs.load() == run else { return }
                engine.setLiveSchedule(sched)
                MainActor.assumeIsolated { scheduleCallback?(sched, bars, songStart) }
                // the count-in's clicks and words are in place: the stream may start
                if release { shared.liveHold.store(0) }
            }
        }
        let featuresSink = { (f: LiveSongFeatures) in
            DispatchQueue.main.async {
                guard runs.load() == run else { return }
                MainActor.assumeIsolated { featuresCallback?(f) }
            }
        }
        let settingsSource = { [weak self] () -> (MetronomeSettings, Int64) in
            guard let self = self else { return (MetronomeSettings(), 0) }
            return (self.currentSettings(), self.settingsVersion.load())
        }
        let priorSource = { [weak self] () -> (TempoPrior?, Bool) in self?.currentPrior() ?? (nil, false) }
        let th = Thread {
            let sep = LiveEngine(predictor: model, inputRate: inputRate, layout: layout)
            let tracker = LiveBeatTracker()
            tracker.fromSongStart = fromStart
            sep.onMixBands = { f, b in tracker.addMixBands(frame: f, b) }
            sep.onSeparatedFrame = { f, d, c in tracker.addSeparated(frame: f, drumBands: d, chroma: c) }
            let emit: LiveEngine.Emit = { a, b, c, d, k in _ = out.write([a, b, c, d], count: k) }
            let blockFrames = 2048
            let bl = UnsafeMutablePointer<Float>.allocate(capacity: blockFrames)
            let br = UnsafeMutablePointer<Float>.allocate(capacity: blockFrames)
            defer { bl.deallocate(); br.deallocate(); done.signal() }
            var lastTrackerFrames = 0
            var lastRevision = -1
            var lastSettings: Int64 = -1
            var lastPrior: Int64 = -1
            var lastStructure: Int64 = -1
            var featuresSent = false
            var lastStrength = -1.0
            var lastDownbeatReq = downbeatReq.load()
            var levelAcc = 0.0, levelCount = 0
            var level = 0.0
            var lastStatus = Date.distantPast
            var errorText: String? = nil
            var endSample: Int? = nil       // stream end once the song has finished
            var countInPending = wantCountIn
            var countInPlan: LiveCountIn.Plan? = nil   // the count-in, once decided
            var releaseHold = false                     // start the stream with the next schedule sent
            countInSink(.empty)                         // no count-in until this stream decides one
            while stop.load() == 0 {
                let pv = priorVer.load()
                if pv != lastPrior { lastPrior = pv; let (p, c) = priorSource(); tracker.setPrior(p, confident: c) }
                let sv0 = structVer.load()
                if sv0 != lastStructure {
                    lastStructure = sv0
                    let st = structureSource()
                    tracker.setStructure(tempo: nil, introEnd: st.introEnd, outroStart: st.outroStart, hold: st.hold)
                }
                let st = strengthValue.load()
                if st != lastStrength { lastStrength = st; sep.setStrength(Float(st)) }
                let requestedEnd = endRequest.load()
                var n = 0
                if endSample != nil {
                    capture.discardAll()                      // the song is over: ignore what follows
                    Thread.sleep(forTimeInterval: 0.02)
                } else if requestedEnd >= 0 && consumed.load() >= requestedEnd {
                    // everything of the song has been fed: separate what is still in flight
                    let e = min(sep.streamSamples, Int(Double(max(0, requestedEnd - dropped.load())) * Spec.sampleRate / inputRate))
                    do { try sep.finish(endSample: e, emit: emit) } catch { errorText = error.localizedDescription }
                    endSample = e
                    engine.setLiveEnd(frame: e)       // exactly what was produced
                    tracker.setEnd(seconds: Double(e) / Spec.sampleRate)
                    capture.discardAll()
                    if !featuresSent, let s0 = tracker.songStart {
                        featuresSent = true
                        featuresSink(LiveSongFeatures(features: tracker.features(), songStart: s0, complete: fromStart))
                    }
                } else {
                    var want = blockFrames
                    if requestedEnd >= 0 { want = min(want, Int(requestedEnd - consumed.load())) }
                    n = want > 0 ? capture.read(into: [bl, br], count: want) : 0
                    if n == 0 { Thread.sleep(forTimeInterval: 0.003) }
                }
                if n > 0 && pausedFlag.load() == 0 {
                    consumed.add(Int64(n))
                    for i in 0..<n { levelAcc += Double(bl[i] * bl[i] + br[i] * br[i]) * 0.5 }
                    levelCount += n
                    if levelCount >= Int(inputRate / 2) { level = (levelAcc / Double(levelCount)).squareRoot(); levelAcc = 0; levelCount = 0 }
                    do { try sep.push(left: bl, right: br, count: n, emit: emit) } catch { errorText = error.localizedDescription }
                } else if n > 0 {
                    consumed.add(Int64(n))   // paused: Music is paused too, so this is silence
                    dropped.add(Int64(n))
                }
                if tracker.songStart == nil, let s = sep.firstAudibleSample {
                    tracker.setSongStart(Double(s) / Spec.sampleRate)
                    lastRevision = -1   // send the schedule again with the song's start (the cues need it)
                }
                if countInPending {
                    if let s0 = tracker.songStart {
                        countInPending = false
                        let (set, _) = settingsSource()
                        let st = structureSource()
                        let heldIntro = st.hold && (st.introEnd ?? 0) > 0.5   // the held intro counts the band in itself
                        if !heldIntro, case .grid(let g)? = priorSource().0, let ci = LiveCountIn.make(songStart: s0, grid: g, settings: set) {
                            countInPlan = ci
                            shared.livePrerollFrames.store(Int64(ci.preroll * Spec.sampleRate))
                            countInSink(ci.clicks)
                            lastRevision = -1   // send the schedule with the count-in now
                            releaseHold = true
                        } else {
                            shared.liveHold.store(0)
                        }
                    } else if Double(sep.streamSamples) / Spec.sampleRate > 4 {
                        countInPending = false   // nothing audible yet: no count-in
                        shared.liveHold.store(0)
                    }
                }
                // click grid: advanced every ~0.25 s of audio, or when the settings change
                let (s, sv) = settingsSource()
                tracker.playbackSeconds = Double(shared.livePosition.load()) / Spec.sampleRate
                tracker.beatsPerBar = s.beatsPerBar
                let dr = downbeatReq.load()
                if dr != lastDownbeatReq {
                    lastDownbeatReq = dr
                    // what is heard now left the renderer a moment ago; aim at the beat being heard
                    tracker.setDownbeat(near: tracker.playbackSeconds - 0.03)
                }
                if tracker.frames - lastTrackerFrames >= Int(Spec.frameRate / 4) {
                    lastTrackerFrames = tracker.frames
                    tracker.update(follow: s.mode == .followSong)
                }
                if tracker.revision != lastRevision || sv != lastSettings {
                    lastRevision = tracker.revision
                    lastSettings = sv
                    scheduleSink(LiveCountIn.merged(countInPlan, tracker.schedule(s)), tracker.barLines(s), tracker.songStart, releaseHold)
                    releaseHold = false
                }
                let now = Date()
                if now.timeIntervalSince(lastStatus) > 0.25 {
                    lastStatus = now
                    var status = LiveStatus()
                    status.inputLevel = level
                    status.locked = tracker.isLocked
                    status.final = tracker.isFinal
                    status.fromCache = tracker.lock.fromCache
                    status.verified = tracker.verifiedTempo(shift: s.downbeatShift)
                    status.accentsPending = tracker.isLocked && !tracker.downbeatDecided
                    status.bpm = tracker.bpm.map { b in
                        if s.mode == .steady, let m = s.manualBPM { return m }
                        return b * s.tempoMultiplier
                    }
                    status.beats = tracker.beatTimes.count
                    status.streamSeconds = Double(sep.streamSamples) / Spec.sampleRate
                    status.playedSeconds = Double(shared.livePosition.load()) / Spec.sampleRate
                    status.bufferedSeconds = Double(out.availableToRead) / Spec.sampleRate
                    status.underruns = Int(shared.underruns.load())
                    status.inferenceSeconds = sep.averageInferenceSeconds
                    status.error = errorText
                    status.songStart = tracker.songStart
                    status.introHeldUntil = tracker.introHeldUntil
                    let endFrame = shared.liveEndFrame.load()
                    if endFrame >= 0 {
                        status.endSeconds = Double(endFrame) / Spec.sampleRate
                        status.ended = shared.livePosition.load() >= endFrame
                    }
                    statusSink(status)
                }
            }
        }
        th.name = "Drumless live separation"
        th.qualityOfService = .userInteractive
        worker = th
        th.start()
    }
}
