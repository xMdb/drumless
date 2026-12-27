import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

/// Real-input FFT with *standard* (unscaled) conventions:
///   forward:  X[k] = Σ_t x[t]·e^{-2πikt/n},   k = 0 … n/2  (n/2+1 complex bins)
///   inverse:  x[t] = (1/n) Σ_k X[k]·e^{+2πikt/n}  (Hermitian spectrum; im[0], im[n/2] ignored)
/// Uses vDSP on Apple platforms (scale factors calibrated at init), a portable radix-2 FFT elsewhere.
public final class RealFFT {
    public let n: Int
    public var binCount: Int { n / 2 + 1 }
    private let half: Int

    #if canImport(Accelerate)
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private let bufRe: UnsafeMutablePointer<Float>
    private let bufIm: UnsafeMutablePointer<Float>
    private var forwardScale: Float = 0.5
    private var inverseScale: Float
    #else
    private let cosT: [Double]
    private let sinT: [Double]
    private var wr: [Double]
    private var wi: [Double]
    private let bitrev: [Int]
    #endif

    public init(n: Int) {
        precondition(n >= 4 && (n & (n - 1)) == 0, "FFT size must be a power of two")
        self.n = n
        self.half = n / 2
        #if canImport(Accelerate)
        log2n = vDSP_Length(n.trailingZeroBitCount)
        guard let s = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { fatalError("vDSP_create_fftsetup failed") }
        setup = s
        bufRe = .allocate(capacity: n / 2)
        bufIm = .allocate(capacity: n / 2)
        bufRe.initialize(repeating: 0, count: n / 2)
        bufIm.initialize(repeating: 0, count: n / 2)
        inverseScale = 1.0 / Float(n)
        calibrate()
        #else
        var c = [Double](repeating: 0, count: n / 2)
        var s = [Double](repeating: 0, count: n / 2)
        for k in 0..<(n / 2) {
            c[k] = cos(-2.0 * Double.pi * Double(k) / Double(n))
            s[k] = sin(-2.0 * Double.pi * Double(k) / Double(n))
        }
        cosT = c; sinT = s
        wr = [Double](repeating: 0, count: n)
        wi = [Double](repeating: 0, count: n)
        var br = [Int](repeating: 0, count: n)
        let bits = n.trailingZeroBitCount
        for i in 0..<n {
            var x = i, r = 0
            for _ in 0..<bits { r = (r << 1) | (x & 1); x >>= 1 }
            br[i] = r
        }
        bitrev = br
        #endif
    }

    deinit {
        #if canImport(Accelerate)
        vDSP_destroy_fftsetup(setup)
        bufRe.deallocate()
        bufIm.deallocate()
        #endif
    }

    #if canImport(Accelerate)
    /// Measure vDSP's scaling so the public API is exactly the standard DFT regardless of convention.
    private func calibrate() {
        let x = UnsafeMutablePointer<Float>.allocate(capacity: n)
        let re = UnsafeMutablePointer<Float>.allocate(capacity: half + 1)
        let im = UnsafeMutablePointer<Float>.allocate(capacity: half + 1)
        defer { x.deallocate(); re.deallocate(); im.deallocate() }
        // Impulse -> DFT is all ones.
        x.initialize(repeating: 0, count: n)
        x[0] = 1
        forwardScale = 1
        forward(x, re: re, im: im)
        if re[1].isFinite && abs(re[1]) > 1e-12 { forwardScale = 1 / re[1] }
        // All-ones spectrum -> impulse of height 1.
        for k in 0...half { re[k] = 1; im[k] = 0 }
        inverseScale = 1
        inverse(re: re, im: im, x)
        if x[0].isFinite && abs(x[0]) > 1e-12 { inverseScale = 1 / x[0] }
    }
    #endif

    /// `x`: n real samples. Writes n/2+1 bins to `re`/`im`.
    public func forward(_ x: UnsafePointer<Float>, re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>) {
        #if canImport(Accelerate)
        var split = DSPSplitComplex(realp: bufRe, imagp: bufIm)
        x.withMemoryRebound(to: DSPComplex.self, capacity: half) { cx in
            vDSP_ctoz(cx, 2, &split, 1, vDSP_Length(half))
        }
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
        var s = forwardScale
        re[0] = bufRe[0] * s
        im[0] = 0
        re[half] = bufIm[0] * s
        im[half] = 0
        vDSP_vsmul(bufRe + 1, 1, &s, re + 1, 1, vDSP_Length(half - 1))
        vDSP_vsmul(bufIm + 1, 1, &s, im + 1, 1, vDSP_Length(half - 1))
        #else
        for i in 0..<n { wr[bitrev[i]] = Double(x[i]); wi[bitrev[i]] = 0 }
        butterflies(sign: 1)
        for k in 0...half { re[k] = Float(wr[k]); im[k] = Float(wi[k]) }
        im[0] = 0; im[half] = 0
        #endif
    }

    /// Hermitian inverse. Writes n real samples to `x`.
    public func inverse(re: UnsafePointer<Float>, im: UnsafePointer<Float>, _ x: UnsafeMutablePointer<Float>) {
        #if canImport(Accelerate)
        bufRe[0] = re[0]
        bufIm[0] = re[half]
        for k in 1..<half { bufRe[k] = re[k]; bufIm[k] = im[k] }
        var split = DSPSplitComplex(realp: bufRe, imagp: bufIm)
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Inverse))
        x.withMemoryRebound(to: DSPComplex.self, capacity: half) { cx in
            vDSP_ztoc(&split, 1, cx, 2, vDSP_Length(half))
        }
        var s = inverseScale
        vDSP_vsmul(x, 1, &s, x, 1, vDSP_Length(n))
        #else
        // Build the full Hermitian spectrum, inverse via conjugate trick.
        var fr = [Double](repeating: 0, count: n)
        var fi = [Double](repeating: 0, count: n)
        fr[0] = Double(re[0]); fi[0] = 0
        fr[half] = Double(re[half]); fi[half] = 0
        for k in 1..<half {
            fr[k] = Double(re[k]); fi[k] = Double(im[k])
            fr[n - k] = Double(re[k]); fi[n - k] = -Double(im[k])
        }
        for i in 0..<n { wr[bitrev[i]] = fr[i]; wi[bitrev[i]] = -fi[i] }
        butterflies(sign: 1)
        let inv = 1.0 / Double(n)
        for i in 0..<n { x[i] = Float(wr[i] * inv) }
        #endif
    }

    #if !canImport(Accelerate)
    private func butterflies(sign: Double) {
        var size = 2
        while size <= n {
            let halfSize = size / 2
            let step = n / size
            var start = 0
            while start < n {
                for j in 0..<halfSize {
                    let c = cosT[j * step], s = sinT[j * step] * sign
                    let a = start + j, b = a + halfSize
                    let tr = wr[b] * c - wi[b] * s
                    let ti = wr[b] * s + wi[b] * c
                    wr[b] = wr[a] - tr; wi[b] = wi[a] - ti
                    wr[a] += tr; wi[a] += ti
                }
                start += size
            }
            size *= 2
        }
    }
    #endif
}
