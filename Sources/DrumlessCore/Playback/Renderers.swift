import Foundation

/// State shared between the main thread and the audio render threads. Continuous parameters are
/// atomics. Object references (song, schedules, sample banks, the live ring) are swapped under a
/// `RenderLock` that the render threads only try to take: if it is busy they keep their previous
/// references for one more cycle. Replaced objects must stay alive for a few seconds after a swap
/// (`PlaybackEngine.retire`), so a render thread never reads freed memory.
public final class RenderShared: @unchecked Sendable {
    private let lock = RenderLock()
    // guarded by lock
    public private(set) var track: TrackAudio?
    public private(set) var schedule: ClickSchedule = .empty
    public private(set) var countIn: ClickSchedule = .empty
    public private(set) var cues: ClickSchedule = .empty
    public private(set) var countInCues: ClickSchedule = .empty
    public private(set) var clickBank: SampleBank
    public private(set) var cueBank: SampleBank = .empty
    public private(set) var liveRing: SPSCRing?
    public private(set) var liveSchedule: ClickSchedule = .empty
    public private(set) var liveCues: ClickSchedule = .empty
    public private(set) var version = 0

    public let playing = AtomicInt64(0)
    public let musicGain = AtomicDouble(1)
    public let drumGain = AtomicDouble(0)
    public let clickGain = AtomicDouble(0.8)
    public let clickOn = AtomicInt64(1)
    public let cueGain = AtomicDouble(0.8)
    public let cuesOn = AtomicInt64(0)
    /// `ClickRoute` raw value.
    public let clickRoute = AtomicInt64(ClickRoute.withMusic.rawValue)
    public let rate = AtomicDouble(1)
    public let seekSeq = AtomicInt64(0)
    public let seekTarget = AtomicInt64(0)
    public let countInFrames = AtomicInt64(0)
    public let loopStart = AtomicInt64(-1)
    public let loopEnd = AtomicInt64(-1)
    /// Latency of the time-pitch unit (frames), so the click lines up with the stretched song.
    public let clickLatencyFrames = AtomicDouble(0)
    public let position = AtomicInt64(0)
    public let ended = AtomicInt64(0)
    public let liveActive = AtomicInt64(0)
    public let liveSeq = AtomicInt64(0)
    public let livePosition = AtomicInt64(0)
    public let livePlaying = AtomicInt64(0)
    public let underruns = AtomicInt64(0)
    /// Live stream end (stream frame), -1 while the song is still coming in.
    public let liveEndFrame = AtomicInt64(-1)
    /// Audio buffered before live playback starts (and after a dropout), in frames.
    public let liveSafetyFrames = AtomicInt64(Int64(0.2 * Spec.sampleRate))
    /// Live count-in: while 1, a new stream doesn't start (the count-in isn't decided yet).
    public let liveHold = AtomicInt64(0)
    /// Live count-in: frames played before the stream's first sample. During them the stream's
    /// time runs from minus this to 0, so clicks and cues at negative stream times play first.
    public let livePrerollFrames = AtomicInt64(0)
    /// The music path's clock, for the separate click output.
    public let timeline = RenderTimeline()

    public init(clickBank: SampleBank = .clicks(.classic)) { self.clickBank = clickBank }

    /// Main thread: change object references.
    public func update(_ body: (RenderShared) -> Void) {
        lock.lock()
        body(self)
        version &+= 1
        lock.unlock()
    }
    public func setTrack(_ t: TrackAudio?) { update { $0.track = t } }
    public func setSchedule(_ s: ClickSchedule) { update { $0.schedule = s } }
    public func setCountIn(_ s: ClickSchedule, cues: ClickSchedule) { update { $0.countIn = s; $0.countInCues = cues } }
    public func setCues(_ s: ClickSchedule) { update { $0.cues = s } }
    public func setClickBank(_ b: SampleBank) { update { $0.clickBank = b } }
    public func setCueBank(_ b: SampleBank) { update { $0.cueBank = b } }
    public func setLive(ring: SPSCRing?) { update { $0.liveRing = ring; $0.liveSchedule = .empty; $0.liveCues = .empty } }
    public func setLiveSchedule(_ s: ClickSchedule) { update { $0.liveSchedule = s } }
    public func setLiveCues(_ s: ClickSchedule) { update { $0.liveCues = s } }

    /// Render thread: copy references if the lock is free. Returns false if it was busy.
    @inline(__always)
    public func tryRead(_ body: (RenderShared) -> Void) -> Bool {
        if !lock.tryLock() { return false }
        body(self)
        lock.unlock()
        return true
    }
}

/// The decoded song split into drumless + drums (drums = mix - drumless).
public final class TrackAudio: @unchecked Sendable {
    public let drumless: PCMStereo
    public let drums: PCMStereo
    public var count: Int { drumless.count }
    public init(drumless: PCMStereo, drums: PCMStereo) { self.drumless = drumless; self.drums = drums }
}

// MARK: - songs stored as files

/// Renders the separated song (drumless + adjustable drums). Render thread only.
///
/// No sample ever jumps: starting fades in over 2.9 ms; stopping, switching songs, seeking and
/// loop wraps fade (or crossfade) over 5.8 ms.
public final class MusicRenderer {
    let shared: RenderShared
    private var track: TrackAudio?
    private var version = -1
    private var lastSeek: Int64 = -1
    private var pos = 0
    private var countInLeft = 0
    private var wasPlaying = false
    private var fadeInLeft = 0
    private var xfadeLeft = 0
    private var xfadePos = 0
    private var xfadeTrack: TrackAudio?

    public init(shared: RenderShared) { self.shared = shared }

    @inline(__always)
    private func sample(_ t: TrackAudio, _ p: Int, _ mg: Float, _ dg: Float) -> (Float, Float) {
        if p < 0 || p >= t.count { return (0, 0) }
        return (t.drumless.left[p] * mg + t.drums.left[p] * dg, t.drumless.right[p] * mg + t.drums.right[p] * dg)
    }

    /// Returns true if the buffer is silent.
    public func render(l: UnsafeMutablePointer<Float>, r: UnsafeMutablePointer<Float>?, frames: Int) -> Bool {
        l.update(repeating: 0, count: frames)
        r?.update(repeating: 0, count: frames)
        let mg = Float(shared.musicGain.load()), dg = Float(shared.drumGain.load())
        let playingNow = shared.playing.load() != 0
        // Stopped (pause, song change, stop): fade out what was playing, with the song it was.
        if !playingNow {
            var wrote = false
            if wasPlaying, let t = track, countInLeft == 0 {
                let n = min(frames, Declick.fadeOut)
                for i in 0..<n {
                    let g = Float(n - i) / Float(n)
                    let (a, b) = sample(t, pos + i, mg, dg)
                    l[i] = a * g; r?[i] = b * g
                }
                wrote = true
            }
            wasPlaying = false
            xfadeLeft = 0
            _ = shared.tryRead { s in if s.version != self.version { self.track = s.track; self.version = s.version } }
            let seq = shared.seekSeq.load()
            if seq != lastSeek {
                lastSeek = seq
                pos = Int(shared.seekTarget.load())
                countInLeft = Int(shared.countInFrames.load())
            }
            return !wrote
        }
        // Playing. Whatever is about to replace the sound being heard (another song, a seek)
        // crossfades from it; starting from silence fades in.
        let prevPos = pos
        var oldTrack: TrackAudio? = nil
        _ = shared.tryRead { s in
            if s.version != self.version {
                if self.track !== s.track { oldTrack = self.track }
                self.track = s.track; self.version = s.version
            }
        }
        var jumped = oldTrack != nil
        let seq = shared.seekSeq.load()
        if seq != lastSeek {
            lastSeek = seq
            pos = Int(shared.seekTarget.load())
            countInLeft = Int(shared.countInFrames.load())
            jumped = true
        }
        if !wasPlaying {
            fadeInLeft = Declick.fadeIn; xfadeLeft = 0; xfadeTrack = nil
        } else if jumped {
            xfadeTrack = oldTrack; xfadeLeft = Declick.fadeOut; xfadePos = prevPos
            if countInLeft > 0 { fadeInLeft = 0 }
        }
        wasPlaying = true
        guard let t = track else { return true }
        let ls = Int(shared.loopStart.load()), le = Int(shared.loopEnd.load())
        let loop = ls >= 0 && le > ls
        let n = t.count
        for i in 0..<frames {
            if countInLeft > 0 {
                countInLeft -= 1
                if countInLeft == 0 { fadeInLeft = Declick.fadeIn }
                if xfadeLeft > 0, let old = xfadeTrack ?? track {   // the sound before the jump fades out
                    let g = Float(xfadeLeft) / Float(Declick.fadeOut)
                    let (oa, ob) = sample(old, xfadePos, mg, dg)
                    l[i] = oa * g; r?[i] = ob * g
                    xfadeLeft -= 1; xfadePos += 1
                    if xfadeLeft == 0 { xfadeTrack = nil }
                }
                continue
            }
            if loop && pos >= le {
                xfadeTrack = nil; xfadeLeft = Declick.fadeOut; xfadePos = pos
                pos = ls
            }
            if pos >= n { shared.ended.store(1) }
            var (a, b) = sample(t, pos, mg, dg)
            if xfadeLeft > 0 {
                let g = Float(xfadeLeft) / Float(Declick.fadeOut)
                let (oa, ob) = sample(xfadeTrack ?? t, xfadePos, mg, dg)
                a = a * (1 - g) + oa * g; b = b * (1 - g) + ob * g
                xfadeLeft -= 1; xfadePos += 1
                if xfadeLeft == 0 { xfadeTrack = nil }
            }
            if fadeInLeft > 0 {
                let g = 1 - Float(fadeInLeft) / Float(Declick.fadeIn)
                a *= g; b *= g
                fadeInLeft -= 1
            }
            l[i] = a; r?[i] = b
            pos += 1
        }
        shared.position.store(Int64(min(max(pos, 0), n)))
        return false
    }
}

/// Renders the metronome and spoken cues for songs stored as files, in song time (unaffected by
/// time-stretching). With the click on its own output it renders nothing here, but still
/// publishes the timeline that output follows.
public final class ClickRenderer {
    let shared: RenderShared
    private var schedule: ClickSchedule = .empty
    private var countIn: ClickSchedule = .empty
    private var cues: ClickSchedule = .empty
    private var countInCues: ClickSchedule = .empty
    private var bank: SampleBank?
    private var cueBank: SampleBank = .empty
    private var version = -1
    private var lastSeek: Int64 = -1
    private var pos: Double = 0            // song frames heard now
    private var songStart: Double = 0      // regular clicks start here (after a count-in)
    private var cursor = 0, ciCursor = 0, cueCursor = 0, ciCueCursor = 0
    private var voices = VoicePool()
    /// Spoken cues have their own channel: a click can never take a word's voice, or cut it.
    private var cueVoices = VoicePool()
    private var epoch: Int64 = 0
    private let sr = Spec.sampleRate

    public init(shared: RenderShared) { self.shared = shared }

    public func render(l: UnsafeMutablePointer<Float>, r: UnsafeMutablePointer<Float>?, frames: Int, hostSeconds: Double) -> Bool {
        l.update(repeating: 0, count: frames)
        r?.update(repeating: 0, count: frames)
        var resync = false
        _ = shared.tryRead { s in
            if s.version != self.version {
                if self.schedule !== s.schedule || self.countIn !== s.countIn || self.cues !== s.cues || self.countInCues !== s.countInCues { resync = true }
                self.schedule = s.schedule; self.countIn = s.countIn; self.cues = s.cues; self.countInCues = s.countInCues
                self.bank = s.clickBank; self.cueBank = s.cueBank; self.version = s.version
            }
        }
        let seq = shared.seekSeq.load()
        let rate = max(0.25, shared.rate.load())
        if seq != lastSeek {
            lastSeek = seq
            songStart = Double(shared.seekTarget.load()) - shared.clickLatencyFrames.load() * rate
            pos = songStart - Double(shared.countInFrames.load())
            voices.clear(); cueVoices.clear()
            resync = true
            epoch &+= 1
        }
        if resync {
            // regular clicks resume where the song resumes (not during the count-in silence)
            cursor = schedule.firstIndex(atOrAfter: max(pos, songStart) / sr)
            cueCursor = cues.firstIndex(atOrAfter: max(pos, songStart) / sr)
            ciCursor = countIn.firstIndex(atOrAfter: pos / sr)
            ciCueCursor = countInCues.firstIndex(atOrAfter: pos / sr)
        }
        let playing = shared.playing.load() != 0
        let separate = shared.clickRoute.load() == ClickRoute.separate.rawValue
        shared.timeline.publish(hostSeconds: hostSeconds, songSeconds: pos / sr, rate: rate, regularFrom: songStart / sr,
                                playing: playing, live: false, epoch: epoch)
        guard playing, let bank = bank else {
            // let ringing clicks finish instead of cutting them off
            if (voices.isSounding || cueVoices.isSounding), !separate { voices.render(into: l, r, frames: frames); cueVoices.render(into: l, r, frames: frames); return false }
            return true
        }
        let clickG: Float = shared.clickOn.load() != 0 ? Float(shared.clickGain.load()) : 0
        let cueG: Float = shared.cuesOn.load() != 0 ? Float(shared.cueGain.load()) : 0
        let ls = Double(shared.loopStart.load()), le = Double(shared.loopEnd.load())
        let loop = ls >= 0 && le > ls
        var done = 0
        while done < frames {
            var seg = frames - done
            if loop {
                if pos >= le {
                    pos = ls + (pos - le)
                    cursor = schedule.firstIndex(atOrAfter: pos / sr)
                    cueCursor = cues.firstIndex(atOrAfter: pos / sr)
                }
                let untilWrap = Int(ceil((le - pos) / rate))
                if untilWrap > 0 { seg = min(seg, untilWrap) }
            }
            let segEnd = pos + Double(seg) * rate
            let a = pos / sr, b = segEnd / sr, fps = sr / rate
            if !separate {
                if clickG > 0 {
                    fireEvents(schedule, &cursor, from: a, to: b, notBefore: songStart / sr, base: done, framesPerSecond: fps, bank: bank, gain: clickG, voices: &voices)
                    fireEvents(countIn, &ciCursor, from: a, to: b, notBefore: -.infinity, base: done, framesPerSecond: fps, bank: bank, gain: clickG, voices: &voices)
                }
                if cueG > 0 {
                    fireEvents(cues, &cueCursor, from: a, to: b, notBefore: songStart / sr, base: done, framesPerSecond: fps, bank: cueBank, gain: cueG, voices: &cueVoices)
                    fireEvents(countInCues, &ciCueCursor, from: a, to: b, notBefore: -.infinity, base: done, framesPerSecond: fps, bank: cueBank, gain: cueG, voices: &cueVoices)
                }
            }
            // keep the cursors moving either way
            skipEvents(schedule, &cursor, before: b); skipEvents(countIn, &ciCursor, before: b)
            skipEvents(cues, &cueCursor, before: b); skipEvents(countInCues, &ciCueCursor, before: b)
            pos = segEnd
            done += seg
        }
        if separate { voices.clear(); cueVoices.clear(); return true }
        voices.render(into: l, r, frames: frames); cueVoices.render(into: l, r, frames: frames)
        return false
    }
}

@inline(__always)
func skipEvents(_ s: ClickSchedule, _ c: inout Int, before t: Double) {
    let times = s.times
    while c < times.count && times[c] < t { c += 1 }
}

// MARK: - live mode

/// Plays the live (captured and separated) stream with its metronome and cues. Render thread only.
public final class LiveRenderer {
    let shared: RenderShared
    private var ring: SPSCRing?
    private var schedule: ClickSchedule = .empty
    private var cues: ClickSchedule = .empty
    private var bank: SampleBank?
    private var cueBank: SampleBank = .empty
    private var version = -1
    private var seq: Int64 = -1
    private var cursor = 0, cueCursor = 0
    private var voices = VoicePool()
    /// Spoken cues have their own channel: a click can never take a word's voice, or cut it.
    private var cueVoices = VoicePool()
    private var waiting = true
    private var countdown = 0
    private var prerollLeft = 0      // count-in frames still to play before the stream
    private var prerollTaken = false // this stream's count-in has started (it plays once)
    private var sounding = false     // the last buffer played audio (fade it out when that stops)
    private var fadeInLeft = 0
    private var epoch: Int64 = 0
    private let scratch: [UnsafeMutablePointer<Float>]
    private let sr = Spec.sampleRate
    static let maxFrames = 8192

    public init(shared: RenderShared) {
        self.shared = shared
        scratch = (0..<4).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: LiveRenderer.maxFrames)
            p.initialize(repeating: 0, count: LiveRenderer.maxFrames)
            return p
        }
    }
    deinit { scratch.forEach { $0.deallocate() } }

    /// Fades out the next few frames of `ring` (when playback stops or the stream is replaced).
    private func fadeOut(_ ring: SPSCRing, l: UnsafeMutablePointer<Float>, r: UnsafeMutablePointer<Float>?, frames: Int) -> Bool {
        let n = min(frames, Declick.fadeOut, LiveRenderer.maxFrames)
        let got = ring.read(scratch[0], scratch[1], scratch[2], scratch[3], count: n)
        guard got > 0 else { return false }
        let mg = Float(shared.musicGain.load()), dg = Float(shared.drumGain.load())
        for i in 0..<got {
            let g = Float(got - i) / Float(got)
            l[i] = (scratch[0][i] * mg + scratch[2][i] * dg) * g
            r?[i] = (scratch[1][i] * mg + scratch[3][i] * dg) * g
        }
        return true
    }

    public func render(l: UnsafeMutablePointer<Float>, r: UnsafeMutablePointer<Float>?, frames: Int, hostSeconds: Double) -> Bool {
        l.update(repeating: 0, count: frames)
        r?.update(repeating: 0, count: frames)
        let separate = shared.clickRoute.load() == ClickRoute.separate.rawValue
        let active = shared.liveActive.load() != 0
        // Live mode ended: fade out the old stream once, then silence.
        if !active {
            var wrote = false
            if sounding, let old = ring { wrote = fadeOut(old, l: l, r: r, frames: frames) }
            sounding = false
            shared.timeline.publish(hostSeconds: hostSeconds, songSeconds: 0, rate: 1, regularFrom: -.infinity, playing: false, live: true, epoch: epoch)
            _ = shared.tryRead { s in if s.version != self.version { self.ring = s.liveRing; self.version = s.version } }
            return !wrote
        }
        var newSchedule = false
        var replaced: SPSCRing? = nil
        _ = shared.tryRead { s in
            if s.version != self.version {
                if self.ring !== s.liveRing {
                    replaced = self.ring; self.ring = s.liveRing; self.waiting = true; self.countdown = 0
                    self.prerollTaken = false; self.prerollLeft = 0
                }
                if self.schedule !== s.liveSchedule || self.cues !== s.liveCues { self.schedule = s.liveSchedule; self.cues = s.liveCues; newSchedule = true }
                self.bank = s.clickBank; self.cueBank = s.cueBank
                self.version = s.version
            }
        }
        // a new stream replaced the one playing (song change, seek): fade the old one out first
        if let old = replaced, sounding {
            sounding = false
            epoch &+= 1
            shared.timeline.publish(hostSeconds: hostSeconds, songSeconds: 0, rate: 1, regularFrom: -.infinity, playing: false, live: true, epoch: epoch)
            return !fadeOut(old, l: l, r: r, frames: frames)
        }
        let sq = shared.liveSeq.load()
        if sq != seq { seq = sq; waiting = true; countdown = 0; voices.clear(); cueVoices.clear(); newSchedule = true; epoch &+= 1; prerollTaken = false; prerollLeft = 0 }
        guard let ring = ring else { return true }
        var streamPos = ring.totalRead
        if newSchedule {
            cursor = schedule.firstIndex(atOrAfter: Double(streamPos - prerollLeft) / sr)
            cueCursor = cues.firstIndex(atOrAfter: Double(streamPos - prerollLeft) / sr)
        }
        let avail = ring.availableToRead
        func idle() -> Bool {
            shared.timeline.publish(hostSeconds: hostSeconds, songSeconds: Double(streamPos) / sr, rate: 1, regularFrom: -.infinity,
                                    playing: false, live: true, epoch: epoch)
            return true
        }
        if shared.livePlaying.load() == 0 {   // paused: fade out once, then hold the buffer
            if sounding { sounding = false; let w = fadeOut(ring, l: l, r: r, frames: frames); _ = idle(); return !w }
            return idle()
        }
        // end of the song: play exactly up to the end frame, then silence (not a dropout)
        let endFrame = Int(shared.liveEndFrame.load())
        let remaining = endFrame >= 0 ? max(0, endFrame - streamPos) : Int.max
        if remaining == 0 { sounding = false; return idle() }
        let tailReady = endFrame >= 0 && avail >= remaining
        if waiting && prerollLeft == 0 {
            // the count-in isn't decided yet: the stream waits
            if shared.liveHold.load() != 0 && streamPos == 0 { return idle() }
            let safety = max(1024, Int(shared.liveSafetyFrames.load()))
            if avail > 0 && countdown == 0 { countdown = safety }
            if countdown > 0 && !tailReady {
                countdown -= frames
                if countdown > 0 { return idle() }
            }
            if avail < min(safety, frames) && !tailReady { countdown = 0; return idle() }
            waiting = false
            if !prerollTaken {
                prerollTaken = true
                if streamPos == 0 {
                    prerollLeft = max(0, Int(shared.livePrerollFrames.load()))
                    if prerollLeft > 0 {
                        cursor = schedule.firstIndex(atOrAfter: Double(-prerollLeft) / sr)
                        cueCursor = cues.firstIndex(atOrAfter: Double(-prerollLeft) / sr)
                    }
                }
            }
        }
        // the count-in: clicks and spoken counts at negative stream times, before the stream
        var off = 0
        if prerollLeft > 0 {
            let n = min(frames, prerollLeft, LiveRenderer.maxFrames)
            let from = Double(-prerollLeft) / sr, to = Double(-prerollLeft + n) / sr
            shared.timeline.publish(hostSeconds: hostSeconds, songSeconds: from, rate: 1, regularFrom: -.infinity,
                                    playing: true, live: true, epoch: epoch)
            if !separate, let bank = bank {
                if shared.clickOn.load() != 0 {
                    fireEvents(schedule, &cursor, from: from, to: to, notBefore: -.infinity, base: 0, framesPerSecond: sr, bank: bank,
                               gain: Float(shared.clickGain.load()), voices: &voices)
                }
                if shared.cuesOn.load() != 0 {
                    fireEvents(cues, &cueCursor, from: from, to: to, notBefore: -.infinity, base: 0, framesPerSecond: sr, bank: cueBank,
                               gain: Float(shared.cueGain.load()), voices: &cueVoices)
                }
            }
            skipEvents(schedule, &cursor, before: to); skipEvents(cues, &cueCursor, before: to)
            prerollLeft -= n
            off = n
            if off >= frames || prerollLeft > 0 {
                if !separate { voices.render(into: l, r, frames: off); cueVoices.render(into: l, r, frames: off) }
                return false
            }
            // the stream starts in this buffer, right after the count-in
            if avail == 0 { if !separate { voices.render(into: l, r, frames: off); cueVoices.render(into: l, r, frames: off) }; waiting = true; return false }
        }
        if !sounding { fadeInLeft = Declick.fadeIn }   // resuming after silence (start, pause, dropout)
        if off == 0 {
            shared.timeline.publish(hostSeconds: hostSeconds, songSeconds: Double(streamPos) / sr, rate: 1, regularFrom: -.infinity,
                                    playing: true, live: true, epoch: epoch)
        }
        let L = l + off, R = r.map { $0 + off }
        let want = min(frames - off, LiveRenderer.maxFrames, remaining)
        let got = ring.read(scratch[0], scratch[1], scratch[2], scratch[3], count: want)
        let mg = Float(shared.musicGain.load()), dg = Float(shared.drumGain.load())
        let a = scratch[0], b = scratch[1], c = scratch[2], d = scratch[3]
        let tail = got < want && remaining > got ? min(got, 64) : 0   // a dropout: fade the last frames
        for i in 0..<got {
            var g: Float = 1
            if fadeInLeft > 0 { g = 1 - Float(fadeInLeft) / Float(Declick.fadeIn); fadeInLeft -= 1 }
            if tail > 0 && i >= got - tail { g *= Float(got - i) / Float(tail) }
            L[i] = (a[i] * mg + c[i] * dg) * g
            R?[i] = (b[i] * mg + d[i] * dg) * g
        }
        if got < want { shared.underruns.add(1); waiting = true; countdown = 0 }
        sounding = got > 0 && tail == 0 && !(got < want && remaining > got)
        let from = Double(streamPos) / sr, to = Double(streamPos + got) / sr
        if !separate, let bank = bank {
            if shared.clickOn.load() != 0 {
                fireEvents(schedule, &cursor, from: from, to: to, notBefore: -.infinity, base: off, framesPerSecond: sr, bank: bank,
                           gain: Float(shared.clickGain.load()), voices: &voices)
            }
            if shared.cuesOn.load() != 0 {
                fireEvents(cues, &cueCursor, from: from, to: to, notBefore: -.infinity, base: off, framesPerSecond: sr, bank: cueBank,
                           gain: Float(shared.cueGain.load()), voices: &cueVoices)
            }
        }
        skipEvents(schedule, &cursor, before: to); skipEvents(cues, &cueCursor, before: to)
        if !separate { voices.render(into: l, r, frames: off + got); cueVoices.render(into: l, r, frames: off + got) }
        streamPos += got
        shared.livePosition.store(Int64(streamPos))
        return false
    }
}

// MARK: - the click on its own output

/// Renders the click and spoken cues on a second output (another device, or other channels of
/// the same interface), following the music path's published timeline. Each cycle maps its own
/// host time to song time through the latest timeline snapshot, so the two outputs stay in step
/// even though the devices have separate clocks, and each output's latency is taken into account.
public final class FollowerClickRenderer {
    let shared: RenderShared
    /// Seconds between rendering and hearing on this output.
    public let ownLatency = AtomicDouble(0)
    private var voices = VoicePool()
    /// Spoken cues have their own channel: a click can never take a word's voice, or cut it.
    private var cueVoices = VoicePool()
    private var version = -1
    private var schedule: ClickSchedule = .empty, countIn: ClickSchedule = .empty
    private var cues: ClickSchedule = .empty, countInCues: ClickSchedule = .empty
    private var liveSchedule: ClickSchedule = .empty, liveCues: ClickSchedule = .empty
    private var bank: SampleBank?
    private var cueBank: SampleBank = .empty
    private var cursors = [Int](repeating: 0, count: 6)
    private var expected: Double = .nan
    private var lastEpoch: Int64 = -1
    private var lastLive = false
    private let sr = Spec.sampleRate

    public init(shared: RenderShared) { self.shared = shared }

    public func render(l: UnsafeMutablePointer<Float>, r: UnsafeMutablePointer<Float>?, frames: Int, hostSeconds: Double) -> Bool {
        l.update(repeating: 0, count: frames)
        r?.update(repeating: 0, count: frames)
        var changed = false
        _ = shared.tryRead { s in
            if s.version != self.version {
                changed = self.schedule !== s.schedule || self.countIn !== s.countIn || self.cues !== s.cues || self.countInCues !== s.countInCues
                    || self.liveSchedule !== s.liveSchedule || self.liveCues !== s.liveCues
                self.schedule = s.schedule; self.countIn = s.countIn; self.cues = s.cues; self.countInCues = s.countInCues
                self.liveSchedule = s.liveSchedule; self.liveCues = s.liveCues
                self.bank = s.clickBank; self.cueBank = s.cueBank; self.version = s.version
            }
        }
        let separate = shared.clickRoute.load() == ClickRoute.separate.rawValue
        guard separate, let snap = shared.timeline.read(), snap.playing, let bank = bank else {
            expected = .nan
            if voices.isSounding || cueVoices.isSounding { voices.render(into: l, r, frames: frames); cueVoices.render(into: l, r, frames: frames); return false }
            return true
        }
        let rate = max(0.25, snap.rate)
        // song time heard on this output at the start of this buffer
        var s0 = snap.songSeconds + ((hostSeconds + ownLatency.load()) - (snap.hostSeconds + shared.timeline.mainLatency.load())) * rate
        let span = Double(frames) * rate / sr
        let jumped = expected.isNaN || abs(s0 - expected) > 0.05 || snap.epoch != lastEpoch || snap.live != lastLive
        // Continue seamlessly from the last buffer, pulled gently (at most 0.5 ms per buffer) toward
        // the music's clock, so separate device clocks can't drift apart. Real jumps resync.
        if !jumped { s0 = expected + max(-0.0005, min(0.0005, (s0 - expected) * 0.1)) }
        if jumped || changed {
            let regular = max(s0, snap.regularFrom)
            cursors[0] = schedule.firstIndex(atOrAfter: regular); cursors[1] = countIn.firstIndex(atOrAfter: s0)
            cursors[2] = cues.firstIndex(atOrAfter: regular); cursors[3] = countInCues.firstIndex(atOrAfter: s0)
            cursors[4] = liveSchedule.firstIndex(atOrAfter: s0); cursors[5] = liveCues.firstIndex(atOrAfter: s0)
            if jumped { voices.clear(); cueVoices.clear() }
        }
        lastEpoch = snap.epoch; lastLive = snap.live
        let clickG: Float = shared.clickOn.load() != 0 ? Float(shared.clickGain.load()) : 0
        let cueG: Float = shared.cuesOn.load() != 0 ? Float(shared.cueGain.load()) : 0
        let fps = sr / rate
        var a = s0
        var done = 0
        let ls = Double(shared.loopStart.load()) / sr, le = Double(shared.loopEnd.load()) / sr
        let loop = !snap.live && ls >= 0 && le > ls
        while done < frames {
            var seg = frames - done
            if loop {
                if a >= le {
                    a = ls + (a - le)
                    cursors[0] = schedule.firstIndex(atOrAfter: a); cursors[2] = cues.firstIndex(atOrAfter: a)
                }
                let untilWrap = Int(ceil((le - a) * fps))
                if untilWrap > 0 { seg = min(seg, untilWrap) }
            }
            let b = a + Double(seg) / fps
            if snap.live {
                if clickG > 0 { fireEvents(liveSchedule, &cursors[4], from: a, to: b, notBefore: -.infinity, base: done, framesPerSecond: fps, bank: bank, gain: clickG, voices: &voices) }
                if cueG > 0 { fireEvents(liveCues, &cursors[5], from: a, to: b, notBefore: -.infinity, base: done, framesPerSecond: fps, bank: cueBank, gain: cueG, voices: &cueVoices) }
            } else {
                if clickG > 0 {
                    fireEvents(schedule, &cursors[0], from: a, to: b, notBefore: snap.regularFrom, base: done, framesPerSecond: fps, bank: bank, gain: clickG, voices: &voices)
                    fireEvents(countIn, &cursors[1], from: a, to: b, notBefore: -.infinity, base: done, framesPerSecond: fps, bank: bank, gain: clickG, voices: &voices)
                }
                if cueG > 0 {
                    fireEvents(cues, &cursors[2], from: a, to: b, notBefore: snap.regularFrom, base: done, framesPerSecond: fps, bank: cueBank, gain: cueG, voices: &cueVoices)
                    fireEvents(countInCues, &cursors[3], from: a, to: b, notBefore: -.infinity, base: done, framesPerSecond: fps, bank: cueBank, gain: cueG, voices: &cueVoices)
                }
            }
            skipEvents(schedule, &cursors[0], before: b); skipEvents(countIn, &cursors[1], before: b)
            skipEvents(cues, &cursors[2], before: b); skipEvents(countInCues, &cursors[3], before: b)
            skipEvents(liveSchedule, &cursors[4], before: b); skipEvents(liveCues, &cursors[5], before: b)
            a = b
            done += seg
        }
        expected = a
        _ = span
        voices.render(into: l, r, frames: frames); cueVoices.render(into: l, r, frames: frames)
        return false
    }
}
