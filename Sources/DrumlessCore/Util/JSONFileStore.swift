import Foundation

/// One Codable value kept in one JSON file. Reads and writes go through a lock, so any thread may
/// use it. Every change is written at once with an atomic file replace, so a crash never leaves a
/// half-written file. A file that is missing, damaged or larger than `maxBytes` is treated as
/// empty instead of being trusted.
public final class JSONFileStore<Value: Codable>: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    private var value: Value
    private let empty: Value

    public init(url: URL, empty: Value, maxBytes: Int = 32 << 20) {
        self.url = url
        self.empty = empty
        var v = empty
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.intValue, size <= maxBytes,
           let d = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(Value.self, from: d) {
            v = decoded
        }
        value = v
    }

    /// Reads under the lock.
    public func read<T>(_ body: (Value) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(value)
    }

    /// Changes the value under the lock, then writes the file.
    public func update(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&value)
        let snapshot = value
        lock.unlock()
        write(snapshot)
    }

    /// Back to the empty value; the file is deleted.
    public func reset() {
        lock.lock(); value = empty; lock.unlock()
        try? FileManager.default.removeItem(at: url)
    }

    private func write(_ v: Value) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        if let d = try? enc.encode(v) { try? d.write(to: url, options: .atomic) }
    }
}
