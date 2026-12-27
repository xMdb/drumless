import DrumlessCore
import Foundation

// Render-thread behaviour: no sample jumps when songs change, playback stops or a seek happens;
// the click on its own output stays in step with the music output; spoken cues play.

private func sineTrack(_ freq: Double, seconds: Double, amp: Float = 0.5, phase: Double = 0) -> TrackAudio {
    let n = Int(seconds * Spec.sampleRate)
    let dl = PCMStereo(count: n), dr = PCMStereo(count: n)
    for i in 0..<n {
        let v = amp * Float(sin(2 * .pi * freq * Double(i) / Spec.sampleRate + phase))
        dl.left[i] = v; dl.right[i] = v
    }
    return TrackAudio(drumless: dl, drums: dr)
}

/// Renders `blocks` buffers and returns the left channel.
private func renderMusic(_ r: MusicRenderer, blocks: Int, frames: Int = 512) -> [Float] {
    let l = UnsafeMutablePointer<Float>.allocate(capacity: frames), rr = UnsafeMutablePointer<Float>.allocate(capacity: frames)
    defer { l.deallocate(); rr.deallocate() }
    var out: [Float] = []
    for _ in 0..<blocks { _ = r.render(l: l, r: rr, frames: frames); out += UnsafeBufferPointer(start: l, count: frames) }
    return out
}

private func maxStep(_ x: [Float]) -> Float {
    var m: Float = 0
    for i in 1..<x.count { m = max(m, abs(x[i] - x[i - 1])) }
    return m
}

func runPlaybackTests() {
    print("Playback renderers (no clicks or bursts on song changes, stops and seeks)")
    // a 440 Hz sine at 0.5 never steps more than 0.5 * 2π * 440 / 44100 ≈ 0.031 between samples
    let natural: Float = 0.032
    do {
        let shared = RenderShared()
        let r = MusicRenderer(shared: shared)
        let a = sineTrack(440, seconds: 3), b = sineTrack(440, seconds: 3, phase: 2.1)
        shared.setTrack(a); shared.seekTarget.store(10_000); shared.seekSeq.add(1); shared.playing.store(1)
        var out = renderMusic(r, blocks: 20)
        // the app's load(new song) + play() in one go, between two render cycles
        shared.playing.store(0); shared.setTrack(b); shared.seekTarget.store(0); shared.seekSeq.add(1); shared.playing.store(1)
        out += renderMusic(r, blocks: 20)
        check(maxStep(Array(out.dropFirst(200))) < natural * 1.3, "song changed while playing: largest sample step \(maxStep(Array(out.dropFirst(200))))")
        // stop, then a new song a few cycles later
        shared.playing.store(0)
        out = renderMusic(r, blocks: 4)
        shared.setTrack(a); shared.seekTarget.store(30_000); shared.seekSeq.add(1); shared.playing.store(1)
        out += renderMusic(r, blocks: 20)
        check(maxStep(out) < natural * 1.3, "stop, then another song: largest step \(maxStep(out))")
        // seek while playing
        shared.seekTarget.store(77_777); shared.seekSeq.add(1)
        out = renderMusic(r, blocks: 20)
        check(maxStep(out) < natural * 1.3, "seek while playing: largest step \(maxStep(out))")
        // loop wrap at a point where the waveforms don't line up
        shared.loopStart.store(44_100); shared.loopEnd.store(44_100 + 10_007)
        shared.seekTarget.store(44_100); shared.seekSeq.add(1)
        out = renderMusic(r, blocks: 80)
        check(maxStep(out) < natural * 1.3, "loop wrap: largest step \(maxStep(out))")
        shared.loopStart.store(-1); shared.loopEnd.store(-1)
        // without the fades a switch jumps by up to the full amplitude: make sure the test can tell
        var raw: [Float] = []
        for i in 0..<1000 { raw.append(i < 500 ? a.drumless.left[10_000 + i] : b.drumless.left[i]) }
        check(maxStep(raw) > 0.2, "the test detects an unfaded switch (step \(maxStep(raw)))")
    }

    do {
        let shared = RenderShared()
        let lr = LiveRenderer(shared: shared)
        let ring = SPSCRing(channels: 4, minimumCapacity: 1 << 18)
        let n = 100_000
        var s0 = [Float](repeating: 0, count: n), z = [Float](repeating: 0, count: n)
        for i in 0..<n { s0[i] = 0.5 * Float(sin(2 * .pi * 440 * Double(i) / Spec.sampleRate)) }
        s0.withUnsafeBufferPointer { p in z.withUnsafeBufferPointer { q in _ = ring.write([p.baseAddress!, p.baseAddress!, q.baseAddress!, q.baseAddress!], count: n) } }
        shared.setLive(ring: ring); shared.liveSeq.add(1); shared.livePlaying.store(1); shared.liveActive.store(1)
        shared.liveSafetyFrames.store(2048)
        let frames = 512
        let l = UnsafeMutablePointer<Float>.allocate(capacity: frames), r = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer { l.deallocate(); r.deallocate() }
        var out: [Float] = []
        func run(_ k: Int) { for i in 0..<k { _ = lr.render(l: l, r: r, frames: frames, hostSeconds: Double(i) * 0.0116); out += UnsafeBufferPointer(start: l, count: frames) } }
        run(30)
        shared.livePlaying.store(0); run(5)      // pause
        shared.livePlaying.store(1); run(10)     // resume
        let ring2 = SPSCRing(channels: 4, minimumCapacity: 1 << 18)
        shared.setLive(ring: ring2); shared.liveSeq.add(1); run(5)   // a new stream (song change)
        shared.liveActive.store(0); run(3)
        check(maxStep(out) < natural * 1.3, "live: start, pause, resume, new stream, stop without a jump (largest step \(maxStep(out)))")
        let audible = out.filter { abs($0) > 0.01 }.count
        check(audible > 30 * frames / 2, "live: the stream actually played (\(audible) audible samples)")
    }

    print("Click on its own output (follows the music output's clock)")
    do {
        let shared = RenderShared(clickBank: SampleBank(name: "impulse", samples: [[1, 0, 0], [1, 0, 0], [1, 0, 0]]))
        var times: [Double] = [], levels: [UInt8] = []
        var t = 0.25
        while t < 70 { times.append(t); levels.append(1); t += 0.5 }
        shared.setSchedule(ClickSchedule(times: times, levels: levels))
        shared.setTrack(sineTrack(100, seconds: 1))
        shared.clickRoute.store(ClickRoute.separate.rawValue)
        shared.timeline.mainLatency.store(0.012)
        let main = ClickRenderer(shared: shared)
        let follower = FollowerClickRenderer(shared: shared)
        follower.ownLatency.store(0.0047)
        shared.seekTarget.store(0); shared.seekSeq.add(1); shared.playing.store(1)
        let sr = Spec.sampleRate
        let fMain = 512, fFol = 192
        let lm = UnsafeMutablePointer<Float>.allocate(capacity: fMain), lf = UnsafeMutablePointer<Float>.allocate(capacity: fFol)
        defer { lm.deallocate(); lf.deallocate() }
        // the follower device runs 60 ppm fast; its buffers start at an unrelated phase
        let ppm = 60e-6
        var hostMain = 100.0, hostFol = 100.0031
        var heard: [Double] = []
        var mainSilent = true
        while hostMain < 160 {
            let sMain = main.render(l: lm, r: nil, frames: fMain, hostSeconds: hostMain)
            if !sMain { mainSilent = false }
            hostMain += Double(fMain) / sr
            while hostFol < hostMain {
                _ = follower.render(l: lf, r: nil, frames: fFol, hostSeconds: hostFol)
                for j in 0..<fFol where lf[j] > 0.5 { heard.append(hostFol + Double(j) / (sr * (1 + ppm)) + 0.0047) }
                hostFol += Double(fFol) / (sr * (1 + ppm))
            }
        }
        check(mainSilent, "with the click on its own output, the music output plays no clicks")
        // click k (song time times[k]) is heard on the music output at 100 + times[k] + 0.012
        var worst = 0.0, matched = 0
        for h in heard {
            let k = Int(((h - 100 - 0.012) - 0.25) / 0.5 + 0.5)
            guard k >= 0 && k < times.count else { continue }
            worst = max(worst, abs(h - (100 + times[k] + 0.012))); matched += 1
        }
        check(matched >= 115 && matched == heard.count, "every click heard once on the click output (\(matched) of \(heard.count), expected ~119)")
        check(worst < 0.0015, "click output within \(String(format: "%.2f", worst * 1000)) ms of the music over 60 s, with a 60 ppm clock difference")
    }

    print("Spoken cues")
    do {
        let word: [Float] = [0.7, 0.7, 0.7, 0.7]
        let shared = RenderShared(clickBank: SampleBank(name: "silent", samples: [[0], [0], [0]]))
        shared.setCueBank(SampleBank(name: "cues", samples: Array(repeating: word, count: CueWord.allCases.count)))
        shared.setCues(ClickSchedule(times: [0.5], levels: [UInt8(CueWord.chorus.rawValue)]))
        shared.cuesOn.store(1); shared.cueGain.store(1)
        shared.seekTarget.store(0); shared.seekSeq.add(1); shared.playing.store(1)
        let cr = ClickRenderer(shared: shared)
        let f = 512
        let l = UnsafeMutablePointer<Float>.allocate(capacity: f); defer { l.deallocate() }
        var first = -1
        for b in 0..<100 {
            _ = cr.render(l: l, r: nil, frames: f, hostSeconds: Double(b))
            if first < 0, let j = (0..<f).first(where: { l[$0] > 0.5 }) { first = b * f + j }
        }
        check(first == 22_050, "a cue at 0.5 s starts on sample 22050 (got \(first))")
    }
}
