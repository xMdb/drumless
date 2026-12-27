import DrumlessCore
import Foundation

/// Reads whole files with big reads. On a network share (SMB) four 4 MiB reads are kept in
/// flight at once, so the transfer isn't paced by one request's round trip, and the file is
/// never seeked or read in small pieces (what makes decoders slow over SMB).
enum FastFileReader {
    struct Failure: LocalizedError { let message: String; var errorDescription: String? { message } }

    static func read(_ url: URL, inFlight: Int = 4, progress: @escaping (Double) -> Void = { _ in },
                     isCancelled: @escaping () -> Bool = { false }) throws -> Data {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw Failure(message: "Couldn't open \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw Failure(message: "Couldn't read \(url.lastPathComponent)") }
        let size = Int(st.st_size)
        guard size > 0 else { throw AudioLoadError.empty }
        guard size < 3 << 30 else { throw Failure(message: "\(url.lastPathComponent) is too large (over 3 GB).") }
        #if os(macOS)
        _ = fcntl(fd, F_RDAHEAD, 1)
        #endif
        let chunk = 4 << 20
        let parts = (size + chunk - 1) / chunk
        let workers = max(1, min(inFlight, parts))
        var data = Data(count: size)
        let state = ReadState()
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            let ptr = UnsafeMutableRawPointer(base)
            DispatchQueue.concurrentPerform(iterations: workers) { w in
                var k = w
                while k < parts {
                    if state.failed || isCancelled() { return }
                    let off = k * chunk, len = min(chunk, size - off)
                    var got = 0
                    while got < len {
                        let r = pread(fd, ptr + off + got, len - got, off_t(off + got))
                        if r < 0 && errno == EINTR { continue }
                        if r <= 0 {
                            state.fail(r == 0 ? "\(url.lastPathComponent) ended early" : String(cString: strerror(errno)))
                            return
                        }
                        got += r
                    }
                    progress(state.add(len, of: size))
                    k += workers
                }
            }
        }
        if isCancelled() { throw SeparationError.cancelled }
        if let f = state.failure { throw Failure(message: "Couldn't read \(url.lastPathComponent): \(f)") }
        return data
    }

    /// Shared by the reading threads.
    private final class ReadState: @unchecked Sendable {
        private let lock = NSLock()
        private var done = 0
        private(set) var failure: String?
        var failed: Bool { lock.lock(); defer { lock.unlock() }; return failure != nil }
        func fail(_ m: String) { lock.lock(); if failure == nil { failure = m }; lock.unlock() }
        func add(_ n: Int, of total: Int) -> Double { lock.lock(); done += n; let f = Double(done) / Double(total); lock.unlock(); return f }
    }

    static func isOnNetworkVolume(_ url: URL) -> Bool {
        guard let v = try? url.resourceValues(forKeys: [.volumeIsLocalKey]), let local = v.volumeIsLocal else { return false }
        return !local
    }
}

/// Decodes a song for separation: FLAC with the Rust decoder straight from memory (all cores),
/// anything else with AVFoundation. Files on a network share are first read in one go with
/// `FastFileReader` (and, for formats AVFoundation must open by path, put in a local temporary
/// file that is deleted right after decoding).
enum TrackLoader {
    static func decode(_ url: URL, progress: @escaping (Double) -> Void = { _ in }, isCancelled: @escaping () -> Bool = { false }) throws -> PCMStereo {
        let network = FastFileReader.isOnNetworkVolume(url)
        let ext = url.pathExtension.lowercased()
        if ext == "flac" {
            let data = network ? try FastFileReader.read(url, progress: { progress(0.8 * $0) }, isCancelled: isCancelled)
                               : try Data(contentsOf: url, options: .alwaysMapped)
            if isCancelled() { throw SeparationError.cancelled }
            if let (pcm, rate) = try? FlacDecoder.decode(data) {
                progress(1)
                return to44k(pcm, rate: rate)
            }
            // a FLAC variant the fast decoder doesn't take (no length, 32-bit): AVFoundation
            if !network { return try AudioFileLoader.load(url, progress: progress) }
            return try viaTemporaryFile(data, ext: ext, progress: progress)
        }
        if network {
            let data = try FastFileReader.read(url, progress: { progress(0.6 * $0) }, isCancelled: isCancelled)
            if isCancelled() { throw SeparationError.cancelled }
            return try viaTemporaryFile(data, ext: ext) { progress(0.6 + 0.4 * $0) }
        }
        return try AudioFileLoader.load(url, progress: progress)
    }

    private static func viaTemporaryFile(_ data: Data, ext: String, progress: @escaping (Double) -> Void) throws -> PCMStereo {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Drumless-incoming", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let f = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext.isEmpty ? "audio" : ext)
        try data.write(to: f, options: [.atomic])
        defer { try? FileManager.default.removeItem(at: f) }
        return try AudioFileLoader.load(f, progress: progress)
    }

    /// Resample to 44.1 kHz (the separation model's rate) if needed.
    static func to44k(_ pcm: PCMStereo, rate: Double) -> PCMStereo {
        if abs(rate - Spec.sampleRate) <= 0.5 { return pcm }
        let rs = StreamingResampler(inputRate: rate, outputRate: Spec.sampleRate, channels: 2)
        var outL = [Float](), outR = [Float]()
        let expected = Int((Double(pcm.count) * Spec.sampleRate / rate).rounded())
        outL.reserveCapacity(expected + 64); outR.reserveCapacity(expected + 64)
        let block = 1 << 16
        var i = 0
        while i < pcm.count {
            let n = min(block, pcm.count - i)
            let o = rs.process([UnsafePointer(pcm.left + i), UnsafePointer(pcm.right + i)], count: n)
            outL += o[0]; outR += o[1]
            i += n
        }
        // flush the filter tail so the end of the song is kept
        let pad = [Float](repeating: 0, count: 64)
        pad.withUnsafeBufferPointer { p in
            let o = rs.process([p.baseAddress!, p.baseAddress!], count: pad.count)
            outL += o[0]; outR += o[1]
        }
        if outL.count > expected { outL.removeLast(outL.count - expected); outR.removeLast(outR.count - expected) }
        return PCMStereo(left: outL, right: outR)
    }
}
