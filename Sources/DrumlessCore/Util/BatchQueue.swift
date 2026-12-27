import Foundation

/// The order and state of a long batch job (preparing a whole folder): items in folder order,
/// each done, failed or skipped once; pausing keeps the place. Not thread-safe: the owner uses it
/// from one thread and runs the work itself.
public struct BatchQueue<Item: Hashable>: Sendable where Item: Sendable {
    public private(set) var pending: [Item]
    public private(set) var done: [Item] = []
    public private(set) var failed: [(item: Item, reason: String)] = []
    public private(set) var skipped = 0
    public var paused = false
    public let total: Int

    /// `isDone`: items already finished (cached) are skipped up front.
    public init(_ items: [Item], isDone: (Item) -> Bool) {
        var p: [Item] = [], s = 0
        var seen = Set<Item>()
        for i in items where seen.insert(i).inserted { if isDone(i) { s += 1 } else { p.append(i) } }
        pending = p; skipped = s; total = p.count
    }

    /// The next item to work on (nil when paused or finished).
    public var next: Item? { paused ? nil : pending.first }
    public var isFinished: Bool { pending.isEmpty }
    public var progress: Double { total == 0 ? 1 : Double(done.count + failed.count) / Double(total) }

    public mutating func finish(_ i: Item) { if let k = pending.firstIndex(of: i) { pending.remove(at: k); done.append(i) } }
    public mutating func fail(_ i: Item, _ reason: String) { if let k = pending.firstIndex(of: i) { pending.remove(at: k); failed.append((i, reason)) } }
    public mutating func cancel() { pending.removeAll() }
}
