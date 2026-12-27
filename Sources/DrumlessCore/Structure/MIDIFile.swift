import Foundation

/// Standard MIDI file (type 1, 480 ticks per quarter note) with a song's tempo map: tempo and
/// time-signature events at every tempo change, a marker for every section, and the click as
/// notes on the drum channel. A DAW that reads MIDI tempo maps lines its bars up with the song.
public enum MIDIFileWriter {
    public static let ticksPerQuarter = 480

    /// The song time where tick 0 starts and how ticks map to seconds, segment by segment.
    struct Piece { var time: Double; var tick: Int; var secondsPerTick: Double; var bpm: Double; var beatsPerBar: Int; var free: Bool }

    static func pieces(_ structure: SongStructure) -> [Piece] {
        let tpq = Double(ticksPerQuarter)
        var out: [Piece] = []
        let map = structure.tempo.isEmpty ? [TempoSegment(start: 0, bpm: 120)] : structure.tempo
        // before the first bar line: a pre-roll of whole beats, stretched to fit exactly
        var tick = 0
        if let first = map.first, let p = first.period {
            // the first bar line at or after the segment's start
            let barLen = p * Double(first.beatsPerBar)
            let firstBar = first.barLine - floor((first.barLine - max(0, first.start)) / barLen) * barLen
            let lead = firstBar - max(0, first.start)
            if lead > 0.05 {
                let k = max(1, Int((lead / p).rounded()))
                let bpm = 60 * Double(k) / lead
                out.append(Piece(time: 0, tick: 0, secondsPerTick: 60 / bpm / tpq, bpm: bpm, beatsPerBar: k, free: false))
                tick = k * ticksPerQuarter
                out.append(Piece(time: firstBar, tick: tick, secondsPerTick: p / tpq, bpm: 60 / p, beatsPerBar: first.beatsPerBar, free: false))
            } else {
                out.append(Piece(time: 0, tick: 0, secondsPerTick: p / tpq, bpm: 60 / p, beatsPerBar: first.beatsPerBar, free: false))
            }
        } else {
            out.append(Piece(time: 0, tick: 0, secondsPerTick: 0.5 / tpq, bpm: 120, beatsPerBar: 4, free: true))
        }
        for seg in map.dropFirst() {
            guard let last = out.last else { break }
            let t = max(seg.start, last.time)
            let tk = last.tick + Int(((t - last.time) / last.secondsPerTick).rounded())
            if let p = seg.period {
                out.append(Piece(time: t, tick: tk, secondsPerTick: p / tpq, bpm: 60 / p, beatsPerBar: seg.beatsPerBar, free: false))
            } else {
                out.append(Piece(time: t, tick: tk, secondsPerTick: 0.5 / tpq, bpm: 120, beatsPerBar: 4, free: true))
            }
        }
        return out
    }

    /// Tick of song time t.
    static func tick(_ t: Double, _ ps: [Piece]) -> Int {
        guard var p = ps.first else { return 0 }
        for x in ps where x.time <= t + 1e-9 { p = x }
        return p.tick + max(0, Int(((t - p.time) / p.secondsPerTick).rounded()))
    }

    public static func data(_ structure: SongStructure, click: ClickSchedule?, title: String) -> Data {
        let ps = pieces(structure)
        var meta: [(Int, [UInt8])] = []
        meta.append((0, metaEvent(0x03, Array(title.prefix(120).utf8))))
        for p in ps {
            let us = Int((60_000_000 / p.bpm).rounded())
            meta.append((p.tick, metaEvent(0x51, [UInt8((us >> 16) & 0xFF), UInt8((us >> 8) & 0xFF), UInt8(us & 0xFF)])))
            meta.append((p.tick, metaEvent(0x58, [UInt8(min(255, max(1, p.beatsPerBar))), 2, 24, 8])))
            if p.free { meta.append((p.tick, metaEvent(0x06, Array("Free time".utf8)))) }
        }
        for (s, label) in zip(structure.sections, structure.displayLabels()) {
            meta.append((tick(s.start, ps), metaEvent(0x06, Array(label.prefix(60).utf8))))
        }
        var tracks = [track(meta)]
        if let c = click, c.count > 0 {
            var notes: [(Int, [UInt8])] = []
            for (t, l) in zip(c.times, c.levels) where t >= 0 {
                let k = tick(t, ps)
                let note: UInt8 = l == 0 ? 76 : 77           // hi / low wood block
                let vel: UInt8 = l == 0 ? 110 : (l == 1 ? 90 : 60)
                notes.append((k, [0x99, note, vel]))
                notes.append((k + ticksPerQuarter / 8, [0x89, note, 0]))
            }
            tracks.append(track(notes))
        }
        var out: [UInt8] = Array("MThd".utf8) + be32(6) + be16(1) + be16(UInt16(tracks.count)) + be16(UInt16(ticksPerQuarter))
        for t in tracks { out += Array("MTrk".utf8) + be32(UInt32(t.count)) + t }
        return Data(out)
    }

    static func metaEvent(_ type: UInt8, _ body: [UInt8]) -> [UInt8] { [0xFF, type] + vlq(body.count) + body }

    static func track(_ events: [(Int, [UInt8])]) -> [UInt8] {
        var out: [UInt8] = []
        var now = 0
        for (t, e) in events.enumerated().sorted(by: { ($0.element.0, $0.offset) < ($1.element.0, $1.offset) }).map(\.element) {
            out += vlq(max(0, t - now)) + e
            now = max(now, t)
        }
        return out + [0x00, 0xFF, 0x2F, 0x00]
    }

    static func vlq(_ v: Int) -> [UInt8] {
        var x = max(0, v), bytes: [UInt8] = [UInt8(x & 0x7F)]
        x >>= 7
        while x > 0 { bytes.insert(UInt8(0x80 | (x & 0x7F)), at: 0); x >>= 7 }
        return bytes
    }
    static func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
    static func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
}

/// Reads back the events of a standard MIDI file (for tests and checks).
public enum MIDIFileReader {
    public struct Event: Equatable { public var track: Int; public var tick: Int; public var bytes: [UInt8] }

    public static func events(_ d: Data) -> (ticksPerQuarter: Int, events: [Event])? {
        let b = [UInt8](d)
        guard b.count >= 14, b[0..<4].elementsEqual("MThd".utf8) else { return nil }
        let ntracks = Int(b[10]) << 8 | Int(b[11])
        let tpq = Int(b[12]) << 8 | Int(b[13])
        var p = 14
        var out: [Event] = []
        for tr in 0..<ntracks {
            guard p + 8 <= b.count, b[p..<(p + 4)].elementsEqual("MTrk".utf8) else { return nil }
            let len = Int(b[p + 4]) << 24 | Int(b[p + 5]) << 16 | Int(b[p + 6]) << 8 | Int(b[p + 7])
            p += 8
            let end = p + len
            guard end <= b.count else { return nil }
            var tick = 0, status: UInt8 = 0
            func vlq() -> Int { var v = 0; while p < end { let c = b[p]; p += 1; v = v << 7 | Int(c & 0x7F); if c & 0x80 == 0 { break } }; return v }
            while p < end {
                tick += vlq()
                guard p < end else { break }
                if b[p] == 0xFF {
                    let type = b[p + 1]; p += 2
                    let l = vlq()
                    out.append(Event(track: tr, tick: tick, bytes: [0xFF, type] + Array(b[p..<min(end, p + l)])))
                    p += l
                    if type == 0x2F { break }
                } else {
                    if b[p] & 0x80 != 0 { status = b[p]; p += 1 }
                    let n = (status & 0xF0) == 0xC0 || (status & 0xF0) == 0xD0 ? 1 : 2
                    guard p + n <= end else { return nil }
                    out.append(Event(track: tr, tick: tick, bytes: [status] + Array(b[p..<(p + n)])))
                    p += n
                }
            }
            p = end
        }
        return (tpq, out)
    }
}
