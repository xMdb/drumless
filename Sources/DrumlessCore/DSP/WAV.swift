import Foundation

/// Minimal WAV (RIFF, 16-bit PCM stereo, 44.1 kHz) writer for exports.
public enum WAVWriter {
    public static func data(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int,
                            gainLeft: Float = 1, sampleRate: Int = Int(Spec.sampleRate)) -> Data {
        let channels = 2, bits = 16
        let byteRate = sampleRate * channels * bits / 8
        let dataBytes = count * channels * bits / 8
        var d = Data(capacity: 44 + dataBytes)
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + dataBytes))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(UInt16(channels))
        u32(UInt32(sampleRate)); u32(UInt32(byteRate)); u16(UInt16(channels * bits / 8)); u16(UInt16(bits))
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(dataBytes))
        var pcm = [Int16](repeating: 0, count: count * 2)
        for i in 0..<count {
            let l = max(-1, min(1, left[i] * gainLeft)), r = max(-1, min(1, right[i] * gainLeft))
            pcm[2 * i] = Int16((l * 32767).rounded())
            pcm[2 * i + 1] = Int16((r * 32767).rounded())
        }
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }
}

/// Compact on-disk storage for cached stems: interleaved Int16 with a small header.
public enum StemFile {
    static let magic: UInt32 = 0x444C_5331 // "DLS1"

    public static func encode(_ s: PCMStereo) -> Data {
        var d = Data(capacity: 20 + s.count * 4)
        var m = magic.littleEndian, n = UInt64(s.count).littleEndian
        withUnsafeBytes(of: &m) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: &n) { d.append(contentsOf: $0) }
        let peak = max(s.peak(), 1e-9)
        let scale = Float(32767) / max(peak, 1)       // keep headroom only if the stem clips
        var sc = scale.bitPattern.littleEndian
        withUnsafeBytes(of: &sc) { d.append(contentsOf: $0) }
        var pad: UInt32 = 0
        withUnsafeBytes(of: &pad) { d.append(contentsOf: $0) }
        var pcm = [Int16](repeating: 0, count: s.count * 2)
        for i in 0..<s.count {
            pcm[2 * i] = Int16(max(-32767, min(32767, (s.left[i] * scale).rounded())))
            pcm[2 * i + 1] = Int16(max(-32767, min(32767, (s.right[i] * scale).rounded())))
        }
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }

    public static func decode(_ d: Data) -> PCMStereo? {
        guard d.count >= 24 else { return nil }
        return d.withUnsafeBytes { raw -> PCMStereo? in
            guard raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian == magic else { return nil }
            let n = Int(raw.loadUnaligned(fromByteOffset: 4, as: UInt64.self).littleEndian)
            let scale = Float(bitPattern: raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian)
            // n comes from the file: compare by division so a corrupt header can't overflow
            guard n >= 0, n <= (d.count - 20) / 4, scale > 0, scale.isFinite else { return nil }
            let out = PCMStereo(count: n)
            let inv = 1 / scale
            let base = raw.baseAddress! + 20
            for i in 0..<n {
                let l = Int16(littleEndian: (base + 4 * i).loadUnaligned(as: Int16.self))
                let r = Int16(littleEndian: (base + 4 * i + 2).loadUnaligned(as: Int16.self))
                out.left[i] = Float(l) * inv
                out.right[i] = Float(r) * inv
            }
            return out
        }
    }
}
