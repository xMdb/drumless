import AVFoundation
import DrumlessCore
import Foundation
import os

/// Synthesised click waveforms, immutable and readable from the render thread.
final class ClickBank: @unchecked Sendable {
    let sound: ClickSound
    let buffers: [UnsafeMutablePointer<Float>]
    let lengths: [Int]
    init(_ sound: ClickSound) {
        self.sound = sound
        var b: [UnsafeMutablePointer<Float>] = [], l: [Int] = []
        let custom = sound == .custom ? CustomClicks.levels() : nil
        for level in 0..<3 {
            let s = custom?[level] ?? ClickSynth.samples(sound, level: level)
            let p = UnsafeMutablePointer<Float>.allocate(capacity: max(1, s.count))
            s.withUnsafeBufferPointer { if let base = $0.baseAddress { p.initialize(from: base, count: s.count) } }
            b.append(p); l.append(s.count)
        }
        buffers = b; lengths = l
    }
    deinit { buffers.forEach { $0.deallocate() } }
}

/// The decoded song split into drumless + drums (drums = mix - drumless).
final class TrackAudio: @unchecked Sendable {
    let drumless: PCMStereo
    let drums: PCMStereo
    var count: Int { drumless.count }
    init(drumless: PCMStereo, drums: PCMStereo) { self.drumless = drumless; self.drums = drums }
}

/// State shared between the main thread and the audio render threads.
/// Continuous parameters are atomics; object references are handed over under a lock that the
/// render thread only *tries* to take (it keeps using its previous references if it can't).
final class RenderShared: @unchecked Sendable {
    private let lockPtr: UnsafeMutablePointer<os_unfair_lock>
    // guarded by lock
    private(set) var track: TrackAudio?
    private(set) var schedule: ClickSchedule = .empty
    private(set) var countIn: ClickSchedule = .empty
    private(set) var bank: ClickBank
    private(set) var liveRing: SPSCRing?
    private(set) var liveSchedule: ClickSchedule = .empty
    private(set) var version = 0

    let playing = AtomicInt64(0)
    let musicGain = AtomicDouble(1)
    let drumGain = AtomicDouble(0)
    let clickGain = AtomicDouble(0.8)
    let clickOn = AtomicInt64(1)
    let rate = AtomicDouble(1)
    let seekSeq = AtomicInt64(0)
    let seekTarget = AtomicInt64(0)
    let countInFrames = AtomicInt64(0)
    let loopStart = AtomicInt64(-1)
    let loopEnd = AtomicInt64(-1)
    let clickLatencyFrames = AtomicDouble(0)
    let position = AtomicInt64(0)
    let ended = AtomicInt64(0)
    let liveActive = AtomicInt64(0)
    let liveSeq = AtomicInt64(0)
    let livePosition = AtomicInt64(0)
    let liveBuffered = AtomicInt64(0)
    let livePlaying = AtomicInt64(0)
    let underruns = AtomicInt64(0)
    /// Live stream end (stream frame), -1 while the song is still coming in.
    let liveEndFrame = AtomicInt64(-1)
    /// Audio buffered before live playback starts (and after a dropout), in frames.
    let liveSafetyFrames = AtomicInt64(Int64(0.2 * Spec.sampleRate))

    init() {
        lockPtr = .allocate(capacity: 1)
        lockPtr.initialize(to: os_unfair_lock())
        bank = ClickBank(.classic)
    }
    deinit { lockPtr.deallocate() }

    /// Main thread: change object references.
    func update(_ body: (RenderShared) -> Void) {
        os_unfair_lock_lock(lockPtr)
        body(self)
        version &+= 1
        os_unfair_lock_unlock(lockPtr)
    }
    func setTrack(_ t: TrackAudio?) { update { $0.track = t } }
    func setSchedule(_ s: ClickSchedule) { update { $0.schedule = s } }
    func setCountIn(_ s: ClickSchedule) { update { $0.countIn = s } }
    func setBank(_ b: ClickBank) { update { $0.bank = b } }
    func setLive(ring: ClickRingPair?) { update { $0.liveRing = ring?.ring; $0.liveSchedule = .empty } }
    func setLiveSchedule(_ s: ClickSchedule) { update { $0.liveSchedule = s } }

    /// Render thread: copy references if the lock is free. Returns false if it was busy.
    @inline(__always)
    func tryRead(_ body: (RenderShared) -> Void) -> Bool {
        if !os_unfair_lock_trylock(lockPtr) { return false }
        body(self)
        os_unfair_lock_unlock(lockPtr)
        return true
    }
}

/// Wrapper so `setLive` can take nil cleanly.
struct ClickRingPair { let ring: SPSCRing }

/// Up to 16 overlapping click voices (render thread only).
struct VoicePool {
    var buf = [UnsafeMutablePointer<Float>?](repeating: nil, count: 16)
    var len = [Int](repeating: 0, count: 16)
    var pos = [Int](repeating: 0, count: 16)
    var start = [Int](repeating: 0, count: 16)
    var gain = [Float](repeating: 0, count: 16)

    mutating func trigger(_ bank: ClickBank, level: Int, at offset: Int, gain g: Float) {
        let lv = min(max(level, 0), 2)
        var slot = -1
        for i in 0..<16 where buf[i] == nil { slot = i; break }
        if slot < 0 {   // steal the oldest voice
            var best = 0
            for i in 1..<16 where pos[i] > pos[best] { best = i }
            slot = best
        }
        buf[slot] = bank.buffers[lv]; len[slot] = bank.lengths[lv]; pos[slot] = 0; start[slot] = offset; gain[slot] = g
    }

    mutating func render(into l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, frames: Int) {
        for v in 0..<16 {
            guard let b = buf[v] else { continue }
            var p = pos[v]
            let g = gain[v], n = len[v]
            var i = start[v]
            while i < frames && p < n {
                let x = b[p] * g
                l[i] += x; r[i] += x
                i += 1; p += 1
            }
            pos[v] = p
            start[v] = 0
            if p >= n { buf[v] = nil }
        }
    }

    mutating func clear() { for i in 0..<16 { buf[i] = nil } }
}

/// Renders the separated song (drumless + adjustable drums). Render thread only.
final class MusicRenderer {
    let shared: RenderShared
    private var track: TrackAudio?
    private var version = -1
    private var lastSeek: Int64 = -1
    private var pos = 0
    private var countInLeft = 0

    init(shared: RenderShared) { self.shared = shared }

    func render(frames: Int, abl: UnsafeMutablePointer<AudioBufferList>) -> Bool {
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        guard buffers.count >= 1, let l = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return true }
        let r = buffers.count > 1 ? (buffers[1].mData?.assumingMemoryBound(to: Float.self) ?? l) : l
        _ = shared.tryRead { s in
            if s.version != self.version { self.track = s.track; self.version = s.version }
        }
        let seq = shared.seekSeq.load()
        if seq != lastSeek {
            lastSeek = seq
            pos = Int(shared.seekTarget.load())
            countInLeft = Int(shared.countInFrames.load())
        }
        guard shared.playing.load() != 0, let t = track else {
            l.update(repeating: 0, count: frames)
            if r != l { r.update(repeating: 0, count: frames) }
            return true
        }
        let mg = Float(shared.musicGain.load()), dg = Float(shared.drumGain.load())
        let ls = Int(shared.loopStart.load()), le = Int(shared.loopEnd.load())
        let loop = ls >= 0 && le > ls
        let n = t.count
        let dl = t.drumless.left, dr = t.drumless.right, xl = t.drums.left, xr = t.drums.right
        for i in 0..<frames {
            if countInLeft > 0 { countInLeft -= 1; l[i] = 0; if r != l { r[i] = 0 }; continue }
            if loop && pos >= le { pos = ls }
            if pos >= n || pos < 0 {
                l[i] = 0; if r != l { r[i] = 0 }
                if pos >= n { shared.ended.store(1) }
                pos += 1
                continue
            }
            l[i] = dl[pos] * mg + xl[pos] * dg
            if r != l { r[i] = dr[pos] * mg + xr[pos] * dg }
            pos += 1
        }
        shared.position.store(Int64(min(pos, n)))
        return false
    }
}

/// Renders the metronome for the offline player, in song time (unaffected by time-stretching).
final class ClickRenderer {
    let shared: RenderShared
    private var schedule: ClickSchedule = .empty
    private var countIn: ClickSchedule = .empty
    private var bank: ClickBank?
    private var version = -1
    private var lastSeek: Int64 = -1
    private var pos: Double = 0            // song frames
    private var cursor = 0
    private var ciCursor = 0
    private var voices = VoicePool()
    private let sr = Spec.sampleRate

    init(shared: RenderShared) { self.shared = shared }

    func render(frames: Int, abl: UnsafeMutablePointer<AudioBufferList>) -> Bool {
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        guard buffers.count >= 1, let l = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return true }
        let r = buffers.count > 1 ? (buffers[1].mData?.assumingMemoryBound(to: Float.self) ?? l) : l
        l.update(repeating: 0, count: frames)
        if r != l { r.update(repeating: 0, count: frames) }
        var resync = false
        _ = shared.tryRead { s in
            if s.version != self.version {
                if self.schedule !== s.schedule || self.countIn !== s.countIn { resync = true }
                self.schedule = s.schedule; self.countIn = s.countIn; self.bank = s.bank; self.version = s.version
            }
        }
        let seq = shared.seekSeq.load()
        let rate = max(0.25, shared.rate.load())
        if seq != lastSeek {
            lastSeek = seq
            pos = Double(shared.seekTarget.load()) - shared.clickLatencyFrames.load() * rate - Double(shared.countInFrames.load())
            voices.clear()
            resync = true
        }
        if resync {
            // regular clicks resume where the song resumes (not during the count-in silence)
            let songStart = Double(shared.seekTarget.load()) - shared.clickLatencyFrames.load() * rate
            cursor = schedule.firstIndex(atOrAfter: max(pos, songStart) / sr)
            ciCursor = countIn.firstIndex(atOrAfter: pos / sr)
        }
        guard shared.playing.load() != 0, let bank = bank else { return true }
        let on = shared.clickOn.load() != 0
        let g = Float(shared.clickGain.load())
        let ls = Double(shared.loopStart.load()), le = Double(shared.loopEnd.load())
        let loop = ls >= 0 && le > ls
        var done = 0
        while done < frames {
            var seg = frames - done
            if loop {
                if pos >= le { pos = ls + (pos - le); cursor = schedule.firstIndex(atOrAfter: pos / sr) }
                let untilWrap = Int(ceil((le - pos) / rate))
                if untilWrap > 0 { seg = min(seg, untilWrap) }
            }
            let segEnd = pos + Double(seg) * rate
            if on {
                fire(schedule, &cursor, from: pos, to: segEnd, base: done, rate: rate, bank: bank, gain: g)
                fire(countIn, &ciCursor, from: pos, to: segEnd, base: done, rate: rate, bank: bank, gain: g)
            }
            pos = segEnd
            done += seg
        }
        voices.render(into: l, r, frames: frames)
        return false
    }

    @inline(__always)
    private func fire(_ s: ClickSchedule, _ c: inout Int, from a: Double, to b: Double, base: Int, rate: Double, bank: ClickBank, gain: Float) {
        let times = s.times, levels = s.levels
        let n = times.count
        while c < n {
            let t = times[c] * sr
            if t >= b { break }
            if t >= a {
                let off = base + Int((t - a) / rate)
                voices.trigger(bank, level: Int(levels[c]), at: off, gain: gain)
            }
            c += 1
        }
    }
}

/// Plays the live (captured & separated) stream with its metronome. Render thread only.
final class LiveRenderer {
    let shared: RenderShared
    private var ring: SPSCRing?
    private var schedule: ClickSchedule = .empty
    private var bank: ClickBank?
    private var version = -1
    private var seq: Int64 = -1
    private var cursor = 0
    private var voices = VoicePool()
    private var waiting = true
    private var countdown = 0
    private let scratch: [UnsafeMutablePointer<Float>]
    private let sr = Spec.sampleRate
    /// Extra wall-clock wait after the first audio arrives (absorbs processing jitter).
    /// Fallback when nothing has been configured.
    static let defaultSafetyFrames = Int(0.2 * Spec.sampleRate)

    init(shared: RenderShared) {
        self.shared = shared
        scratch = (0..<4).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
            p.initialize(repeating: 0, count: 8192)
            return p
        }
    }
    deinit { scratch.forEach { $0.deallocate() } }

    func render(frames: Int, abl: UnsafeMutablePointer<AudioBufferList>) -> Bool {
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        guard buffers.count >= 1, let l = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return true }
        let r = buffers.count > 1 ? (buffers[1].mData?.assumingMemoryBound(to: Float.self) ?? l) : l
        l.update(repeating: 0, count: frames)
        if r != l { r.update(repeating: 0, count: frames) }
        var newSchedule = false
        _ = shared.tryRead { s in
            if s.version != self.version {
                if self.ring !== s.liveRing { self.ring = s.liveRing; self.waiting = true; self.countdown = 0 }
                if self.schedule !== s.liveSchedule { self.schedule = s.liveSchedule; newSchedule = true }
                self.bank = s.bank
                self.version = s.version
            }
        }
        let sq = shared.liveSeq.load()
        if sq != seq { seq = sq; waiting = true; countdown = 0; voices.clear(); newSchedule = true }
        guard shared.liveActive.load() != 0, let ring = ring else { return true }
        var streamPos = ring.totalRead
        if newSchedule { cursor = schedule.firstIndex(atOrAfter: Double(streamPos) / sr) }
        let avail = ring.availableToRead
        shared.liveBuffered.store(Int64(avail))
        if shared.livePlaying.load() == 0 { return true }   // paused: hold the buffer
        // end of the song: play exactly up to the end frame, then silence (not a dropout)
        let endFrame = Int(shared.liveEndFrame.load())
        let remaining = endFrame >= 0 ? max(0, endFrame - streamPos) : Int.max
        if remaining == 0 { return true }
        let tailReady = endFrame >= 0 && avail >= remaining
        if waiting {
            let safety = max(1024, Int(shared.liveSafetyFrames.load()))
            if avail > 0 && countdown == 0 { countdown = safety }
            if countdown > 0 && !tailReady {
                countdown -= frames
                if countdown > 0 { return true }
            }
            if avail < min(safety, frames) && !tailReady { countdown = 0; return true }
            waiting = false
        }
        let want = min(frames, 8192, remaining)
        let got = ring.read(scratch[0], scratch[1], scratch[2], scratch[3], count: want)
        if got < want { shared.underruns.add(1); waiting = true; countdown = 0 }
        let mg = Float(shared.musicGain.load()), dg = Float(shared.drumGain.load())
        let a = scratch[0], b = scratch[1], c = scratch[2], d = scratch[3]
        for i in 0..<got {
            l[i] = a[i] * mg + c[i] * dg
            if r != l { r[i] = b[i] * mg + d[i] * dg }
        }
        if let bank = bank, shared.clickOn.load() != 0 {
            let g = Float(shared.clickGain.load())
            let from = Double(streamPos), to = Double(streamPos + got)
            let times = schedule.times, levels = schedule.levels
            while cursor < times.count {
                let t = times[cursor] * sr
                if t >= to { break }
                if t >= from { voices.trigger(bank, level: Int(levels[cursor]), at: Int(t - from), gain: g) }
                cursor += 1
            }
            voices.render(into: l, r, frames: got)
        }
        streamPos += got
        shared.livePosition.store(Int64(streamPos))
        return false
    }
}

/// AVAudioEngine graph: song -> time-pitch -> mixer, metronome -> mixer, live stream -> mixer.
final class PlaybackEngine {
    let shared = RenderShared()
    private let engine = AVAudioEngine()
    private let timePitch = AVAudioUnitTimePitch()
    private var musicNode: AVAudioSourceNode!
    private var clickNode: AVAudioSourceNode!
    private var liveNode: AVAudioSourceNode!
    private let musicRenderer: MusicRenderer
    private let clickRenderer: ClickRenderer
    private let liveRenderer: LiveRenderer
    private var retired: [(Date, AnyObject)] = []
    private var configObserver: NSObjectProtocol?
    private(set) var isRunning = false
    let format = AVAudioFormat(standardFormatWithSampleRate: Spec.sampleRate, channels: 2)!

    init() {
        musicRenderer = MusicRenderer(shared: shared)
        clickRenderer = ClickRenderer(shared: shared)
        liveRenderer = LiveRenderer(shared: shared)
        let mr = musicRenderer, cr = clickRenderer, lr = liveRenderer
        musicNode = AVAudioSourceNode(format: format) { isSilence, _, frameCount, abl -> OSStatus in
            isSilence.pointee = ObjCBool(mr.render(frames: Int(frameCount), abl: abl))
            return noErr
        }
        clickNode = AVAudioSourceNode(format: format) { isSilence, _, frameCount, abl -> OSStatus in
            isSilence.pointee = ObjCBool(cr.render(frames: Int(frameCount), abl: abl))
            return noErr
        }
        liveNode = AVAudioSourceNode(format: format) { isSilence, _, frameCount, abl -> OSStatus in
            isSilence.pointee = ObjCBool(lr.render(frames: Int(frameCount), abl: abl))
            return noErr
        }
        engine.attach(musicNode)
        engine.attach(timePitch)
        engine.attach(clickNode)
        engine.attach(liveNode)
        engine.connect(musicNode, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        engine.connect(clickNode, to: engine.mainMixerNode, format: format)
        engine.connect(liveNode, to: engine.mainMixerNode, format: format)
        timePitch.rate = 1
        timePitch.pitch = 0
        timePitch.overlap = 8
        timePitch.bypass = true
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.restartAfterConfigurationChange()
        }
    }

    deinit {
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
        engine.stop()
    }

    func start() throws {
        if engine.isRunning { isRunning = true; return }
        engine.prepare()
        try engine.start()
        isRunning = true
    }

    private func restartAfterConfigurationChange() {
        isRunning = false
        try? start()
    }

    /// Keep replaced objects alive briefly so the render thread never frees them.
    private func retire(_ o: AnyObject?) {
        let now = Date()
        retired.removeAll { now.timeIntervalSince($0.0) > 3 }
        if let o = o { retired.append((now, o)) }
    }

    // MARK: offline track

    func load(_ track: TrackAudio?) {
        shared.playing.store(0)
        retire(shared.track)
        shared.setTrack(track)
        shared.ended.store(0)
        seek(to: 0)
    }

    func setSchedule(_ s: ClickSchedule) { retire(shared.schedule); shared.setSchedule(s) }
    /// `force`: rebuild even if the sound is the same (new custom samples).
    func setClickSound(_ sound: ClickSound, force: Bool = false) {
        if shared.bank.sound == sound && !force { return }
        retire(shared.bank); shared.setBank(ClickBank(sound))
    }

    var positionFrames: Int { Int(shared.position.load()) }
    var isPlaying: Bool { shared.playing.load() != 0 }

    func seek(to frame: Int) {
        shared.countInFrames.store(0)
        retire(shared.countIn)
        shared.setCountIn(.empty)
        shared.seekTarget.store(Int64(max(0, frame)))
        shared.position.store(Int64(max(0, frame)))
        shared.seekSeq.add(1)
    }

    /// Start playback at `frame`, optionally after a one-bar count-in.
    func play(from frame: Int, countIn: ClickSchedule?, countInSeconds: Double) {
        shared.ended.store(0)
        let ci = countIn ?? .empty
        retire(shared.countIn)
        shared.setCountIn(ci)
        shared.countInFrames.store(Int64(max(0, countInSeconds) * Spec.sampleRate))
        shared.seekTarget.store(Int64(max(0, frame)))
        shared.seekSeq.add(1)
        shared.playing.store(1)
    }

    func pause() { shared.playing.store(0) }

    func setGains(music: Double, drums: Double, click: Double, clickOn: Bool) {
        shared.musicGain.store(music)
        shared.drumGain.store(drums)
        shared.clickGain.store(click)
        shared.clickOn.store(clickOn ? 1 : 0)
    }

    func setRate(_ r: Double) {
        let rate = min(max(r, 0.25), 2.0)
        timePitch.rate = Float(rate)
        timePitch.bypass = abs(rate - 1) < 0.001
        shared.rate.store(rate)
        let lat = timePitch.bypass ? 0 : timePitch.auAudioUnit.latency
        shared.clickLatencyFrames.store(lat * Spec.sampleRate)
        // re-sync the metronome with the song at the current position
        if isPlaying {
            shared.countInFrames.store(0)
            shared.seekTarget.store(shared.position.load())
            shared.seekSeq.add(1)
        }
    }

    func setLoop(start: Int?, end: Int?) {
        if let s = start, let e = end, e > s {
            shared.loopStart.store(Int64(s)); shared.loopEnd.store(Int64(e))
        } else {
            shared.loopStart.store(-1); shared.loopEnd.store(-1)
        }
    }

    // MARK: live

    func startLive(ring: SPSCRing) {
        shared.playing.store(0)
        shared.liveEndFrame.store(-1)
        retire(shared.liveRing)
        shared.setLive(ring: ClickRingPair(ring: ring))
        shared.liveSeq.add(1)
        shared.livePlaying.store(1)
        shared.liveActive.store(1)
    }

    func setLiveSchedule(_ s: ClickSchedule) { retire(shared.liveSchedule); shared.setLiveSchedule(s) }
    func setLivePlaying(_ p: Bool) { shared.livePlaying.store(p ? 1 : 0) }
    /// Seconds of audio to buffer before live playback starts: covers the engine's output
    /// granularity and inference-time jitter.
    func setLiveSafety(seconds: Double) { shared.liveSafetyFrames.store(Int64(max(0.1, seconds) * Spec.sampleRate)) }
    /// The live song ends at this stream frame (-1: not known yet).
    func setLiveEnd(frame: Int) { shared.liveEndFrame.store(Int64(frame)) }

    func stopLive() {
        shared.liveActive.store(0)
        retire(shared.liveRing)
        retire(shared.liveSchedule)
        shared.setLive(ring: nil)
    }

    var livePositionFrames: Int { Int(shared.livePosition.load()) }
    var liveBufferedFrames: Int { Int(shared.liveBuffered.load()) }
}
