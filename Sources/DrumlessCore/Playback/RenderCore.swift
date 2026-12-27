import Foundation

// Shared pieces of the audio render threads: a lock the render thread never waits on, sample
// banks for clicks and spoken cues, a voice pool, short de-click ramps, and the timeline that a
// second output (click on its own device) follows.

/// A lock that the render thread only ever *tries* to take, so it never waits. The main thread
/// takes it for the few hundred nanoseconds it needs to swap object references.
public final class RenderLock: @unchecked Sendable {
    private let flag = AtomicInt64(0)
    public init() {}
    /// Main thread.
    public func lock() { while flag.exchange(1) != 0 { sched_yield() } }
    public func unlock() { flag.store(0) }
    /// Render thread: true if taken (then call `unlock`).
    @inline(__always) public func tryLock() -> Bool { flag.exchange(1) == 0 }
}

/// Immutable mono samples, readable from the render thread. Clicks use index 0 (beat 1), 1 (other
/// beats) and 2 (subdivisions); spoken cues use one index per word.
public final class SampleBank: @unchecked Sendable {
    public let name: String
    public let buffers: [UnsafeMutablePointer<Float>]
    public let lengths: [Int]

    public init(name: String, samples: [[Float]]) {
        self.name = name
        var b: [UnsafeMutablePointer<Float>] = [], l: [Int] = []
        for s in samples {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: max(1, s.count))
            p.initialize(repeating: 0, count: max(1, s.count))
            s.withUnsafeBufferPointer { if let base = $0.baseAddress { p.update(from: base, count: s.count) } }
            b.append(p); l.append(s.count)
        }
        buffers = b; lengths = l
    }
    deinit { buffers.forEach { $0.deallocate() } }

    public var count: Int { buffers.count }

    /// The three click levels of a sound. `custom` replaces them (your own samples).
    public static func clicks(_ sound: ClickSound, custom: [[Float]]? = nil) -> SampleBank {
        let s = (0..<3).map { custom?.indices.contains($0) == true ? custom![$0] : ClickSynth.samples(sound, level: $0) }
        return SampleBank(name: "click:" + sound.rawValue, samples: s)
    }
    public static let empty = SampleBank(name: "empty", samples: [])
}

/// Up to 24 overlapping one-shot voices (render thread only).
public struct VoicePool {
    static let size = 24
    var buf = [UnsafeMutablePointer<Float>?](repeating: nil, count: size)
    var len = [Int](repeating: 0, count: size)
    var pos = [Int](repeating: 0, count: size)
    var start = [Int](repeating: 0, count: size)
    var gain = [Float](repeating: 0, count: size)
    public init() {}

    public mutating func trigger(_ bank: SampleBank, index: Int, at offset: Int, gain g: Float) {
        guard bank.count > 0 else { return }
        let ix = min(max(index, 0), bank.count - 1)
        var slot = -1
        for i in 0..<Self.size where buf[i] == nil { slot = i; break }
        if slot < 0 {   // steal the voice that has played longest
            var best = 0
            for i in 1..<Self.size where pos[i] > pos[best] { best = i }
            slot = best
        }
        buf[slot] = bank.buffers[ix]; len[slot] = bank.lengths[ix]; pos[slot] = 0; start[slot] = max(0, offset); gain[slot] = g
    }

    /// Adds every sounding voice into l/r (mono voices, same in both channels).
    public mutating func render(into l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>?, frames: Int) {
        for v in 0..<Self.size {
            guard let b = buf[v] else { continue }
            var p = pos[v]
            let g = gain[v], n = len[v]
            var i = start[v]
            while i < frames && p < n {
                let x = b[p] * g
                l[i] += x
                if let r = r { r[i] += x }
                i += 1; p += 1
            }
            pos[v] = p
            start[v] = max(0, start[v] - frames)
            if p >= n { buf[v] = nil }
        }
    }

    public var isSounding: Bool { buf.contains { $0 != nil } }
    public mutating func clear() { for i in 0..<Self.size { buf[i] = nil } }
}

/// De-click ramp lengths (frames at 44.1 kHz).
public enum Declick {
    /// Fade-out on stop / crossfade on seek, loop wrap or song change: 5.8 ms.
    public static let fadeOut = 256
    /// Fade-in on start: 2.9 ms (short enough to keep the first transient).
    public static let fadeIn = 128
}

/// Where the click and spoken cues play.
public enum ClickRoute: Int64, Sendable {
    /// Mixed into the music output.
    case withMusic = 0
    /// Only on the separate click output (its own device or channels).
    case separate = 1
}

/// The music path's clock, published once per render cycle for the separate click output: "the
/// sample rendered at host time H is heard `mainLatency` later and is song time S".
public final class RenderTimeline: @unchecked Sendable {
    private let seq = AtomicInt64(0)
    private let host = AtomicDouble(0)
    private let song = AtomicDouble(0)
    private let rateA = AtomicDouble(1)
    private let regularFromA = AtomicDouble(-.infinity)
    private let flags = AtomicInt64(0)        // bit 0 playing, bit 1 live
    private let epochA = AtomicInt64(0)       // bumped on every jump (seek, new stream)
    /// Seconds between rendering and hearing on the music output.
    public let mainLatency = AtomicDouble(0)

    public init() {}

    public struct Snapshot: Equatable {
        public var hostSeconds: Double
        public var songSeconds: Double
        public var rate: Double
        /// Regular clicks and cues before this song time are not played (count-in pre-roll).
        public var regularFrom: Double
        public var playing: Bool
        public var live: Bool
        public var epoch: Int64
    }

    /// Render thread of the music output.
    public func publish(hostSeconds: Double, songSeconds: Double, rate: Double, regularFrom: Double, playing: Bool, live: Bool, epoch: Int64) {
        let s = seq.load()
        seq.store(s | 1)
        host.store(hostSeconds); song.store(songSeconds); rateA.store(rate); regularFromA.store(regularFrom)
        flags.store((playing ? 1 : 0) | (live ? 2 : 0)); epochA.store(epoch)
        seq.store((s | 1) &+ 1)
    }

    /// Any thread. Nil if a write was in progress on every try.
    public func read() -> Snapshot? {
        for _ in 0..<4 {
            let a = seq.load()
            if a & 1 != 0 { continue }
            let snap = Snapshot(hostSeconds: host.load(), songSeconds: song.load(), rate: rateA.load(), regularFrom: regularFromA.load(),
                                playing: flags.load() & 1 != 0, live: flags.load() & 2 != 0, epoch: epochA.load())
            if seq.load() == a { return snap }
        }
        return nil
    }
}

/// Fires the events of one schedule that fall in a stretch of schedule time (render thread).
@inline(__always)
func fireEvents(_ s: ClickSchedule, _ c: inout Int, from a: Double, to b: Double, notBefore: Double, base: Int, framesPerSecond: Double,
                bank: SampleBank, gain: Float, voices: inout VoicePool) {
    let times = s.times, levels = s.levels
    let n = times.count
    while c < n {
        let t = times[c]
        if t >= b { break }
        if t >= a && t >= notBefore {
            voices.trigger(bank, index: Int(levels[c]), at: base + Int(((t - a) * framesPerSecond).rounded()), gain: gain)
        }
        c += 1
    }
}
