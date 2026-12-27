import Foundation
import DrumlessCore

/// Spoken counts on the beat, word fitting, recorded-word names and the live count-in.
func runCueTimingTests() {
    let sr = Spec.sampleRate
    /// A made-up spoken word: a short soft consonant, then a loud vowel at `pitch` Hz.
    func word(consonant: Double, vowel: Double, pitch: Double = 180) -> [Float] {
        let c = Int(consonant * sr), v = Int(vowel * sr)
        var x = [Float](repeating: 0, count: c + v)
        var seed: UInt32 = 7
        for i in 0..<c { seed = seed &* 1_664_525 &+ 1_013_904_223; x[i] = 0.05 * (Float(seed >> 8) / Float(1 << 24) - 0.5) }
        for i in 0..<v {
            let t = Double(i) / sr
            let env = min(1, t / 0.01) * min(1, (Double(v - i) / sr) / 0.03)
            x[c + i] = Float(0.6 * env * sin(2 * .pi * pitch * t))
        }
        return x
    }
    /// Main frequency of a stretch of samples (zero crossings).
    func pitch(_ x: ArraySlice<Float>) -> Double {
        var z = 0
        var prev = x.first ?? 0
        for v in x.dropFirst() { if (prev < 0) != (v < 0) { z += 1 }; prev = v }
        return Double(z) / 2 / (Double(x.count) / sr)
    }

    print("Spoken counts on the beat")
    do {
        let w = word(consonant: 0.06, vowel: 0.5)
        let on = CueFitting.onset(w)
        check(abs(Double(on) / sr - 0.06) < 0.012, "a word is heard where its vowel starts (\(Double(on) / sr) s, vowel at 0.06 s)")
        let s = TimeStretch.wsola(w, ratio: 0.6)
        let wantLen = Double(w.count) * 0.6
        check(abs(Double(s.count) - wantLen) < 0.01 * sr, "shortening keeps the asked length (\(s.count) of \(Int(wantLen)) samples)")
        let mid = s.count / 2
        let p = pitch(s[(mid - 4000)..<(mid + 4000)])
        check(abs(p - 180) < 9, "shortening keeps the pitch (\(Int(p)) Hz, was 180 Hz)")

        // 25 words, each long (0.6 s): at 200 BPM a beat is 0.3 s
        let words = CueWord.allCases.map { _ in word(consonant: 0.05, vowel: 0.55) }
        let beat = 60.0 / 200
        let f = CueFitting.fit(words, beat: beat)
        let counts = (0...CueWord.four.rawValue)
        let fits = counts.allSatisfy { f.lengths[$0] <= 0.94 * beat || f.lengths[$0] >= 0.55 * 0.55 - 0.01 }
        check(fits, "at 200 BPM a long count is shortened to its beat, or as far as it goes (lengths \(counts.map { String(format: "%.2f", f.lengths[$0]) }))")
        let slow = CueFitting.fit(words, beat: 60.0 / 80)
        check(slow.words[0].count == words[0].count, "at 80 BPM a word that fits stays as it is")

        // a count-in at 120 BPM, words placed by their leads: each heard exactly on its beat
        let ci = MetronomeBuilder.countIn(endingAt: 10, period: 0.5, beatsPerBar: 4)
        var settings = CueSettings(); settings.enabled = true
        let fitted = CueFitting.fit(words, beat: 0.5)
        let spoken = CueBuilder.countIn(ci, settings: settings, timing: fitted.timing)
        var worst = 0.0
        for (i, t) in spoken.times.enumerated() {
            let w = Int(spoken.levels[i])
            let heard = t + Double(CueFitting.onset(fitted.words[w])) / sr
            worst = max(worst, abs(heard - ci.times[i]))
        }
        check(spoken.count == 4 && worst < 0.006, "count-in words are heard on their beats (worst \(Int(worst * 1000)) ms)")
        check(spoken.levels.map(Int.init) == [0, 1, 2, 3], "the count-in says one, two, three, four")
        check(overlaps(spoken, fitted.timing) == 0, "no count runs into the next one at 120 BPM")
        check(abs((CueFitting.typicalBeat([0, 0.5, 1, 1.5, 2, 2.4, 2.8]) ?? 0) - 0.4) < 1e-9, "words are fitted to the faster part of the click")
    }

    print("Guide cues on the click's beats, on their own channel")
    do {
        // realistic words: counts 0.3 s, names 0.6 s, each with a 40 ms consonant
        let ws = CueWord.allCases.map { w in word(consonant: 0.04, vowel: CueBuilder.isCount(w) ? 0.3 : 0.6) }
        var cs = CueSettings(); cs.enabled = true
        for bpm in [80.0, 120, 160, 200, 240] {
            let p = 60 / bpm, bar = 4 * p
            let timing = CueFitting.fit(ws, beat: p).timing
            // the click: 4/4, beat 1 moved one beat on with Shift 1, so bar lines fall on beat 2 of the grid
            var m = MetronomeSettings(); m.beatsPerBar = 4; m.downbeatShift = 1; m.offsetMs = 20
            let g = TempoMapGrid.beats([TempoSegment(start: 0, bpm: bpm, beatsPerBar: 4, barLine: 0)], to: 40 * bar)
            let click = MetronomeBuilder.schedule(grid: g, m)
            let off = m.offsetMs / 1000
            let barLines = zip(click.times, click.levels).filter { $0.1 == 0 }.map { $0.0 - off }
            let counted = BeatGrid.counted(click: click, barLines: barLines, offset: off, beatsPerBar: 4)
            let secs = [SongSection(start: 0, kind: .intro), SongSection(start: barLines[8], kind: .verse),
                        SongSection(start: barLines[16], kind: .preChorus), SongSection(start: barLines[17], kind: .chorus)]
            let cues = CueBuilder.cues(grid: counted, sections: secs, tempo: [], settings: cs, timing: timing).shifted(by: off)
            // every number said is the click's own beat number
            var wrong = 0, counts = 0
            for (t, l) in zip(cues.times, cues.levels) {
                let w = CueWord(rawValue: Int(l))!
                guard CueBuilder.isCount(w) else { continue }
                counts += 1
                let heard = t + timing.lead(w)
                guard let k = click.times.firstIndex(where: { abs($0 - heard) < 0.002 }) else { wrong += 1; continue }
                let lastBar = click.levels[...k].lastIndex(of: 0) ?? k
                let beatNo = click.levels[lastBar...k].filter { $0 <= 1 }.count
                if beatNo != w.rawValue + 1 { wrong += 1 }
            }
            check(counts > 0 && wrong == 0, String(format: "%.0f BPM: every count is the beat the click plays, on it (%d counts, %d wrong)", bpm, counts, wrong))
            check(overlaps(cues, timing) == 0, String(format: "%.0f BPM: no word starts before the one before it has ended", bpm))
            // the bar before the verse: "Verse" on beat 1, nothing on beat 2, "three, four"
            let b7 = barLines[7] + off
            var inBar: [CueWord] = []
            for (t, l) in zip(cues.times, cues.levels) {
                let w = CueWord(rawValue: Int(l))!
                let heard = t + timing.lead(w)
                if heard >= b7 - 0.002 && heard < b7 + bar - 0.01 { inBar.append(w) }
            }
            do {
                let names = inBar.map { $0.text }.joined(separator: ", ")
                let expected: [CueWord] = [.verse, .three, .four]
                check(inBar == expected, String(format: "%.0f BPM: \"Verse\", then \"three, four\" (got ", bpm) + names + ")")
            }
        }

        // a count-in and the song's cues joined: still no overlaps, the count-in first
        let timing = CueFitting.fit(ws, beat: 0.5).timing
        let countIn = CueBuilder.countIn(MetronomeBuilder.countIn(endingAt: 2, period: 0.5, beatsPerBar: 4), settings: cs, timing: timing)
        let song = ClickSchedule(times: [2 - timing.lead(.verse)], levels: [UInt8(CueWord.verse.rawValue)])
        let joined = CueBuilder.merged(countIn, song, timing: timing)
        check(joined.count == 5 && overlaps(joined, timing) == 0, "a count-in followed by a section name: all five words, none cut")

        // cues have their own voices: a dense click can't take a word's voice
        let shared = RenderShared()
        let lr = LiveRenderer(shared: shared)
        let ring = SPSCRing(channels: 4, minimumCapacity: 1 << 18)
        let n = 88_200
        let z = [Float](repeating: 0, count: n)
        z.withUnsafeBufferPointer { q in _ = ring.write([q.baseAddress!, q.baseAddress!, q.baseAddress!, q.baseAddress!], count: n) }
        shared.setClickBank(SampleBank(name: "click", samples: [[Float](repeating: 0.5, count: 32), [Float](repeating: 0.5, count: 32)]))
        shared.setCueBank(SampleBank(name: "cue", samples: [[Float](repeating: 0.25, count: 44_100)]))
        shared.setLive(ring: ring)
        shared.setLiveSchedule(ClickSchedule(times: stride(from: 0.1, to: 1.1, by: 0.005).map { $0 }, levels: Array(repeating: 1, count: 200)))
        shared.setLiveCues(ClickSchedule(times: [0.1], levels: [0]))
        shared.liveSeq.add(1); shared.livePlaying.store(1); shared.liveActive.store(1)
        shared.clickOn.store(1); shared.clickGain.store(1); shared.cuesOn.store(1); shared.cueGain.store(1)
        shared.musicGain.store(0); shared.drumGain.store(0); shared.liveSafetyFrames.store(1024)
        let frames = 512
        let l = UnsafeMutablePointer<Float>.allocate(capacity: frames), r = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer { l.deallocate(); r.deallocate() }
        var out: [Float] = []
        for i in 0..<200 { _ = lr.render(l: l, r: r, frames: frames, hostSeconds: Double(i) * 0.0116); out += UnsafeBufferPointer(start: l, count: frames) }
        // the stream starts after the safety buffer: find the word's start, then check between clicks
        if let start = out.firstIndex(where: { abs($0 - 0.25) < 1e-4 || abs($0 - 0.75) < 1e-4 }) {
            let probe = (0..<180).map { start + Int(Double($0) * 0.005 * sr) + 100 }.filter { $0 < out.count }
            let held = probe.filter { abs(out[$0] - 0.25) < 1e-4 }.count
            check(held == probe.count, "a word plays to its end under 200 clicks (\(held) of \(probe.count) checks)")
        } else {
            check(false, "the word plays")
        }
    }

    print("Your own recordings: file names")
    do {
        let cases: [(String, CueWord?)] = [("1.wav", .one), ("three.aif", .three), ("03 Three.m4a", .three), ("12.wav", .twelve),
                                           ("Pre-chorus.wav", .preChorus), ("pre_chorus.WAV", .preChorus), ("tempo change.wav", .tempoChange),
                                           ("Next part.wav", .part), ("Chorus.flac", .chorus), ("13.wav", nil), ("notes.wav", nil)]
        let wrong = cases.filter { CueWord.match(fileName: $0.0) != $0.1 }.map { $0.0 }
        check(wrong.isEmpty, "recording names match their words (wrong: \(wrong))")
    }

    print("Count-in for Apple Music songs")
    do {
        var s = MetronomeSettings(); s.beatsPerBar = 4
        let g = CachedTempo(bpm: 120, firstDownbeat: 0.25)
        // the song's first sound at 0.1 s into the stream: downbeat at 0.35, count-in from -1.65
        guard let plan = LiveCountIn.make(songStart: 0.1, grid: g, settings: s) else { check(false, "count-in plan"); return }
        check(plan.beats.times.map { ($0 * 1000).rounded() / 1000 } == [-1.65, -1.15, -0.65, -0.15], "the count-in is the bar before the first bar line (\(plan.beats.times))")
        check(abs(plan.preroll - 1.85) < 1e-6, "the stream waits for the count-in (\(plan.preroll) s)")
        let song = ClickSchedule(times: [-0.15, 0.35, 0.85, 1.35], levels: [1, 0, 1, 1])
        let m = LiveCountIn.merged(plan, song)
        check(m.times.map { ($0 * 1000).rounded() / 1000 } == [-1.65, -1.15, -0.65, -0.15, 0.35, 0.85, 1.35], "the count-in replaces the song's clicks before its first bar line")
        // a song whose saved beat 1 sits near the end of its first bar: count into the bar line at its start
        let late = LiveCountIn.make(songStart: 0, grid: CachedTempo(bpm: 120, firstDownbeat: 1.99), settings: s)
        check(late.map { abs($0.beats.times.last! - (-0.51)) < 1e-6 } == true, "a downbeat right at the song's start is counted into")

        // the renderer plays the count-in, then the stream
        let shared = RenderShared()
        let lr = LiveRenderer(shared: shared)
        let ring = SPSCRing(channels: 4, minimumCapacity: 1 << 18)
        let n = 44_100
        var tone = [Float](repeating: 0, count: n), z = [Float](repeating: 0, count: n)
        for i in 0..<n { tone[i] = 0.3 * Float(sin(2 * .pi * 220 * Double(i) / sr)) }
        tone.withUnsafeBufferPointer { p in z.withUnsafeBufferPointer { q in _ = ring.write([q.baseAddress!, q.baseAddress!, p.baseAddress!, p.baseAddress!], count: n) } }
        let click = [Float](repeating: 0.9, count: 64)
        shared.setClickBank(SampleBank(name: "test", samples: [click, click]))
        shared.setLive(ring: ring); shared.liveSeq.add(1); shared.livePlaying.store(1); shared.liveActive.store(1)
        shared.clickOn.store(1); shared.clickGain.store(1); shared.musicGain.store(0); shared.drumGain.store(1)
        shared.liveSafetyFrames.store(1024)
        shared.liveHold.store(1)
        let frames = 512
        let l = UnsafeMutablePointer<Float>.allocate(capacity: frames), r = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer { l.deallocate(); r.deallocate() }
        var out: [Float] = []
        func run(_ k: Int) { for i in 0..<k { _ = lr.render(l: l, r: r, frames: frames, hostSeconds: Double(i) * 0.0116); out += UnsafeBufferPointer(start: l, count: frames) } }
        run(10)
        let held = out.allSatisfy { $0 == 0 }
        check(held, "while the count-in is being decided, nothing plays")
        let pre = 0.5
        shared.setLiveSchedule(ClickSchedule(times: [-0.4, -0.2, 0.1], levels: [0, 1, 1]))
        shared.livePrerollFrames.store(Int64(pre * sr))
        shared.liveHold.store(0)
        out = []
        run(160)
        // the stream (a tone) starts after the safety buffer plus the preroll; clicks at -0.4 and -0.2 come before it
        let start = out.firstIndex { abs($0) > 0.01 } ?? -1
        let clicksAt = out.indices.filter { out[$0] == 0.9 && ($0 == 0 || out[$0 - 1] != 0.9) }
        let streamAt = clicksAt.isEmpty ? -1 : clicksAt[0] + Int(0.4 * sr)
        check(start >= 0 && clicksAt.count >= 2, "the count-in's clicks play (\(clicksAt.count) clicks)")
        if clicksAt.count >= 2 {
            check(abs(clicksAt[1] - clicksAt[0] - Int(0.2 * sr)) <= 1, "count-in clicks are evenly spaced (\(clicksAt[1] - clicksAt[0]) frames)")
            let firstTone = out.indices.first { $0 > clicksAt[1] + 64 && abs(out[$0]) > 0.001 } ?? -1
            check(abs(firstTone - streamAt) < 64, "the song starts right on time after the count-in (\(firstTone) vs \(streamAt))")
        }
    }
}

/// How many words start before the one before them has ended.
func overlaps(_ cues: ClickSchedule, _ timing: CueBuilder.Timing) -> Int {
    var n = 0
    for i in 1..<max(1, cues.count) {
        let a = CueWord(rawValue: Int(cues.levels[i - 1]))!
        let end = cues.times[i - 1] + timing.lead(a) + timing.length(a)
        if cues.times[i] < end - 1e-6 { n += 1 }
    }
    return n
}
