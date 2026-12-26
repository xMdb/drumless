import Foundation
import CDrumlessShim

/// Lock-free single-producer / single-consumer multichannel float ring buffer.
/// The producer and the consumer may run on different threads (e.g. a real-time audio thread).
/// Positions are monotonically increasing 64-bit counters, so the consumer can use its read
/// counter as an absolute stream position.
public final class SPSCRing: @unchecked Sendable {
    public let channels: Int
    public let capacity: Int          // frames, power of two
    private let mask: Int
    private let data: [UnsafeMutablePointer<Float>]
    private let counters: UnsafeMutablePointer<Int64>   // [0] = written, [1] = read

    public init(channels: Int, minimumCapacity: Int) {
        var cap = 1
        while cap < minimumCapacity { cap <<= 1 }
        self.channels = channels
        self.capacity = cap
        self.mask = cap - 1
        data = (0..<channels).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: cap)
            p.initialize(repeating: 0, count: cap)
            return p
        }
        counters = .allocate(capacity: 2)
        counters.initialize(repeating: 0, count: 2)
    }

    deinit {
        data.forEach { $0.deallocate() }
        counters.deallocate()
    }

    public var totalWritten: Int { Int(dl_atomic_load(counters)) }
    public var totalRead: Int { Int(dl_atomic_load(counters + 1)) }
    public var availableToRead: Int { totalWritten - totalRead }
    public var availableToWrite: Int { capacity - availableToRead }

    /// Producer side. Writes up to `count` frames; returns frames written.
    @discardableResult
    public func write(_ src: [UnsafePointer<Float>], count: Int) -> Int {
        let w = Int(dl_atomic_load(counters))
        let r = Int(dl_atomic_load(counters + 1))
        let n = min(count, capacity - (w - r))
        if n <= 0 { return 0 }
        let start = w & mask
        let first = min(n, capacity - start)
        for c in 0..<channels {
            (data[c] + start).update(from: src[c], count: first)
            if n > first { data[c].update(from: src[c] + first, count: n - first) }
        }
        dl_atomic_store(counters, Int64(w + n))
        return n
    }

    /// Producer side, allocation-free stereo variant (safe on real-time threads).
    @discardableResult
    public func write(_ a: UnsafePointer<Float>, _ b: UnsafePointer<Float>, count: Int) -> Int {
        let w = Int(dl_atomic_load(counters))
        let r = Int(dl_atomic_load(counters + 1))
        let n = min(count, capacity - (w - r))
        if n <= 0 { return 0 }
        let start = w & mask
        let first = min(n, capacity - start)
        (data[0] + start).update(from: a, count: first)
        if n > first { data[0].update(from: a + first, count: n - first) }
        if channels > 1 {
            (data[1] + start).update(from: b, count: first)
            if n > first { data[1].update(from: b + first, count: n - first) }
        }
        dl_atomic_store(counters, Int64(w + n))
        return n
    }

    /// Consumer side. Reads up to `count` frames into `dst`; returns frames read.
    @discardableResult
    public func read(into dst: [UnsafeMutablePointer<Float>], count: Int) -> Int {
        let w = Int(dl_atomic_load(counters))
        let r = Int(dl_atomic_load(counters + 1))
        let n = min(count, w - r)
        if n <= 0 { return 0 }
        let start = r & mask
        let first = min(n, capacity - start)
        for c in 0..<min(channels, dst.count) {
            dst[c].update(from: data[c] + start, count: first)
            if n > first { (dst[c] + first).update(from: data[c], count: n - first) }
        }
        dl_atomic_store(counters + 1, Int64(r + n))
        return n
    }

    /// Consumer side, real-time safe variant that writes into raw pointers without array allocs.
    @inline(__always)
    public func read(_ d0: UnsafeMutablePointer<Float>, _ d1: UnsafeMutablePointer<Float>,
                     _ d2: UnsafeMutablePointer<Float>?, _ d3: UnsafeMutablePointer<Float>?, count: Int) -> Int {
        let w = Int(dl_atomic_load(counters))
        let r = Int(dl_atomic_load(counters + 1))
        let n = min(count, w - r)
        if n <= 0 { return 0 }
        let start = r & mask
        let first = min(n, capacity - start)
        func copy(_ c: Int, _ d: UnsafeMutablePointer<Float>) {
            d.update(from: data[c] + start, count: first)
            if n > first { (d + first).update(from: data[c], count: n - first) }
        }
        copy(0, d0)
        if channels > 1 { copy(1, d1) }
        if channels > 2, let d2 = d2 { copy(2, d2) }
        if channels > 3, let d3 = d3 { copy(3, d3) }
        dl_atomic_store(counters + 1, Int64(r + n))
        return n
    }

    /// Consumer side: drop everything currently readable.
    public func discardAll() {
        let w = dl_atomic_load(counters)
        dl_atomic_store(counters + 1, w)
    }
}

/// A 64-bit value shared between threads with acquire/release semantics.
public final class AtomicInt64: @unchecked Sendable {
    private let p: UnsafeMutablePointer<Int64>
    public init(_ v: Int64 = 0) { p = .allocate(capacity: 1); p.initialize(to: v) }
    deinit { p.deallocate() }
    @inline(__always) public func load() -> Int64 { dl_atomic_load(p) }
    @inline(__always) public func store(_ v: Int64) { dl_atomic_store(p, v) }
    @inline(__always) @discardableResult public func add(_ v: Int64) -> Int64 { dl_atomic_add(p, v) }
    @inline(__always) public func exchange(_ v: Int64) -> Int64 { dl_atomic_exchange(p, v) }
}

/// A Double shared between threads (stored as its bit pattern).
public final class AtomicDouble: @unchecked Sendable {
    private let a: AtomicInt64
    public init(_ v: Double = 0) { a = AtomicInt64(Int64(bitPattern: v.bitPattern)) }
    @inline(__always) public func load() -> Double { Double(bitPattern: UInt64(bitPattern: a.load())) }
    @inline(__always) public func store(_ v: Double) { a.store(Int64(bitPattern: v.bitPattern)) }
}
