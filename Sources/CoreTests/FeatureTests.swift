import DrumlessCore
import Foundation

// Guide cues, MIDI file export, MIDI control, practice log, batch preparation, structure edits.

func runFeatureTests() {
    print("Guide cues")
    do {
        // 120 BPM in 4/4, bar lines every 2 s from 0; a chorus at 16 s, a verse at 32 s
        let map = [TempoSegment(start: 0, bpm: 120, beatsPerBar: 4, barLine: 0)]
        let g = TempoMapGrid.beats(map, to: 60)
        let secs = [SongSection(start: 0, kind: .intro), SongSection(start: 16, kind: .chorus), SongSection(start: 32, kind: .verse)]
        var cs = CueSettings(); cs.enabled = true
        let c = CueBuilder.cues(grid: g, sections: secs, tempo: map, settings: cs)
        let at = { (t: Double) -> CueWord? in c.times.firstIndex { abs($0 - t) < 1e-6 }.map { CueWord(rawValue: Int(c.levels[$0]))! } }
        check(at(14) == .chorus && at(14.5) == .two && at(15) == .three && at(15.5) == .four,
              "\"Chorus\" on beat 1 of the bar before, then \"two, three, four\"")
        var slow = cs; slow.enabled = true
        let fast = CueBuilder.cues(grid: TempoMapGrid.beats([TempoSegment(start: 0, bpm: 200, beatsPerBar: 4, barLine: 0)], to: 30),
                                   sections: [SongSection(start: 0, kind: .verse), SongSection(start: 9.6, kind: .instrumental)], tempo: [], settings: slow)
        let fw = zip(fast.times, fast.levels).filter { $0.0 >= 8.4 && $0.0 < 9.6 }.map { CueWord(rawValue: Int($0.1))!.text }
        check(fw == ["Instrumental", "Four"], "a long name at 200 BPM skips the counts it would talk over (got \(fw))")
        check(at(30) == .verse && at(0) == nil, "every section announced; nothing before the song's first section")
        cs.leadBars = 2
        let c2 = CueBuilder.cues(grid: g, sections: secs, tempo: map, settings: cs)
        let at2 = { (t: Double) -> CueWord? in c2.times.firstIndex { abs($0 - t) < 1e-6 }.map { CueWord(rawValue: Int(c2.levels[$0]))! } }
        check(at2(12) == .chorus && at2(14) == .one && at2(15.5) == .four, "two bars ahead: the name, then the whole last bar counted")
        cs.leadBars = 1
        // a tempo change with no section at it
        let map2 = [TempoSegment(start: 0, bpm: 120, beatsPerBar: 4, barLine: 0), TempoSegment(start: 24, bpm: 90, beatsPerBar: 4, barLine: 24)]
        let c3 = CueBuilder.cues(grid: TempoMapGrid.beats(map2, to: 60), sections: secs, tempo: map2, settings: cs)
        check(c3.times.contains { abs($0 - 22) < 1e-6 } && CueWord(rawValue: Int(c3.levels[c3.times.firstIndex { abs($0 - 22) < 1e-6 }!])) == .tempoChange,
              "\"Tempo change\" in the bar before a tempo change")
        // 3/4
        let m34 = [TempoSegment(start: 0, bpm: 90, beatsPerBar: 3, barLine: 0)]
        let c4 = CueBuilder.cues(grid: TempoMapGrid.beats(m34, to: 40), sections: [SongSection(start: 0, kind: .verse), SongSection(start: 16, kind: .bridge)], tempo: m34, settings: cs)
        let words4 = zip(c4.times, c4.levels).filter { $0.0 >= 14 && $0.0 < 16 }.map { CueWord(rawValue: Int($0.1))! }
        check(words4 == [.bridge, .two, .three], "3/4: \"Bridge, two, three\" (got \(words4.map(\.text)))")
        // held intro: no cue inside it except the count into the band
        let held = CueBuilder.cues(grid: g, sections: [SongSection(start: 0, kind: .intro), SongSection(start: 8, kind: .verse), SongSection(start: 16, kind: .chorus)],
                                   tempo: map, settings: cs, hold: [0..<8])
        check(held.times.first.map { abs($0 - 6) < 1e-6 } ?? false, "held intro: the first cue is \"Verse\" in the bar before the band comes in")
        // loop from the chorus at 16 to 24: before 24 the cue names the chorus again
        let looped = CueBuilder.cues(grid: g, sections: secs, tempo: map, settings: cs, loop: 16..<24)
        let w22 = looped.times.firstIndex { abs($0 - 22) < 1e-6 }.map { CueWord(rawValue: Int(looped.levels[$0]))! }
        check(w22 == .chorus, "a loop gets the cue of where it goes back to (\(w22?.text ?? "none"))")
        let ci = CueBuilder.countIn(MetronomeBuilder.countIn(endingAt: 10, period: 0.5, beatsPerBar: 4), settings: cs)
        check(ci.levels.map(Int.init) == [0, 1, 2, 3] && abs(ci.times[0] - 8) < 1e-9, "count-in spoken \"One, two, three, four\"")
        var off = cs; off.enabled = false
        check(CueBuilder.cues(grid: g, sections: secs, tempo: map, settings: off).count == 0, "cues off: nothing")
    }

    print("MIDI file export")
    do {
        var st = SongStructure(duration: 60, tempo: [TempoSegment(start: 0, bpm: 120, beatsPerBar: 4, barLine: 0.5),
                                                       TempoSegment(start: 32.5, bpm: 90, beatsPerBar: 3, barLine: 32.5)],
                               sections: [SongSection(start: 0.5, kind: .verse), SongSection(start: 16.5, kind: .chorus), SongSection(start: 32.5, kind: .bridge)])
        st.normalize()
        let g = TempoMapGrid.beats(st.tempo, to: 60)
        let click = MetronomeBuilder.schedule(grid: g, MetronomeSettings())
        let d = MIDIFileWriter.data(st, click: click, title: "Test")
        guard let (tpq, ev) = MIDIFileReader.events(d) else { check(false, "MIDI file parses"); return }
        check(tpq == 480, "480 ticks per quarter note")
        let tempos = ev.filter { $0.bytes.count == 5 && $0.bytes[0] == 0xFF && $0.bytes[1] == 0x51 }
            .map { (tick: $0.tick, bpm: 60_000_000 / Double(Int($0.bytes[2]) << 16 | Int($0.bytes[3]) << 8 | Int($0.bytes[4]))) }
        // a one-beat pre-roll (0.5 s), then 120 BPM from bar 1, then 90 BPM after 16 bars of 4/4
        check(tempos.count == 3 && abs(tempos[1].bpm - 120) < 0.01 && abs(tempos[2].bpm - 90) < 0.01 && tempos[1].tick == 480 && tempos[2].tick == 480 + 16 * 4 * 480,
              "tempo map: pre-roll, 120 BPM at bar 1, 90 BPM 16 bars later (\(tempos.map { "\($0.tick):\(String(format: "%.1f", $0.bpm))" }))")
        let sigs = ev.filter { $0.bytes.count >= 4 && $0.bytes[0] == 0xFF && $0.bytes[1] == 0x58 }.map { Int($0.bytes[2]) }
        check(sigs == [1, 4, 3], "time signatures 1/4 (pre-roll), 4/4, 3/4 (got \(sigs))")
        let markers = ev.filter { $0.bytes.count > 2 && $0.bytes[0] == 0xFF && $0.bytes[1] == 0x06 }.map { String(decoding: $0.bytes.dropFirst(2), as: UTF8.self) }
        check(markers == ["Verse", "Chorus", "Bridge"], "section markers (got \(markers))")
        let notes = ev.filter { $0.track == 1 && $0.bytes[0] == 0x99 }
        check(notes.count == click.count && notes.first?.tick == 0 && notes.contains { $0.tick == 480 && $0.bytes[1] == 76 },
              "every click as a note: the pickup beat at tick 0, the accented beat 1 at tick 480")
    }

    print("MIDI control")
    do {
        check(MIDIMessage.parse([0x99, 36, 100]) == MIDIMessage(kind: .note, channel: 9, number: 36, value: 100), "note on parsed")
        check(MIDIMessage.parse([0x99, 36, 0]) == nil && MIDIMessage.parse([0x89, 36, 64]) == nil, "note off and velocity 0 ignored")
        check(MIDIMessage.parse(ump: 0x20B0_4050) == MIDIMessage(kind: .controlChange, channel: 0, number: 64, value: 80), "universal MIDI packet parsed")
        let c = MIDIControl()
        c.learn(.tapTempo)
        let learned = c.handle(MIDIMessage(kind: .controlChange, channel: 0, number: 64, value: 127))
        check(learned == .learned(.tapTempo, MIDIBinding(kind: .controlChange, channel: 0, number: 64)), "learn binds the next message")
        _ = c.handle(MIDIMessage(kind: .controlChange, channel: 0, number: 64, value: 0))
        let a1 = c.handle(MIDIMessage(kind: .controlChange, channel: 0, number: 64, value: 127))
        let a2 = c.handle(MIDIMessage(kind: .controlChange, channel: 0, number: 64, value: 120))
        check(a1 == .action(.tapTempo) && a2 == .none, "a pedal fires once per press")
        c.set(.playPause, MIDIBinding(kind: .controlChange, channel: 0, number: 64))
        check(c.bindings[.tapTempo] == nil && c.bindings[.playPause] != nil, "one message drives one action")
        let round = MIDIControl.decode(c.encodedBindings)
        check(round == c.bindings, "bindings survive saving")
    }

    print("Practice log")
    do {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "Pacific/Auckland")!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dl-practice-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = PracticeLog(directory: dir, calendar: cal)
        let now = cal.date(from: DateComponents(year: 2026, month: 3, day: 2, hour: 9))!
        for k in 0..<4 { log.add(seconds: 600, song: "a", title: "Song A", artist: "Band", mode: "file", at: cal.date(byAdding: .day, value: -k, to: now)!) }
        log.add(seconds: 300, song: "b", title: "Song B", artist: "Other", mode: "live", at: now)
        log.add(seconds: 100, song: "b", title: "Song B", artist: "Other", mode: "live", at: now)
        let s = log.summary(now: now)
        check(abs(s.totalSeconds - 2800) < 1e-6 && abs(s.todaySeconds - 1000) < 1e-6, "totals (\(s.totalSeconds) s, today \(s.todaySeconds) s)")
        check(s.streak == 4, "four days in a row across the end of February (streak \(s.streak))")
        check(s.artists.first?.name == "Band" && s.songs.first?.title == "Song A" && s.songs.count == 2, "artist and song rankings")
        check(PracticeLog(directory: dir, calendar: cal).summary(now: now) == s, "the log is saved")
        let later = cal.date(byAdding: .day, value: 2, to: now)!
        check(log.summary(now: later).streak == 0, "a missed day ends the streak")
        log.add(seconds: 60, song: "a", title: "Song A", artist: "Band", mode: "file", topSpeed: 0.8, at: now)
        log.add(seconds: 60, song: "a", title: "Song A", artist: "Band", mode: "file", topSpeed: 0.7, at: now)
        log.add(seconds: 60, song: "a", title: "Song A", artist: "Band", mode: "file", at: cal.date(byAdding: .day, value: -1, to: now)!)
        let sp = log.summary(now: now)
        check(sp.songs.first?.topSpeed == 0.8 && sp.songs.last?.topSpeed == nil, "the fastest speed per song (\(sp.songs.map { $0.topSpeed ?? 0 }))")
        // compaction keeps totals and the fastest speed
        var many: [PracticeLog.Entry] = []
        for d in 1...28 { many.append(.init(day: String(format: "2026-01-%02d", d), song: "a", title: "A", artist: "X", seconds: 10, mode: "file", topSpeed: d == 5 ? 0.9 : 0.6)) }
        for d in 1...3 { many.append(.init(day: String(format: "2026-03-%02d", d), song: "a", title: "A", artist: "X", seconds: 10, mode: "file", topSpeed: nil)) }
        PracticeLog.compact(&many, keepDays: 3, today: "2026-03-03")
        check(many.count == 4 && abs(many.map(\.seconds).reduce(0, +) - 310) < 1e-9 && many[0].day == "2026-01-01" && many[0].topSpeed == 0.9,
              "old days fold into one entry per month and song, keeping totals and the fastest speed")
        // a file from before the speed field still loads
        let old = #"{"entries":[{"day":"2026-03-02","song":"z","title":"Z","artist":"Y","seconds":5,"mode":"live"}]}"#
        let dir2 = FileManager.default.temporaryDirectory.appendingPathComponent("dl-practice-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir2) }
        try? FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        try? Data(old.utf8).write(to: dir2.appendingPathComponent("practice.json"))
        check(PracticeLog(directory: dir2, calendar: cal).entries.first?.seconds == 5, "an older practice file still loads")
    }

    print("Folder preparation queue")
    do {
        var q = BatchQueue(["a", "b", "c", "b", "d"], isDone: { $0 == "c" })
        check(q.total == 3 && q.skipped == 1 && q.next == "a", "cached songs are skipped, duplicates dropped")
        q.finish("a"); q.paused = true
        check(q.next == nil, "paused: nothing more starts")
        q.paused = false; q.fail("b", "unreadable"); q.finish("d")
        check(q.isFinished && q.done == ["a", "d"] && q.failed.count == 1 && q.progress == 1, "done, failed and progress")
    }

    print("Song structure edits")
    do {
        let multi = SongStructure(duration: 160, tempo: [TempoSegment(start: 0, bpm: 112.5), TempoSegment(start: 43, bpm: 111),
                                                         TempoSegment(start: 69, bpm: 112.5), TempoSegment(start: 120, bpm: 99)])
        check(multi.parts(nearBPM: 110.8) == [0, 1, 2], "a database's one tempo (110.8) belongs to the parts near it, not to the 99 BPM part")
        check(multi.parts(nearBPM: 49.5) == [3], "half time counts as near (49.5 for the 99 BPM part)")
        check(multi.parts(nearBPM: 140) == [0, 2], "with no part near, the closest one")
        var s = SongStructure(duration: 100, tempo: [TempoSegment(start: 3, bpm: 120), TempoSegment(start: 50, bpm: 100), TempoSegment(start: 50.2, bpm: 101)],
                              sections: [SongSection(start: 40, kind: .chorus), SongSection(start: 0, kind: .verse), SongSection(start: 120, kind: .outro)],
                              introEnd: 0, outroStart: 99.99)
        s.normalize()
        check(s.tempo.count == 2 && s.tempo[0].start == 0 && s.tempo[1].bpm == 101, "sorted, the first tempo starts the song, near-duplicates replaced")
        check(s.sections.map(\.start) == [0, 40] && s.introEnd == nil && s.outroStart == nil, "sections inside the song; empty intro and outro dropped")
        var edited = s; edited.sections = [SongSection(start: 10, kind: .bridge)]; edited.editedSections = true
        let fresh = SongStructure(duration: 100, tempo: [TempoSegment(start: 0, bpm: 130)], sections: [SongSection(start: 0, kind: .verse)])
        let merged = fresh.keepingEdits(of: edited)
        check(merged.sections == edited.sections && merged.tempo == fresh.tempo, "hand edits survive a new analysis")
        let labels = SongStructure(duration: 100, sections: [SongSection(start: 0, kind: .intro), SongSection(start: 10, kind: .verse),
                                                              SongSection(start: 20, kind: .chorus), SongSection(start: 30, kind: .verse),
                                                              SongSection(start: 40, kind: .chorus, label: "Big chorus")]).displayLabels()
        check(labels == ["Intro", "Verse 1", "Chorus 1", "Verse 2", "Big chorus"], "numbered labels (\(labels))")
    }
}
