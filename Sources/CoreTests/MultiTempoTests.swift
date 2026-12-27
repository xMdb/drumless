import DrumlessCore
import Foundation

// Songs whose tempo changes late, the way "Frog on the Floor" (100 gecs) does: about two minutes
// of an electronic ska groove at 110.8 BPM (loud off-beat stabs), then 41 s at 99 BPM.

/// The truth beats of a synthetic song (stream time = song time + 0 here, song starts at 0.5 s).
func truthBeats(_ parts: [SynthPart]) -> [Double] {
    var t = 0.5, out: [Double] = []
    for p in parts {
        guard let bpm = p.bpm else { t += Double(p.bars) * 2.5; continue }
        for k in 0..<(p.bars * p.beatsPerBar) { out.append(t + Double(k) * 60 / bpm) }
        t += Double(p.bars * p.beatsPerBar) * 60 / bpm
    }
    return out
}

/// How the clicks between t0 and t1 sit against the true beats: the share within 25 ms, the median
/// interval (as BPM) and the worst offset.
func clickFit(_ clicks: [Double], _ truth: [Double], from t0: Double, to t1: Double) -> (within: Double, bpm: Double, worst: Double, count: Int) {
    let c = clicks.filter { $0 >= t0 && $0 < t1 }
    guard c.count >= 2 else { return (0, 0, 1, c.count) }
    var worst = 0.0, ok = 0
    for x in c {
        let d = truth.map { abs($0 - x) }.min() ?? 1
        worst = max(worst, d)
        if d < 0.025 { ok += 1 }
    }
    let iv = zip(c.dropFirst(), c).map { $0 - $1 }
    return (Double(ok) / Double(c.count), 60 / BeatTracker.median(iv), worst, c.count)
}

func frogModel() -> [SynthPart] {
    [SynthPart(kind: .intro, bars: 4, bpm: 110.8, feel: .none, chords: [50, 55], gain: 0.7),
     SynthPart(kind: .verse, bars: 16, bpm: 110.8, feel: .ska, chords: [50, 55, 57, 50]),
     SynthPart(kind: .chorus, bars: 12, bpm: 110.8, feel: .ska, chords: [50, 55, 57, 57], gain: 1.3),
     SynthPart(kind: .verse, bars: 12, bpm: 110.8, feel: .ska, chords: [50, 55, 57, 50]),
     SynthPart(kind: .chorus, bars: 11, bpm: 110.8, feel: .ska, chords: [50, 55, 57, 57], gain: 1.3),
     SynthPart(kind: .instrumental, bars: 17, bpm: 99, feel: .groove, chords: [50, 47, 55, 57], gain: 1.1)]
}

/// Verses and choruses a little apart in tempo (112.5 and 111), then 99 BPM.
func frogModelUneven() -> [SynthPart] {
    [SynthPart(kind: .intro, bars: 4, bpm: 112.5, feel: .none, chords: [50, 55], gain: 0.7),
     SynthPart(kind: .verse, bars: 16, bpm: 112.5, feel: .ska, chords: [50, 55, 57, 50]),
     SynthPart(kind: .chorus, bars: 12, bpm: 111, feel: .ska, chords: [50, 55, 57, 57], gain: 1.3),
     SynthPart(kind: .verse, bars: 12, bpm: 112.5, feel: .ska, chords: [50, 55, 57, 50]),
     SynthPart(kind: .chorus, bars: 11, bpm: 111, feel: .ska, chords: [50, 55, 57, 57], gain: 1.3),
     SynthPart(kind: .instrumental, bars: 17, bpm: 99, feel: .groove, chords: [50, 47, 55, 57], gain: 1.1)]
}

func runMultiTempoTests() {
    runMultiTempo(frogModel(), "110.8 then 99", segments: [110.8, 99], firstPlayPart1: 0.95)
    runMultiTempo(frogModelUneven(), "verses 112.5, choruses 111, then 99", segments: [112.5, 111, 112.5, 111, 99], firstPlayPart1: 0.75)
}

func runMultiTempo(_ parts: [SynthPart], _ label: String, segments want: [Double], firstPlayPart1: Double) {
    print("A song with a late tempo change (modelled on \"Frog on the Floor\": \(label) BPM)")
    let song = synthesizeSong(parts, seed: 11)
    let truth = truthBeats(parts)
    let change = song.tempoStarts.last!.0
    let f = RhythmFeatures.extract(mix: song.mix, drums: song.drums, drumless: song.music)
    let a = RhythmAnalyzer.analyze(f, beatsPerBar: 4)
    let st = StructureAnalyzer.analyze(f, analysis: a, beatsPerBar: 4, duration: song.duration)
    let got = st.tempo.map { String(format: "%.1f s %@", $0.start, $0.bpm.map { String(format: "%.2f", $0) } ?? "free") }.joined(separator: ", ")
    let tempos = st.tempo.compactMap(\.bpm)
    let exact = tempos.count == want.count && zip(tempos, want).allSatisfy { abs($0 / $1 - 1) < 0.001 }
    check(exact, "song map: \(want.count) tempos, each within 0.1 % (\(got))")
    let lastStart = st.tempo.last?.start ?? 0
    check(abs(lastStart - change) < 0.5 * 240 / want.last!, "the change to \(String(format: "%.0f", want.last!)) BPM is placed on its bar (\(String(format: "%.1f", lastStart)) s, truth \(String(format: "%.1f", change)) s)")
    let s0 = 0.5
    func fits(_ tr: LiveBeatTracker) -> (p1: (within: Double, bpm: Double, worst: Double, count: Int), p2: (within: Double, bpm: Double, worst: Double, count: Int)) {
        let clicks = tr.schedule(MetronomeSettings()).beatTimes
        return (clickFit(clicks, truth, from: 30, to: change - 1), clickFit(clicks, truth, from: change + 8, to: song.duration - 2))
    }
    func text(_ x: (within: Double, bpm: Double, worst: Double, count: Int)) -> String {
        String(format: "%.0f%% within 25 ms, %.2f BPM", x.within * 100, x.bpm)
    }
    let first = fits(runLiveTracker(f, songStart: s0, tempo: nil))
    check(first.p1.within >= firstPlayPart1, "first play, before the change: \(text(first.p1))")
    check(first.p2.within >= 0.9 && abs(first.p2.bpm / want.last! - 1) < 0.003, "first play, from 8 s after the change: \(text(first.p2))")
    let map = st.tempo.map { var x = $0; x.start = max(0, x.start - s0); x.barLine -= s0; return x }
    let second = fits(runLiveTracker(f, songStart: s0, tempo: map))
    check(second.p1.within >= 0.98 && second.p2.within >= 0.98, "second play with the song map: \(text(second.p1)), then \(text(second.p2))")
    let cached = CachedTempo(bpm: 112.5, firstDownbeat: 0)
    let withCache = fits(runLiveTracker(f, songStart: s0, tempo: map, prior: .grid(cached)))
    check(withCache.p1.within >= 0.98 && withCache.p2.within >= 0.98, "second play with the map and a saved grid at 112.5: \(text(withCache.p1)), then \(text(withCache.p2))")
    var wrong = map; if !wrong.isEmpty { wrong[0].bpm = 112.0 }
    if wrong.count > 2 { wrong = [wrong[0], wrong.last!] }   // an old one-tempo map of the first part
    let stale = fits(runLiveTracker(f, songStart: s0, tempo: wrong))
    check(stale.p2.within >= 0.9, "second play with an old map (112.0, then the change): after the change \(text(stale.p2))")
}
