import Foundation

/// Fixed-size stereo float buffer with stable addresses (safe to read from real-time audio threads).
public final class PCMStereo: @unchecked Sendable {
    public let count: Int
    public let left: UnsafeMutablePointer<Float>
    public let right: UnsafeMutablePointer<Float>

    public init(count: Int) {
        self.count = count
        let c = max(count, 1)
        left = .allocate(capacity: c)
        right = .allocate(capacity: c)
        left.initialize(repeating: 0, count: c)
        right.initialize(repeating: 0, count: c)
    }

    public convenience init(left l: [Float], right r: [Float]) {
        precondition(l.count == r.count)
        self.init(count: l.count)
        l.withUnsafeBufferPointer { if let b = $0.baseAddress, !l.isEmpty { left.update(from: b, count: l.count) } }
        r.withUnsafeBufferPointer { if let b = $0.baseAddress, !r.isEmpty { right.update(from: b, count: r.count) } }
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    @inline(__always) public func channel(_ c: Int) -> UnsafeMutablePointer<Float> { c == 0 ? left : right }

    public var duration: Double { Double(count) / Spec.sampleRate }

    /// self - other (sample-wise). Counts must match.
    public func subtracting(_ other: PCMStereo) -> PCMStereo {
        let out = PCMStereo(count: count)
        let n = min(count, other.count)
        for c in 0..<2 {
            let a = channel(c), b = other.channel(c), o = out.channel(c)
            for i in 0..<n { o[i] = a[i] - b[i] }
        }
        return out
    }

    /// Peak absolute sample value.
    public func peak() -> Float {
        var m: Float = 0
        for c in 0..<2 { let p = channel(c); for i in 0..<count { m = max(m, abs(p[i])) } }
        return m
    }
}

/// The neural network: maps a [2][modelFrames][modelBins] magnitude window to a drum ratio mask.
public protocol DrumMaskPredictor: AnyObject {
    func predictDrumMask(magnitudes: UnsafePointer<Float>, mask: UnsafeMutablePointer<Float>) throws
}

public enum SeparationError: Error, LocalizedError {
    case cancelled
    case empty
    public var errorDescription: String? {
        switch self {
        case .cancelled: return "Cancelled"
        case .empty: return "The track contains no audio."
        }
    }
}

/// Per-frame spectral work shared by the offline and streaming separators.
final class FrameKernel {
    let fft = RealFFT(n: Spec.nFFT)
    let frame = UnsafeMutablePointer<Float>.allocate(capacity: Spec.nFFT)
    let window: [Float] = Spec.window
    let analyzer = BandAnalyzer()
    let power = UnsafeMutablePointer<Float>.allocate(capacity: Spec.bins)
    let mono = UnsafeMutablePointer<Float>.allocate(capacity: Spec.bins)

    deinit { frame.deallocate(); power.deallocate(); mono.deallocate() }

    /// Window `n` samples starting at `start` of `src` (zero outside 0..<count) and FFT.
    func analyze(_ src: UnsafePointer<Float>, count: Int, start: Int, re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>) {
        let n = Spec.nFFT
        window.withUnsafeBufferPointer { w in
            for t in 0..<n {
                let s = start + t
                frame[t] = (s >= 0 && s < count) ? src[s] * w[t] : 0
            }
        }
        fft.forward(frame, re: re, im: im)
    }

    /// Inverse FFT, window, scale and overlap-add into `dst` at `start` (clipped to 0..<count).
    func synthesize(re: UnsafePointer<Float>, im: UnsafePointer<Float>, into dst: UnsafeMutablePointer<Float>, count: Int, start: Int) {
        let n = Spec.nFFT
        fft.inverse(re: re, im: im, frame)
        let k = Spec.olaScale
        window.withUnsafeBufferPointer { w in
            let t0 = max(0, -start), t1 = min(n, count - start)
            if t0 < t1 {
                for t in t0..<t1 { dst[start + t] += frame[t] * w[t] * k }
            }
        }
    }
}

/// Offline (whole-song) drum removal. Windows of 512 frames advance by 384 so every output frame
/// gets ≥ 64 frames (1.5 s) of context on each side.
public final class OfflineSeparator {
    public let predictor: DrumMaskPredictor
    public var leftContext = 64
    public var centerFrames = 384

    public init(predictor: DrumMaskPredictor) { self.predictor = predictor }

    public struct Output {
        public let drumless: PCMStereo
        public let features: RhythmFeatures
    }

    public func separate(_ mix: PCMStereo,
                         progress: (Double) -> Void = { _ in },
                         isCancelled: () -> Bool = { false }) throws -> Output {
        let n = mix.count
        if n == 0 { throw SeparationError.empty }
        let nf = Spec.frameCount(samples: n)
        let MB = Spec.modelBins, NB = Spec.bins, T = Spec.modelFrames
        let hop = Spec.hop, nfft = Spec.nFFT
        let kernel = FrameKernel()
        var features = RhythmFeatures(frames: nf)
        let re = [UnsafeMutablePointer<Float>.allocate(capacity: NB), UnsafeMutablePointer<Float>.allocate(capacity: NB)]
        let im = [UnsafeMutablePointer<Float>.allocate(capacity: NB), UnsafeMutablePointer<Float>.allocate(capacity: NB)]
        defer { re.forEach { $0.deallocate() }; im.forEach { $0.deallocate() } }

        // ---- pass 1: magnitudes for the network + mix band energies ----
        let mags = [UnsafeMutablePointer<Float>.allocate(capacity: nf * MB), UnsafeMutablePointer<Float>.allocate(capacity: nf * MB)]
        defer { mags.forEach { $0.deallocate() } }
        let bandsOut = UnsafeMutablePointer<Float>.allocate(capacity: BandAnalyzer.bandCount)
        defer { bandsOut.deallocate() }
        for i in 0..<nf {
            let start = i * hop - nfft
            for c in 0..<2 {
                kernel.analyze(mix.channel(c), count: n, start: start, re: re[c], im: im[c])
                let m = mags[c] + i * MB
                for k in 0..<MB { m[k] = (re[c][k] * re[c][k] + im[c][k] * im[c][k]).squareRoot() }
            }
            for k in 0..<NB {
                let r = 0.5 * (re[0][k] + re[1][k]), q = 0.5 * (im[0][k] + im[1][k])
                kernel.power[k] = r * r + q * q
            }
            kernel.analyzer.bands(power: kernel.power, out: bandsOut)
            features.mixBands.withUnsafeMutableBufferPointer { fb in
                for j in 0..<BandAnalyzer.bandCount { fb[i * BandAnalyzer.bandCount + j] = bandsOut[j] }
            }
            if i % 256 == 0 {
                progress(0.08 * Double(i) / Double(nf))
                if isCancelled() { throw SeparationError.cancelled }
            }
        }

        // ---- pass 2: network windows -> drum masks ----
        let masks = [UnsafeMutablePointer<Float>.allocate(capacity: nf * MB), UnsafeMutablePointer<Float>.allocate(capacity: nf * MB)]
        defer { masks.forEach { $0.deallocate() } }
        let winIn = UnsafeMutablePointer<Float>.allocate(capacity: 2 * T * MB)
        let winOut = UnsafeMutablePointer<Float>.allocate(capacity: 2 * T * MB)
        defer { winIn.deallocate(); winOut.deallocate() }
        let L = leftContext, C = centerFrames
        precondition(L + C <= T)
        let windowCount = (nf + C - 1) / C
        var w = 0
        var c0 = 0
        while c0 < nf {
            let s = c0 - L
            for c in 0..<2 {
                let base = winIn + c * T * MB
                for t in 0..<T {
                    let f = s + t
                    let row = base + t * MB
                    if f >= 0 && f < nf { row.update(from: mags[c] + f * MB, count: MB) } else { row.update(repeating: 0, count: MB) }
                }
            }
            try predictor.predictDrumMask(magnitudes: winIn, mask: winOut)
            let len = min(C, nf - c0)
            for c in 0..<2 {
                (masks[c] + c0 * MB).update(from: winOut + c * T * MB + L * MB, count: len * MB)
            }
            c0 += C
            w += 1
            progress(0.08 + 0.80 * Double(w) / Double(windowCount))
            if isCancelled() { throw SeparationError.cancelled }
        }

        // ---- pass 3: apply masks, resynthesize, collect drum / drumless features ----
        let drumless = PCMStereo(count: n)
        let ext = Spec.extensionBins
        // keep per-channel masked spectra for the mono feature sums
        let gRe = [UnsafeMutablePointer<Float>.allocate(capacity: NB), UnsafeMutablePointer<Float>.allocate(capacity: NB)]
        let gIm = [UnsafeMutablePointer<Float>.allocate(capacity: NB), UnsafeMutablePointer<Float>.allocate(capacity: NB)]
        defer { gRe.forEach { $0.deallocate() }; gIm.forEach { $0.deallocate() } }
        let chromaOut = UnsafeMutablePointer<Float>.allocate(capacity: 12)
        defer { chromaOut.deallocate() }
        let drumPow = UnsafeMutablePointer<Float>.allocate(capacity: NB)
        defer { drumPow.deallocate() }
        for i in 0..<nf {
            let start = i * hop - nfft
            for c in 0..<2 {
                kernel.analyze(mix.channel(c), count: n, start: start, re: re[c], im: im[c])
                let m = masks[c] + i * MB
                var hf: Float = 0
                for k in (MB - ext)..<MB { hf += m[k] }
                hf /= Float(ext)
                for k in 0..<NB {
                    let dm = k < MB ? m[k] : hf
                    let g = 1 - dm
                    gRe[c][k] = re[c][k] * g; gIm[c][k] = im[c][k] * g
                }
                kernel.synthesize(re: gRe[c], im: gIm[c], into: drumless.channel(c), count: n, start: start)
            }
            // mono features
            for k in 0..<NB {
                let mr = 0.5 * (re[0][k] + re[1][k]), mi = 0.5 * (im[0][k] + im[1][k])
                let gr = 0.5 * (gRe[0][k] + gRe[1][k]), gi = 0.5 * (gIm[0][k] + gIm[1][k])
                let dr = mr - gr, di = mi - gi          // drum stem = mix - drumless
                drumPow[k] = dr * dr + di * di
                kernel.mono[k] = (gr * gr + gi * gi).squareRoot()
            }
            kernel.analyzer.bands(power: drumPow, out: bandsOut)
            kernel.analyzer.chroma(magnitude: kernel.mono, out: chromaOut)
            features.drumBands.withUnsafeMutableBufferPointer { fb in
                for j in 0..<BandAnalyzer.bandCount { fb[i * BandAnalyzer.bandCount + j] = bandsOut[j] }
            }
            features.chroma.withUnsafeMutableBufferPointer { cb in
                for j in 0..<12 { cb[i * 12 + j] = chromaOut[j] }
            }
            if i % 256 == 0 {
                progress(0.88 + 0.12 * Double(i) / Double(nf))
                if isCancelled() { throw SeparationError.cancelled }
            }
        }
        progress(1)
        return Output(drumless: drumless, features: features)
    }
}

extension RhythmFeatures {
    /// Features of a song whose stems are known (tests, and songs separated elsewhere): mix bands
    /// from `mix`, drum bands from `drums`, chroma from `drumless`, framed exactly like
    /// `OfflineSeparator`.
    public static func extract(mix: PCMStereo, drums: PCMStereo, drumless: PCMStereo) -> RhythmFeatures {
        let n = mix.count
        let nf = Spec.frameCount(samples: n)
        var f = RhythmFeatures(frames: nf)
        let kernel = FrameKernel()
        let NB = Spec.bins, B = BandAnalyzer.bandCount
        let re = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: NB) }
        let im = (0..<2).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: NB) }
        let out = UnsafeMutablePointer<Float>.allocate(capacity: max(B, 12))
        defer { re.forEach { $0.deallocate() }; im.forEach { $0.deallocate() }; out.deallocate() }
        func mono(_ s: PCMStereo, _ i: Int, magnitude: Bool) {
            for c in 0..<2 { kernel.analyze(s.channel(c), count: n, start: i * Spec.hop - Spec.nFFT, re: re[c], im: im[c]) }
            for k in 0..<NB {
                let r = 0.5 * (re[0][k] + re[1][k]), q = 0.5 * (im[0][k] + im[1][k])
                if magnitude { kernel.mono[k] = (r * r + q * q).squareRoot() } else { kernel.power[k] = r * r + q * q }
            }
        }
        for i in 0..<nf {
            mono(mix, i, magnitude: false)
            kernel.analyzer.bands(power: kernel.power, out: out)
            for j in 0..<B { f.mixBands[i * B + j] = out[j] }
            mono(drums, i, magnitude: false)
            kernel.analyzer.bands(power: kernel.power, out: out)
            for j in 0..<B { f.drumBands[i * B + j] = out[j] }
            mono(drumless, i, magnitude: true)
            kernel.analyzer.chroma(magnitude: kernel.mono, out: out)
            for j in 0..<12 { f.chroma[i * 12 + j] = out[j] }
        }
        return f
    }
}
