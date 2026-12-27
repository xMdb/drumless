import AVFoundation
import DrumlessCore
import Foundation

/// AVAudioEngine graph: song -> time-pitch -> mixer, metronome + cues -> mixer, live stream -> mixer.
/// The renderers themselves live in DrumlessCore (Playback/Renderers.swift); this class owns the
/// engine, hands the renderers their buffers and keeps replaced objects alive for a while.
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
    /// The click and cues on their own output (nil: they play with the music).
    private(set) var clickOutput: ClickOutput?
    /// The click's own output device went away; the click now plays with the music.
    var onClickOutputLost: (() -> Void)?

    init() {
        musicRenderer = MusicRenderer(shared: shared)
        clickRenderer = ClickRenderer(shared: shared)
        liveRenderer = LiveRenderer(shared: shared)
        let mr = musicRenderer, cr = clickRenderer, lr = liveRenderer
        musicNode = AVAudioSourceNode(format: format) { isSilence, _, frameCount, abl -> OSStatus in
            let (l, r) = PlaybackEngine.channels(abl)
            if let l = l { isSilence.pointee = ObjCBool(mr.render(l: l, r: r, frames: Int(frameCount))) }
            return noErr
        }
        clickNode = AVAudioSourceNode(format: format) { isSilence, ts, frameCount, abl -> OSStatus in
            let (l, r) = PlaybackEngine.channels(abl)
            if let l = l { isSilence.pointee = ObjCBool(cr.render(l: l, r: r, frames: Int(frameCount), hostSeconds: HostClock.seconds(ts))) }
            return noErr
        }
        liveNode = AVAudioSourceNode(format: format) { isSilence, ts, frameCount, abl -> OSStatus in
            let (l, r) = PlaybackEngine.channels(abl)
            if let l = l { isSilence.pointee = ObjCBool(lr.render(l: l, r: r, frames: Int(frameCount), hostSeconds: HostClock.seconds(ts))) }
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

    /// Left/right buffers of a render call (right is nil for a mono output).
    @inline(__always)
    static func channels(_ abl: UnsafeMutablePointer<AudioBufferList>) -> (UnsafeMutablePointer<Float>?, UnsafeMutablePointer<Float>?) {
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        guard buffers.count >= 1, let l = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return (nil, nil) }
        let r = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : nil
        return (l, r)
    }

    func start() throws {
        if engine.isRunning { isRunning = true; return }
        engine.prepare()
        try engine.start()
        isRunning = true
        shared.timeline.mainLatency.store(engine.outputNode.presentationLatency)
    }

    private func restartAfterConfigurationChange() {
        isRunning = false
        try? start()
    }

    /// Keep replaced objects alive briefly so the render threads never free them.
    private func retire(_ o: AnyObject?) {
        let now = Date()
        retired.removeAll { now.timeIntervalSince($0.0) > 3 }
        if let o = o { retired.append((now, o)) }
    }

    // MARK: songs stored as files

    func load(_ track: TrackAudio?) {
        shared.playing.store(0)
        retire(shared.track)
        shared.setTrack(track)
        shared.ended.store(0)
        seek(to: 0)
    }

    func setSchedule(_ s: ClickSchedule) { retire(shared.schedule); shared.setSchedule(s) }
    func setCues(_ s: ClickSchedule) { retire(shared.cues); shared.setCues(s) }

    /// `force`: rebuild even if the sound is the same (new custom samples).
    func setClickSound(_ sound: ClickSound, force: Bool = false) {
        if shared.clickBank.name == "click:" + sound.rawValue && !force { return }
        retire(shared.clickBank)
        shared.setClickBank(.clicks(sound, custom: sound == .custom ? CustomClicks.levels() : nil))
    }

    func setCueBank(_ bank: SampleBank) { retire(shared.cueBank); shared.setCueBank(bank) }

    var positionFrames: Int { Int(shared.position.load()) }
    var isPlaying: Bool { shared.playing.load() != 0 }

    func seek(to frame: Int) {
        shared.countInFrames.store(0)
        retire(shared.countIn); retire(shared.countInCues)
        shared.setCountIn(.empty, cues: .empty)
        shared.seekTarget.store(Int64(max(0, frame)))
        shared.position.store(Int64(max(0, frame)))
        shared.seekSeq.add(1)
    }

    /// Start playback at `frame`, optionally after a count-in (clicks and spoken counts).
    func play(from frame: Int, countIn: ClickSchedule?, countInCues: ClickSchedule? = nil, countInSeconds: Double) {
        shared.ended.store(0)
        retire(shared.countIn); retire(shared.countInCues)
        shared.setCountIn(countIn ?? .empty, cues: countInCues ?? .empty)
        shared.countInFrames.store(Int64(max(0, countInSeconds) * Spec.sampleRate))
        shared.seekTarget.store(Int64(max(0, frame)))
        shared.seekSeq.add(1)
        shared.playing.store(1)
    }

    func pause() { shared.playing.store(0) }

    func setGains(music: Double, drums: Double, click: Double, clickOn: Bool, cues: Double, cuesOn: Bool) {
        shared.musicGain.store(music)
        shared.drumGain.store(drums)
        shared.clickGain.store(click)
        shared.clickOn.store(clickOn ? 1 : 0)
        shared.cueGain.store(cues)
        shared.cuesOn.store(cuesOn ? 1 : 0)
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
        retire(shared.liveRing); retire(shared.liveSchedule); retire(shared.liveCues)
        shared.setLive(ring: ring)
        shared.liveSeq.add(1)
        shared.livePlaying.store(1)
        shared.liveActive.store(1)
    }

    func setLiveSchedule(_ s: ClickSchedule) { retire(shared.liveSchedule); shared.setLiveSchedule(s) }
    func setLiveCues(_ s: ClickSchedule) { retire(shared.liveCues); shared.setLiveCues(s) }
    func setLivePlaying(_ p: Bool) { shared.livePlaying.store(p ? 1 : 0) }
    /// Seconds of audio to buffer before live playback starts: covers the engine's output
    /// granularity and inference-time jitter.
    func setLiveSafety(seconds: Double) { shared.liveSafetyFrames.store(Int64(max(0.1, seconds) * Spec.sampleRate)) }
    /// The live song ends at this stream frame (-1: not known yet).
    func setLiveEnd(frame: Int) { shared.liveEndFrame.store(Int64(frame)) }

    func stopLive() {
        shared.liveActive.store(0)
        retire(shared.liveRing); retire(shared.liveSchedule); retire(shared.liveCues)
        shared.setLive(ring: nil)
    }

    var livePositionFrames: Int { Int(shared.livePosition.load()) }
    var liveBufferedFrames: Int { Int(shared.liveBuffered.load()) }

    // MARK: click on its own output

    /// Sends the click and spoken cues to another device (or other channels of this one).
    /// nil: back to playing them with the music.
    func routeClick(to target: ClickOutput.Target?) throws {
        clickOutput?.stop()
        clickOutput = nil
        guard let t = target else {
            shared.clickRoute.store(ClickRoute.withMusic.rawValue)
            return
        }
        let out = ClickOutput(shared: shared)
        try out.start(t)
        out.onLost = { [weak self, weak out] in
            guard let self, let out, self.clickOutput === out else { return }
            self.clickOutput = nil
            self.shared.clickRoute.store(ClickRoute.withMusic.rawValue)
            self.onClickOutputLost?()
        }
        clickOutput = out
        shared.timeline.mainLatency.store(engine.outputNode.presentationLatency)
        shared.clickRoute.store(ClickRoute.separate.rawValue)
    }
}
