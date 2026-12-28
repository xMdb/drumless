import Foundation

/// The songs around the one playing, the way Apple Music's controls see them: the list it was
/// picked from, an optional shuffled order, and a repeat mode. Items are IDs; the app maps them
/// to library tracks or folder files.
public struct PlayQueue: Equatable, Sendable {
    public enum Repeat: String, Codable, CaseIterable, Sendable {
        case off, all, one
        /// Off → all → one → off, like Apple Music's repeat button.
        public var next: Repeat { self == .off ? .all : self == .all ? .one : .off }
    }

    /// The list in its own order.
    public private(set) var items: [String]
    /// Play order: indices into `items`.
    public private(set) var order: [Int]
    /// Where in `order` the current song is.
    public private(set) var position: Int
    public private(set) var shuffle: Bool
    public var repeatMode: Repeat
    private var rng: SplitMix64

    /// `current` must be one of `items` (the first one is used otherwise).
    public init(items: [String], current: String, shuffle: Bool = false, repeatMode: Repeat = .off, seed: UInt64 = 0x9E37_79B9_7F4A_7C15) {
        self.items = items.isEmpty ? [current] : items
        self.repeatMode = repeatMode
        self.shuffle = false
        self.rng = SplitMix64(seed: seed)
        let i = self.items.firstIndex(of: current) ?? 0
        order = Array(self.items.indices)
        position = i
        if shuffle { setShuffle(true) }
    }

    public var current: String { items[order[position]] }

    /// Shuffling keeps the current song first and puts the rest in a random order; turning it
    /// off goes back to the list's order from the current song.
    public mutating func setShuffle(_ on: Bool) {
        let cur = order[position]
        shuffle = on
        if on {
            var rest = items.indices.filter { $0 != cur }
            for k in stride(from: rest.count - 1, to: 0, by: -1) {
                let j = Int(rng.next() % UInt64(k + 1))
                rest.swapAt(k, j)
            }
            order = [cur] + rest
            position = 0
        } else {
            order = Array(items.indices)
            position = cur
        }
    }

    /// The song the Next button goes to (repeat one doesn't hold it back), nil at the end of the
    /// list unless repeat all wraps around.
    public var peekNext: String? {
        if position + 1 < order.count { return items[order[position + 1]] }
        return repeatMode == .all ? items[order[0]] : nil
    }

    /// The Next button.
    @discardableResult
    public mutating func next() -> String? {
        if position + 1 < order.count {
            position += 1
        } else if repeatMode == .all {
            if shuffle { reshuffleForNewRound() } else { position = 0 }
        } else {
            return nil
        }
        return current
    }

    /// The song ended by itself: repeat one plays it again, otherwise the next song (or nil).
    @discardableResult
    public mutating func songEnded() -> String? {
        repeatMode == .one ? current : next()
    }

    /// The Previous button's step back: the song before (wrapping with repeat all), or nil at
    /// the start of the list. Restarting the current song when it has played a while is the
    /// caller's job (`restartsInstead`).
    @discardableResult
    public mutating func previous() -> String? {
        if position > 0 {
            position -= 1
        } else if repeatMode == .all, order.count > 1 {
            position = order.count - 1
        } else {
            return nil
        }
        return current
    }

    /// Like Apple Music: after the first few seconds, Previous goes back to the start of the song.
    public static func restartsInstead(atSeconds t: Double) -> Bool { t > 3 }

    /// A new round of a shuffled list with repeat all: a new order, not starting with the song
    /// that just played (when there are others).
    private mutating func reshuffleForNewRound() {
        let last = order[position]
        var all = Array(items.indices)
        for k in stride(from: all.count - 1, to: 0, by: -1) {
            let j = Int(rng.next() % UInt64(k + 1))
            all.swapAt(k, j)
        }
        if all.count > 1, all[0] == last { all.swapAt(0, 1) }
        order = all
        position = 0
    }
}

/// A small, fast, seedable random number generator (for repeatable shuffles in tests).
public struct SplitMix64: Equatable, Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
