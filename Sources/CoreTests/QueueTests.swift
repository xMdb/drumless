import DrumlessCore
import Foundation

/// Previous, Next, shuffle and repeat; the next-callout label.
func runQueueTests() {
    print("Play queue (Apple Music's controls)")
    do {
        let list = ["a", "b", "c", "d"]
        var q = PlayQueue(items: list, current: "b")
        check(q.current == "b" && q.peekNext == "c", "starts at the song picked, the next one after it")
        check(q.next() == "c" && q.next() == "d" && q.next() == nil && q.current == "d", "Next walks the list and stops at its end")
        check(q.songEnded() == nil, "at the end of the list, with repeat off, nothing follows")
        q.repeatMode = .all
        check(q.peekNext == "a" && q.next() == "a", "repeat all wraps around to the first song")
        check(q.previous() == "d", "Previous at the top wraps to the last song with repeat all")
        q.repeatMode = .one
        check(q.songEnded() == "d" && q.current == "d", "repeat one plays the song again when it ends")
        check(q.next() == nil && q.current == "d", "repeat one doesn't wrap Next at the end of the list")
        var r = PlayQueue(items: list, current: "a")
        check(r.previous() == nil && r.current == "a", "Previous at the top with repeat off stays (the caller restarts the song)")
        check(PlayQueue.restartsInstead(atSeconds: 3.5) && !PlayQueue.restartsInstead(atSeconds: 2), "Previous restarts the song after its first 3 s")
        check(PlayQueue.Repeat.off.next == .all && PlayQueue.Repeat.all.next == .one && PlayQueue.Repeat.one.next == .off,
              "the repeat button goes off, all, one, off")

        // shuffle: the current song stays, every other song comes once, off returns to the list's order
        var s = PlayQueue(items: (0..<20).map { "s\($0)" }, current: "s7", seed: 42)
        s.setShuffle(true)
        var seen = [s.current]
        while let n = s.next() { seen.append(n) }
        check(seen.first == "s7" && Set(seen).count == 20 && seen.count == 20, "shuffle plays every song once, from the current one")
        check(seen != (0..<20).map { "s\($0)" }, "shuffle changes the order")
        s.setShuffle(false)
        let lastIndex = Int(seen.last!.dropFirst())!
        let expectedNext: String? = lastIndex < 19 ? "s\(lastIndex + 1)" : nil
        check(s.current == seen.last && s.peekNext == expectedNext, "shuffle off: the list's order again, from the current song")
        var t = PlayQueue(items: ["x", "y", "z"], current: "y", shuffle: true, repeatMode: .all, seed: 7)
        var round: [String] = [t.current]
        for _ in 0..<5 { round.append(t.next()!) }
        check(round.count == 6 && Set(round.prefix(3)).count == 3 && round[2] != round[3], "shuffle with repeat all: a new order each round, not the same song twice in a row")
        let one = PlayQueue(items: [], current: "only")
        check(one.current == "only" && one.peekNext == nil, "a single song is its own queue")
    }

    print("Next callout")
    do {
        let map = [TempoSegment(start: 0, bpm: 120, beatsPerBar: 4, barLine: 0)]
        let g = TempoMapGrid.beats(map, to: 60)
        var cs = CueSettings(); cs.enabled = true
        let cues = CueBuilder.cues(grid: g, sections: [SongSection(start: 0, kind: .intro), SongSection(start: 16, kind: .chorus)], tempo: map, settings: cs)
        let bars = stride(from: 0.0, to: 60, by: 2).map { $0 }
        let a = CueBuilder.nextCallout(in: cues, timing: CueBuilder.Timing(), barLines: bars, offset: 0, now: 9)
        check(a?.word == .chorus && a?.bars == 3, "at 9 s: \"Chorus\" in 3 bars (said at 14 s) (got \(a.map { "\($0.word.text) \($0.bars)" } ?? "none"))")
        let b = CueBuilder.nextCallout(in: cues, timing: CueBuilder.Timing(), barLines: bars, offset: 0, now: 14.2)
        check(b?.word == .chorus && b?.bars == 0, "while it is said: \"Chorus\" now")
        check(CueBuilder.nextCallout(in: cues, timing: CueBuilder.Timing(), barLines: bars, offset: 0, now: 20) == nil, "after the last callout: nothing")
    }
}
