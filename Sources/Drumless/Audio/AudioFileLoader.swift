import AVFoundation
import DrumlessCore
import Foundation

enum AudioLoadError: LocalizedError {
    case protectedContent
    case unreadable(String)
    case empty
    var errorDescription: String? {
        switch self {
        case .protectedContent:
            return "This song is protected by Apple Music DRM, so its file can't be read. Drumless will use Live mode instead."
        case .unreadable(let m): return "Couldn't read the audio file: \(m)"
        case .empty: return "The audio file is empty."
        }
    }
}

/// Decodes any AVFoundation-readable file to 44.1 kHz stereo float.
enum AudioFileLoader {
    static func isProtected(_ url: URL) async -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "m4p" || ext == "movpkg" { return true }
        let asset = AVURLAsset(url: url)
        return (try? await asset.load(.hasProtectedContent)) ?? false
    }

    /// `maxSeconds`: stop after this much audio (for short samples; nil = the whole file).
    static func load(_ url: URL, maxSeconds: Double? = nil, progress: (Double) -> Void = { _ in }) throws -> PCMStereo {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw AudioLoadError.unreadable(error.localizedDescription) }
        let format = file.processingFormat
        var total = Int(file.length)
        if let m = maxSeconds { total = min(total, Int(m * format.sampleRate)) }
        if total <= 0 { throw AudioLoadError.empty }
        let channels = Int(format.channelCount)
        let chunk: AVAudioFrameCount = 1 << 16
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { throw AudioLoadError.unreadable("buffer") }
        var left = [Float](), right = [Float]()
        left.reserveCapacity(total)
        right.reserveCapacity(total)
        while file.framePosition < file.length && left.count < total {
            do { try file.read(into: buffer, frameCount: chunk) } catch { throw AudioLoadError.unreadable(error.localizedDescription) }
            let n = Int(buffer.frameLength)
            if n == 0 { break }
            guard let data = buffer.floatChannelData else { throw AudioLoadError.unreadable("not float PCM") }
            left.append(contentsOf: UnsafeBufferPointer(start: data[0], count: n))
            if channels > 1 {
                right.append(contentsOf: UnsafeBufferPointer(start: data[1], count: n))
            } else {
                right.append(contentsOf: UnsafeBufferPointer(start: data[0], count: n))
            }
            progress(Double(left.count) / Double(max(total, 1)))
        }
        if left.isEmpty { throw AudioLoadError.empty }
        if left.count > total { left.removeLast(left.count - total); right.removeLast(right.count - total) }
        let sr = format.sampleRate
        if abs(sr - Spec.sampleRate) > 0.5 {
            let rs = StreamingResampler(inputRate: sr, outputRate: Spec.sampleRate, channels: 2)
            // flush the filter tail with zeros so the end of the song is kept
            let pad = [Float](repeating: 0, count: 64)
            var outL = [Float](), outR = [Float]()
            left.withUnsafeBufferPointer { l in right.withUnsafeBufferPointer { r in
                let o = rs.process([l.baseAddress!, r.baseAddress!], count: left.count)
                outL = o[0]; outR = o[1]
            } }
            pad.withUnsafeBufferPointer { p in
                let o = rs.process([p.baseAddress!, p.baseAddress!], count: pad.count)
                outL += o[0]; outR += o[1]
            }
            let expected = Int((Double(left.count) * Spec.sampleRate / sr).rounded())
            if outL.count > expected { outL.removeLast(outL.count - expected); outR.removeLast(outR.count - expected) }
            return PCMStereo(left: outL, right: outR)
        }
        return PCMStereo(left: left, right: right)
    }

    /// Min/max peaks for drawing (`columns` buckets).
    static func peaks(_ s: PCMStereo, columns: Int) -> [Float] {
        let cols = max(1, columns)
        var out = [Float](repeating: 0, count: cols)
        let per = max(1, s.count / cols)
        for c in 0..<cols {
            let a = c * per
            if a >= s.count { break }
            let b = min(s.count, a + per)
            var m: Float = 0
            var i = a
            while i < b { m = max(m, abs(s.left[i]), abs(s.right[i])); i += 4 }
            out[c] = m
        }
        return out
    }
}
