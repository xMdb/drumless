import CDrumlessEngine
import Foundation

/// FLAC decoding with the Rust engine, straight from memory and in parallel: the file is split at
/// frame boundaries and each part is decoded on its own core (frames carry their sample position,
/// so the parts write to disjoint stretches of the output). Bit-exact with libFLAC / ffmpeg.
public enum FlacDecoder {
    public struct Info: Equatable, Sendable {
        public var sampleRate: Double
        public var channels: Int
        public var bits: Int
        public var totalSamples: Int
    }

    public enum Failure: Error, LocalizedError {
        case notFLAC, unsupported, damaged
        public var errorDescription: String? {
            switch self {
            case .notFLAC: return "Not a FLAC file."
            case .unsupported: return "This FLAC file uses a format Drumless can't read."
            case .damaged: return "The FLAC file is damaged."
            }
        }
    }

    public static func isFLAC(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress, raw.count > 0 else { return false }
            var i = DlFlacInfo()
            return dl_flac_info(p, raw.count, &i) == 0
        }
    }

    public static func info(_ data: Data) throws -> Info {
        try data.withUnsafeBytes { raw -> Info in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress, raw.count > 0 else { throw Failure.notFLAC }
            var i = DlFlacInfo()
            switch dl_flac_info(p, raw.count, &i) {
            case 0: return Info(sampleRate: Double(i.sample_rate), channels: Int(i.channels), bits: Int(i.bits), totalSamples: Int(i.total_samples))
            case -1: throw Failure.notFLAC
            default: throw Failure.unsupported
            }
        }
    }

    /// Decode to float stereo at the file's own sample rate (mono is duplicated).
    public static func decode(_ data: Data, threads: Int = ProcessInfo.processInfo.activeProcessorCount) throws -> (pcm: PCMStereo, sampleRate: Double) {
        let inf = try info(data)
        let total = inf.totalSamples
        guard total > 0, total < 1 << 34 else { throw Failure.unsupported }   // streams without a length aren't supported
        let out = PCMStereo(count: total)
        let failed = Flag()
        try data.withUnsafeBytes { raw in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { throw Failure.damaged }
            let len = raw.count
            let parts = max(1, min(threads, 64, len / (256 * 1024) + 1))
            var starts = [UInt64](repeating: 0, count: parts)
            let n = dl_flac_frame_starts(p, len, parts, &starts, parts)
            guard n > 0 else { throw Failure.damaged }
            let s = Array(starts.prefix(n))
            let l = out.left, r = out.right   // stable buffers; the parts write disjoint stretches
            DispatchQueue.concurrentPerform(iterations: s.count) { k in
                let stop = k + 1 < s.count ? s[k + 1] : UInt64(len)
                if dl_flac_decode_range(p, len, s[k], stop, l, r, total) < 0 { failed.set() }
            }
        }
        if failed.value { throw Failure.damaged }
        return (out, inf.sampleRate)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var v = false
        func set() { lock.lock(); v = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
    }
}
