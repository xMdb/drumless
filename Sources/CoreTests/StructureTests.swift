import DrumlessCore
import Foundation

// Song structure on synthetic songs whose answer is known: tempo changes, free time, intro,
// outro and repeated sections. The suites follow the published structure of the songs the user
// named (movement times from Wikipedia, tempos from Hooktheory where it lists them, the rest
// estimated); they are synthetic, so they test the analysis, not the recordings.

struct SynthPart {
    /// groove: kick, snare, hi-hats. ska: the same drums plus a loud chord stab on every off-beat
    /// (the guitar "skank"), which pulls beat trackers towards the off-beats.
    enum Feel { case groove, light, ska, none }
    var kind: SongSection.Kind
    var bars: Int
    /// nil: free time (no pulse)
    var bpm: Double?
    var feel: Feel = .groove
    /// chord roots (MIDI) per bar, repeating
    var chords: [Int] = [48, 53, 55, 50]
    var gain: Float = 1
    var fade = false
    var beatsPerBar = 4
}

struct SynthSong {
    var mix: PCMStereo
    var drums: PCMStereo
    var music: PCMStereo
    var duration: Double
    /// truth
    var partStarts: [Double]
    var tempoStarts: [(Double, Double?)]
    var introEnd: Double?
    var outroStart: Double?
}

private struct Noise {
    var s: UInt64
    mutating func next() -> Float { s = s &* 6364136223846793005 &+ 1442695040888963407; return Float(Int64(bitPattern: s >> 11) % 2_000_000) / 1_000_000 - 1 }
}

func synthesizeSong(_ parts: [SynthPart], seed: UInt64 = 7) -> SynthSong {
    let sr = Spec.sampleRate
    // part lengths
    var lengths: [Double] = []
    for p in parts { lengths.append(p.bpm.map { Double(p.bars * p.beatsPerBar) * 60 / $0 } ?? Double(p.bars) * 2.5) }
    let duration = lengths.reduce(0, +) + 1.0
    let n = Int(duration * sr)
    let drums = PCMStereo(count: n), music = PCMStereo(count: n)
    var noise = Noise(s: seed)
    // one-shots
    let kick: [Float] = (0..<Int(0.18 * sr)).map { i in
        let t = Double(i) / sr; let f = 50 + 70 * exp(-t * 30)
        return Float(0.8 * sin(2 * .pi * f * t) * exp(-t * 18))
    }
    let snare: [Float] = (0..<Int(0.14 * sr)).map { i in
        let t = Double(i) / sr
        return Float(0.35 * sin(2 * .pi * 190 * t) * exp(-t * 30)) + noise.next() * Float(0.45 * exp(-t * 25))
    }
    var prev: Float = 0
    let hat: [Float] = (0..<Int(0.04 * sr)).map { i in
        let x = noise.next(); let y = x - prev; prev = x
        return y * Float(0.12 * exp(-Double(i) / sr * 90))
    }
    func add(_ buf: PCMStereo, _ s: [Float], at t: Double, gain: Float) {
        let a = Int(t * sr)
        for (k, v) in s.enumerated() where a + k < n && a + k >= 0 { buf.left[a + k] += v * gain; buf.right[a + k] += v * gain }
    }
    func tone(_ midi: Int, from t0: Double, to t1: Double, amp: Float, bright: Bool, swell: Bool = false) {
        let f = 440 * pow(2, Double(midi - 69) / 12)
        let a = max(0, Int(t0 * sr)), b = min(n, Int(t1 * sr))
        guard b > a else { return }
        let len = Double(b - a)
        for i in a..<b {
            let x = Double(i - a)
            let env = min(1, x / (0.02 * sr)) * min(1, (len - x) / (0.05 * sr)) * (swell ? 0.6 + 0.4 * sin(.pi * x / len) : 1)
            let ph = 2 * .pi * f * Double(i) / sr
            var v = sin(ph) + 0.4 * sin(2 * ph) + 0.2 * sin(3 * ph)
            if bright { v += 0.25 * sin(4 * ph) + 0.15 * sin(5 * ph) }
            let s = Float(env) * amp * Float(v)
            music.left[i] += s; music.right[i] += s
        }
    }
    var t = 0.5
    var partStarts: [Double] = [], tempoStarts: [(Double, Double?)] = []
    var introEnd: Double? = nil, outroStart: Double? = nil
    for (pi, p) in parts.enumerated() {
        partStarts.append(t)
        if tempoStarts.last.map({ !($0.1 == p.bpm) }) ?? true { tempoStarts.append((t, p.bpm)) }
        if p.kind == .intro { introEnd = t + lengths[pi] }
        if p.kind == .outro && outroStart == nil { outroStart = t }
        let barLen = p.bpm.map { Double(p.beatsPerBar) * 60 / $0 } ?? 2.5
        for bar in 0..<p.bars {
            let b0 = t + Double(bar) * barLen
            let root = p.chords[bar % p.chords.count]
            let fade: Float = p.fade ? max(0.05, 1 - Float(bar) / Float(max(1, p.bars))) : 1
            let g = p.gain * fade
            let chorus = p.kind == .chorus
            if p.bpm == nil {
                // free time: chords that swell and change at uneven times
                tone(root + 12, from: b0, to: b0 + barLen * 1.1, amp: 0.05 * g, bright: false, swell: true)
                tone(root + 16, from: b0 + 0.3, to: b0 + barLen * 1.05, amp: 0.04 * g, bright: false, swell: true)
                tone(root + 19, from: b0 + 0.7, to: b0 + barLen, amp: 0.04 * g, bright: false, swell: true)
                continue
            }
            let beat = 60 / p.bpm!
            tone(root + 12, from: b0, to: b0 + barLen, amp: 0.035 * g, bright: chorus)
            tone(root + 16 - (bar % 2), from: b0, to: b0 + barLen, amp: 0.03 * g, bright: chorus)
            tone(root + 19, from: b0, to: b0 + barLen, amp: 0.03 * g, bright: chorus)
            if chorus { tone(root + 24, from: b0, to: b0 + barLen, amp: 0.03 * g, bright: true) }
            for k in 0..<p.beatsPerBar {
                let bt = b0 + Double(k) * beat
                tone(root - 12 + (k == 2 ? 7 : 0), from: bt, to: bt + beat * 0.9, amp: 0.06 * g, bright: false)
                switch p.feel {
                case .none: break
                case .groove, .light, .ska:
                    let dg: Float = (p.feel == .light ? 0.5 : 1) * g * (chorus ? 1.25 : 1)
                    if p.feel == .ska {
                        // short, bright, loud chord stabs on the "and"
                        let off = bt + beat / 2
                        tone(root + 12, from: off, to: off + 0.11, amp: 0.10 * g, bright: true)
                        tone(root + 16, from: off, to: off + 0.11, amp: 0.08 * g, bright: true)
                        tone(root + 19, from: off, to: off + 0.11, amp: 0.08 * g, bright: true)
                    }
                    if k == 0 || (k == 2 && p.beatsPerBar == 4) { add(drums, kick, at: bt, gain: dg) }
                    if k % 2 == 1 { add(drums, snare, at: bt, gain: dg) }
                    add(drums, hat, at: bt, gain: dg)
                    add(drums, hat, at: bt + beat / 2, gain: dg * 0.7)
                }
            }
        }
        t += lengths[pi]
    }
    let mix = PCMStereo(count: n)
    for i in 0..<n { mix.left[i] = drums.left[i] + music.left[i]; mix.right[i] = drums.right[i] + music.right[i] }
    return SynthSong(mix: mix, drums: drums, music: music, duration: duration, partStarts: partStarts,
                     tempoStarts: tempoStarts, introEnd: introEnd, outroStart: outroStart)
}

/// Structure of a synthetic song, analysed the way the app analyses files.
func analyzeSynth(_ s: SynthSong) -> (SongStructure, BeatAnalysis) {
    let f = RhythmFeatures.extract(mix: s.mix, drums: s.drums, drumless: s.music)
    let a = RhythmAnalyzer.analyze(f, beatsPerBar: 4)
    return (StructureAnalyzer.analyze(f, analysis: a, beatsPerBar: 4, duration: s.duration), a)
}

private func fmt(_ t: Double) -> String { String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60)) }

func checkTempoMap(_ name: String, _ s: SynthSong, _ st: SongStructure) {
    let truth = s.tempoStarts
    let got = st.tempo.map { "\(fmt($0.start)) \($0.bpm.map { String(format: "%.1f", $0) } ?? "free")" }.joined(separator: ", ")
    check(st.tempo.count == truth.count, "\(name): \(truth.count) tempo segments found (got \(st.tempo.count): \(got))")
    guard st.tempo.count == truth.count else { return }
    var worstStart = 0.0, worstBPM = 0.0
    for (i, (seg, tr)) in zip(st.tempo, truth).enumerated() {
        let bar = tr.1.map { 240 / $0 } ?? 2.5
        if i > 0 { worstStart = max(worstStart, abs(seg.start - tr.0) / bar) }
        switch (seg.bpm, tr.1) {
        case let (g?, w?): worstBPM = max(worstBPM, abs(g / w - 1))
        case (nil, nil): break
        default: worstBPM = 1
        }
    }
    check(worstStart <= 1.0, "\(name): tempo changes within \(String(format: "%.2f", worstStart)) bar of the truth")
    check(worstBPM <= 0.01, "\(name): every tempo within \(String(format: "%.2f", worstBPM * 100)) % (\(got))")
}

func runStructureTests() {
    print("Song structure (synthetic songs with a known answer)")
    let t0 = Date()
    // a pop song: intro without drums, verses, choruses, bridge, outro without drums
    let pop = synthesizeSong([
        SynthPart(kind: .intro, bars: 4, bpm: 120, feel: .none, chords: [48, 53], gain: 0.6),
        SynthPart(kind: .verse, bars: 8, bpm: 120, chords: [45, 41, 48, 43]),
        SynthPart(kind: .chorus, bars: 8, bpm: 120, chords: [48, 43, 45, 41], gain: 1.5),
        SynthPart(kind: .verse, bars: 8, bpm: 120, chords: [45, 41, 48, 43]),
        SynthPart(kind: .chorus, bars: 8, bpm: 120, chords: [48, 43, 45, 41], gain: 1.5),
        SynthPart(kind: .bridge, bars: 8, bpm: 120, chords: [50, 52, 53, 55], gain: 1.0),
        SynthPart(kind: .chorus, bars: 8, bpm: 120, chords: [48, 43, 45, 41], gain: 1.5),
        SynthPart(kind: .outro, bars: 4, bpm: 120, feel: .none, chords: [48, 53], gain: 0.6, fade: true),
    ])
    let (ps, pa) = analyzeSynth(pop)
    check(ps.tempo.count == 1 && abs((ps.tempo[0].bpm ?? 0) - 120) < 0.5, "steady pop song: one tempo, 120 BPM (got \(ps.tempo.map { $0.bpm ?? 0 }), analysis \(String(format: "%.2f", pa.bpm)))")
    check(ps.introEnd.map { abs($0 - pop.introEnd!) <= 2.0 } ?? false, "pop song: intro ends at \(fmt(pop.introEnd!)) (found \(ps.introEnd.map(fmt) ?? "none"))")
    check(ps.outroStart.map { abs($0 - pop.outroStart!) <= 2.0 } ?? false, "pop song: outro starts at \(fmt(pop.outroStart!)) (found \(ps.outroStart.map(fmt) ?? "none"))")
    let truthStarts = pop.partStarts
    let found = ps.sections.map(\.start)
    let hits = truthStarts.dropFirst().filter { t in found.contains { abs($0 - t) <= 2.0 } }.count
    check(hits >= truthStarts.count - 2, "pop song: \(hits) of \(truthStarts.count - 1) section changes found (\(ps.displayLabels().joined(separator: ", ")))")
    let choruses = zip(pop.partStarts, [SongSection.Kind.intro, .verse, .chorus, .verse, .chorus, .bridge, .chorus, .outro]).filter { $0.1 == .chorus }.map(\.0)
    let chorusHits = choruses.filter { c in ps.section(at: c + 4)?.kind == .chorus }.count
    check(chorusHits >= 2, "pop song: \(chorusHits) of 3 choruses named chorus")

    // steady from the first to the last bar: no intro, no outro, one tempo
    let steady = synthesizeSong([SynthPart(kind: .verse, bars: 24, bpm: 97), SynthPart(kind: .chorus, bars: 16, bpm: 97, gain: 1.4)])
    let (ss, _) = analyzeSynth(steady)
    check(ss.tempo.count == 1 && ss.introEnd == nil && ss.outroStart == nil, "drums from start to end: no intro, no outro, one tempo (\(ss.tempo.count) segments, intro \(ss.introEnd.map(fmt) ?? "none"), outro \(ss.outroStart.map(fmt) ?? "none"))")

    // modelled on "Jesus of Suburbia": five movements, 0:00 / 1:51 / 3:42 / 5:25 / 6:30
    let jos = synthesizeSong([
        SynthPart(kind: .intro, bars: 4, bpm: 143, feel: .none, gain: 0.7),
        SynthPart(kind: .verse, bars: 28, bpm: 143), SynthPart(kind: .chorus, bars: 34, bpm: 143, chords: [48, 43, 45, 41], gain: 1.4),
        SynthPart(kind: .verse, bars: 34, bpm: 152, chords: [50, 45, 47, 43]), SynthPart(kind: .chorus, bars: 36, bpm: 152, chords: [52, 47, 48, 45], gain: 1.4),
        SynthPart(kind: .verse, bars: 36, bpm: 166, chords: [45, 48, 43, 50]), SynthPart(kind: .chorus, bars: 35, bpm: 166, chords: [43, 48, 50, 45], gain: 1.4),
        SynthPart(kind: .verse, bars: 24, bpm: 89, feel: .light, chords: [41, 48, 45, 43]),
        SynthPart(kind: .verse, bars: 50, bpm: 176, chords: [48, 53, 55, 50]), SynthPart(kind: .chorus, bars: 52, bpm: 176, chords: [53, 48, 50, 55], gain: 1.4),
        SynthPart(kind: .outro, bars: 6, bpm: 176, feel: .none, gain: 0.6, fade: true),
    ])
    let (js, _) = analyzeSynth(jos)
    checkTempoMap("Jesus of Suburbia model (143, 152, 166, 89, 176 BPM)", jos, js)
    check(js.introEnd.map { abs($0 - jos.introEnd!) <= 240 / 143 } ?? false, "Jesus of Suburbia model: intro end \(fmt(jos.introEnd!)) (found \(js.introEnd.map(fmt) ?? "none"))")

    // modelled on "A Quick One While He's Away": an a cappella opening, then five tempos
    let aqo = synthesizeSong([
        SynthPart(kind: .intro, bars: 8, bpm: nil, feel: .none, chords: [48, 53, 55, 48]),
        SynthPart(kind: .verse, bars: 16, bpm: 76, feel: .light, chords: [45, 41, 43, 40]),
        SynthPart(kind: .chorus, bars: 24, bpm: 128, chords: [48, 43, 45, 41], gain: 1.3),
        SynthPart(kind: .verse, bars: 16, bpm: 110, chords: [50, 45, 43, 45]),
        SynthPart(kind: .verse, bars: 12, bpm: 96, feel: .light, chords: [53, 48, 50, 46]),
        SynthPart(kind: .chorus, bars: 32, bpm: 150, chords: [48, 55, 53, 48], gain: 1.4),
    ])
    let (qs, _) = analyzeSynth(aqo)
    checkTempoMap("A Quick One model (free, 76, 128, 110, 96, 150 BPM)", aqo, qs)

    // modelled on "21st Century Breakdown": a free opening, 126 BPM, a faster middle part, 126 again
    let cb = synthesizeSong([
        SynthPart(kind: .intro, bars: 8, bpm: nil, feel: .none, chords: [49, 54]),
        SynthPart(kind: .verse, bars: 32, bpm: 126, chords: [49, 44, 46, 42]), SynthPart(kind: .chorus, bars: 32, bpm: 126, chords: [42, 44, 49, 46], gain: 1.4),
        SynthPart(kind: .bridge, bars: 40, bpm: 156, chords: [44, 49, 51, 46], gain: 1.2),
        SynthPart(kind: .chorus, bars: 28, bpm: 126, chords: [42, 44, 49, 46], gain: 1.4),
        SynthPart(kind: .outro, bars: 4, bpm: 126, feel: .none, gain: 0.5, fade: true),
    ])
    let (cs, _) = analyzeSynth(cb)
    checkTempoMap("21st Century Breakdown model (free, 126, 156, 126 BPM)", cb, cs)

    // the click follows a tempo map: beats of each segment, bar lines on beat 1
    let map = [TempoSegment(start: 0, bpm: 120, beatsPerBar: 4, barLine: 0.5), TempoSegment(start: 16.5, bpm: 90, beatsPerBar: 3, barLine: 16.5)]
    let g = TempoMapGrid.beats(map, to: 30)
    let iv = zip(g.times.dropFirst(), g.times).map { $0 - $1 }
    check(g.times.first! >= 0 && iv.allSatisfy { abs($0 - 0.5) < 1e-6 || abs($0 - 2.0 / 3.0) < 1e-6 }, "tempo map beats: 0.5 s, then 0.667 s intervals")
    let sched = MetronomeBuilder.schedule(grid: g, MetronomeSettings())
    let accents = zip(sched.times, sched.levels).filter { $0.1 == 0 }.map(\.0)
    check(accents.contains { abs($0 - 16.5) < 1e-6 } && accents.contains { abs($0 - 18.5) < 1e-6 } && accents.contains { abs($0 - 0.5) < 1e-6 },
          "tempo map click: beat 1 accented in both segments (4/4 then 3/4)")
    var held = MetronomeSettings(); held.subdivision = 1
    let hs = MetronomeBuilder.schedule(grid: g, held, hold: [0..<8.5])
    check(!hs.times.contains { $0 < 6.5 - 1e-6 } && hs.times.contains { abs($0 - 6.5) < 1e-6 }, "click held through an intro, with a one-bar count-in before it ends")
    print("  (structure tests took \(String(format: "%.1f", Date().timeIntervalSince(t0))) s)")
}

/// Feeds a song's features to the live tracker the way live mode does (separated features
/// 0.8 s behind the mix), with a saved structure; returns the tracker after the whole song.
func runLiveTracker(_ f: RhythmFeatures, songStart: Double, tempo: [TempoSegment]?, hold: Bool = false, introEnd: Double? = nil,
                    outroStart: Double? = nil, prior: TempoPrior? = nil, settings: MetronomeSettings = MetronomeSettings()) -> LiveBeatTracker {
    let tr = LiveBeatTracker()
    tr.fromSongStart = true
    if let p = prior { tr.setPrior(p, confident: true) }
    tr.setStructure(tempo: tempo, introEnd: introEnd, outroStart: outroStart, hold: hold)
    let B = BandAnalyzer.bandCount
    let lag = Int(0.8 * Spec.frameRate)
    f.mixBands.withUnsafeBufferPointer { mb in
        f.drumBands.withUnsafeBufferPointer { db in
            f.chroma.withUnsafeBufferPointer { cb in
                for i in 0..<(f.frames + lag) {
                    if i < f.frames { tr.addMixBands(frame: i, mb.baseAddress! + i * B) }
                    let j = i - lag
                    if j >= 0 && j < f.frames { tr.addSeparated(frame: j, drumBands: db.baseAddress! + j * B, chroma: cb.baseAddress! + j * 12) }
                    if tr.songStart == nil, BeatTracker.frameToSeconds(Double(i)) > songStart + 0.05 { tr.setSongStart(songStart) }
                    tr.playbackSeconds = BeatTracker.frameToSeconds(Double(i)) - 1.0
                    if i % 11 == 0 { tr.update(follow: settings.mode == .followSong) }
                }
            }
        }
    }
    return tr
}

func runLiveMapTests() {
    print("Live mode with a saved tempo map (the second play of a song with tempo changes)")
    let song = synthesizeSong([
        SynthPart(kind: .verse, bars: 20, bpm: 126, chords: [49, 44, 46, 42]),
        SynthPart(kind: .chorus, bars: 24, bpm: 156, chords: [44, 49, 51, 46], gain: 1.3),
    ])
    let f = RhythmFeatures.extract(mix: song.mix, drums: song.drums, drumless: song.music)
    let a = RhythmAnalyzer.analyze(f, beatsPerBar: 4)
    let st = StructureAnalyzer.analyze(f, analysis: a, beatsPerBar: 4, duration: song.duration)
    check(st.tempo.count == 2, "the first play's analysis finds both tempos (\(st.tempo.map { $0.bpm ?? 0 }))")
    let s0 = 0.5   // first audible sample
    let map = st.tempo.map { var x = $0; x.start = max(0, x.start - s0); x.barLine -= s0; return x }
    // truth: 126 BPM from 0.5 s for 80 beats, then 156 BPM
    var truth: [Double] = []
    for k in 0..<80 { truth.append(0.5 + Double(k) * 60 / 126) }
    let t2 = 0.5 + 80 * 60 / 126
    for k in 0..<96 { truth.append(t2 + Double(k) * 60 / 156) }
    let tr = runLiveTracker(f, songStart: s0, tempo: map)
    let clicks = tr.schedule(MetronomeSettings()).beatTimes.filter { $0 < song.duration - 1 }
    var worst = 0.0, missing = 0
    for t in truth where t > 1.0 && t < song.duration - 1.5 {
        guard let c = clicks.min(by: { abs($0 - t) < abs($1 - t) }) else { missing += 1; continue }
        if abs(c - t) > 0.03 { missing += 1 } else { worst = max(worst, abs(c - t)) }
    }
    check(tr.mapActive && missing == 0 && worst < 0.015, "the click follows the saved map from the first beat: \(missing) beats missed, worst \(String(format: "%.1f", worst * 1000)) ms")
    // a map that doesn't fit the song (another version, another tempo) is dropped
    let wrong = [TempoSegment(start: 0, bpm: 120, beatsPerBar: 4, barLine: 0), TempoSegment(start: 30, bpm: 150, beatsPerBar: 4, barLine: 30)]
    let tw = runLiveTracker(f, songStart: s0, tempo: wrong)
    check(tw.mapDropped && !tw.mapActive, "a saved map that doesn't match what is heard is dropped")
    // the first play (no map): the click re-locks once to the new tempo and keeps counting
    let t0 = runLiveTracker(f, songStart: s0, tempo: nil)
    let late = t0.schedule(MetronomeSettings()).beatTimes.filter { $0 > t2 + 12 && $0 < song.duration - 2 }
    let iv = zip(late.dropFirst(), late).map { $0 - $1 }
    check(!iv.isEmpty && abs(BeatTracker.median(iv) - 60 / 156) < 0.004, "first play: the click moves to 156 BPM after the change (median beat \(String(format: "%.3f", BeatTracker.median(iv))) s)")

    // holding through an intro without drums: no click before the drums come in
    print("Live mode: click quiet through an intro (first play, intro found from the drums)")
    let intro = synthesizeSong([SynthPart(kind: .intro, bars: 6, bpm: 120, feel: .none, gain: 0.7),
                                SynthPart(kind: .verse, bars: 24, bpm: 120)])
    let fi = RhythmFeatures.extract(mix: intro.mix, drums: intro.drums, drumless: intro.music)
    let th = runLiveTracker(fi, songStart: 0.5, tempo: nil, hold: true)
    let first = th.schedule(MetronomeSettings()).beatTimes.first ?? -1
    check(th.introHeldUntil.map { abs($0 - intro.introEnd!) < 1.0 } ?? false, "the drums are heard coming in (\(th.introHeldUntil.map { String(format: "%.1f", $0) } ?? "never") s, drums at \(String(format: "%.1f", intro.introEnd!)) s)")
    check(first >= intro.introEnd! - 2.0 - 1e-6, "no click in the intro except the bar before the drums (first click \(String(format: "%.1f", first)) s)")
    // a typed or saved intro end works the same way
    let tk = runLiveTracker(fi, songStart: 0.5, tempo: nil, hold: true, introEnd: 12.0)
    let firstK = tk.schedule(MetronomeSettings()).beatTimes.first ?? -1
    check(abs(firstK - (0.5 + 12.0 - 2.0)) < 0.05, "with the intro end known, the click starts one bar before it (first click \(String(format: "%.2f", firstK)) s)")
    // and an outro: no clicks after it
    let to = runLiveTracker(fi, songStart: 0.5, tempo: nil, hold: true, introEnd: 12.0, outroStart: 40.0)
    let lastO = to.schedule(MetronomeSettings()).beatTimes.last ?? -1
    check(lastO < 0.5 + 40.0 && lastO > 0.5 + 38.0, "no click in the outro (last click \(String(format: "%.2f", lastO)) s, outro at 40.5 s)")
}
