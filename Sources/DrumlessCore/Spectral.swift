import Foundation

/// Signal constants shared by the separator, the analysis and the Core ML model.
/// These match Deezer Spleeter (4stems): 44.1 kHz, n_fft 4096, hop 1024, periodic Hann.
public enum Spec {
    public static let sampleRate: Double = 44_100
    public static let nFFT = 4096
    public static let hop = 1024
    public static let bins = nFFT / 2 + 1          // 2049
    /// Frequency bins fed to the network (0 … 16.5 kHz). Above this the drum mask is extended.
    public static let modelBins = 1536
    /// Time frames per network window.
    public static let modelFrames = 512
    /// Bins averaged to extend the drum mask above `modelBins` (13.8 – 16.5 kHz).
    public static let extensionBins = 256
    /// Spleeter's window-compensation factor for Hann @ 75 % overlap.
    public static let olaScale: Float = 2.0 / 3.0
    /// Analysis frame rate (frames / second).
    public static var frameRate: Double { sampleRate / Double(hop) }
    /// Frame i (of a stream that is prefixed by nFFT zeros) is centred at sample i*hop - nFFT/2.
    public static func frameCenterSeconds(_ frame: Double) -> Double {
        (frame * Double(hop) - Double(nFFT / 2)) / sampleRate
    }
    /// Number of STFT frames for `samples` input samples (Spleeter v2: prepend nFFT zeros, pad end).
    public static func frameCount(samples: Int) -> Int {
        let l = samples + nFFT
        return (l + hop - 1) / hop
    }

    /// Periodic Hann window of length nFFT.
    public static let window: [Float] = (0..<nFFT).map { i in
        Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(nFFT)))
    }
}

/// Log-spaced band energies, chroma and spectral flux — the features used by the beat tracker.
public struct BandAnalyzer {
    public static let bandCount = 48
    public let edges: [(Int, Int)]
    /// For chroma: (bin, pitch class) for bins in 60 Hz … 5 kHz.
    let chromaBins: [(bin: Int, pc: Int, w: Float)]

    public init() {
        let n = BandAnalyzer.bandCount
        let fmin = 30.0, fmax = 16_000.0
        let binHz = Spec.sampleRate / Double(Spec.nFFT)
        var e: [(Int, Int)] = []
        var bounds: [Int] = []
        for i in 0...n {
            let f = fmin * pow(fmax / fmin, Double(i) / Double(n))
            var b = Int((f / binHz).rounded(.toNearestOrAwayFromZero))
            b = min(max(b, 1), Spec.bins - 1)
            bounds.append(b)
        }
        for i in 0..<n {
            let a = bounds[i]
            let b = max(bounds[i + 1], a + 1)
            e.append((a, b))
        }
        edges = e
        var cb: [(bin: Int, pc: Int, w: Float)] = []
        for bin in 1..<Spec.bins {
            let f = Double(bin) * binHz
            if f < 60 || f > 5_000 { continue }
            let midi = 69.0 + 12.0 * log2(f / 440.0)
            let pc = ((Int(midi.rounded()) % 12) + 12) % 12
            cb.append((bin, pc, 1))
        }
        chromaBins = cb
    }

    /// `power`: |X|² for one (mono) frame, `Spec.bins` values. Writes `bandCount` log energies.
    @inline(__always)
    public func bands(power: UnsafePointer<Float>, out: UnsafeMutablePointer<Float>) {
        for (j, (a, b)) in edges.enumerated() {
            var s: Float = 0
            for k in a..<b { s += power[k] }
            let mean = s / Float(b - a)
            out[j] = log1pf(mean * 0.1)
        }
    }

    /// 12-bin chroma (L1-normalised) from magnitudes |X| of one frame.
    public func chroma(magnitude: UnsafePointer<Float>, out: UnsafeMutablePointer<Float>) {
        for i in 0..<12 { out[i] = 0 }
        for c in chromaBins { out[c.pc] += magnitude[c.bin] * c.w }
        var s: Float = 0
        for i in 0..<12 { s += out[i] }
        if s > 1e-9 { for i in 0..<12 { out[i] /= s } }
    }
}

/// Spectral-flux onset envelope (positive band increments), high-passed and unit-variance.
public enum OnsetEnvelope {
    /// `bands`: frames × bandCount (row-major). Returns one value per frame.
    public static func flux(bands: [Float], frames: Int, bandCount: Int = BandAnalyzer.bandCount) -> [Double] {
        var flux = [Double](repeating: 0, count: frames)
        if frames < 2 { return flux }
        bands.withUnsafeBufferPointer { b in
            for i in 1..<frames {
                var s: Float = 0
                let cur = i * bandCount, prev = (i - 1) * bandCount
                for j in 0..<bandCount {
                    let d = b[cur + j] - b[prev + j]
                    if d > 0 { s += d }
                }
                flux[i] = Double(s)
            }
        }
        return flux
    }

    /// High-pass (subtract ~0.5 s moving average, edge-padded), half-wave rectify, unit variance.
    public static func normalize(_ flux: [Double]) -> [Double] {
        let n = flux.count
        if n == 0 { return [] }
        var w = Int((0.5 * Spec.frameRate).rounded(.toNearestOrAwayFromZero))
        w |= 1
        let r = w / 2
        // prefix sums over edge-padded signal
        var padded = [Double](repeating: 0, count: n + 2 * r)
        for i in 0..<(n + 2 * r) {
            let j = min(max(i - r, 0), n - 1)
            padded[i] = flux[j]
        }
        var ps = [Double](repeating: 0, count: padded.count + 1)
        for i in 0..<padded.count { ps[i + 1] = ps[i] + padded[i] }
        var env = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let ma = (ps[i + w] - ps[i]) / Double(w)
            env[i] = max(flux[i] - ma, 0)
        }
        let mean = env.reduce(0, +) / Double(n)
        var v = 0.0
        for x in env { v += (x - mean) * (x - mean) }
        let sd = (v / Double(n)).squareRoot()
        if sd > 0 { for i in 0..<n { env[i] /= sd } }
        return env
    }
}
