import Foundation

/// Streaming band-limited resampler (windowed-sinc, Blackman window, polyphase table with
/// linear interpolation between phases). Used to bring captured audio (usually 48 kHz) to 44.1 kHz.
public final class StreamingResampler {
    public let inputRate: Double
    public let outputRate: Double
    public let channels: Int
    private let step: Double            // input samples per output sample
    private let taps: Int               // one-sided zero crossings
    private let phases = 512
    private let table: [Float]          // (phases+1) × (2*taps)
    private var hist: [[Float]]         // per channel input history
    private var pos: Double             // position of next output sample, relative to hist[0]
    public let passthrough: Bool

    public init(inputRate: Double, outputRate: Double, channels: Int = 2, zeroCrossings: Int = 24) {
        self.inputRate = inputRate
        self.outputRate = outputRate
        self.channels = channels
        self.step = inputRate / outputRate
        self.taps = zeroCrossings
        self.passthrough = abs(inputRate - outputRate) < 1e-6
        let cutoff = min(1.0, outputRate / inputRate) * 0.95   // fraction of input Nyquist
        let width = 2 * zeroCrossings
        var t = [Float](repeating: 0, count: (phases + 1) * width)
        for p in 0...phases {
            let frac = Double(p) / Double(phases)
            var sum = 0.0
            var row = [Double](repeating: 0, count: width)
            for j in 0..<width {
                // tap j sits at input offset (j - taps + 1) from floor(pos); distance from pos:
                let x = Double(j - zeroCrossings + 1) - frac
                let arg = Double.pi * cutoff * x
                let sinc = abs(x) < 1e-12 ? 1.0 : sin(arg) / arg
                let u = (x + Double(zeroCrossings)) / Double(2 * zeroCrossings)   // 0…1 across the support
                let w = (u <= 0 || u >= 1) ? 0 : 0.42 - 0.5 * cos(2 * .pi * u) + 0.08 * cos(4 * .pi * u)
                row[j] = cutoff * sinc * w
                sum += row[j]
            }
            for j in 0..<width { t[p * width + j] = Float(row[j] / sum) }   // unity DC gain per phase
        }
        table = t
        hist = Array(repeating: [Float](repeating: 0, count: zeroCrossings), count: channels)
        pos = Double(zeroCrossings - 1)
    }

    /// Resample `count` frames of channel-separated input. Returns output channels.
    public func process(_ input: [UnsafePointer<Float>], count: Int) -> [[Float]] {
        precondition(input.count == channels)
        if passthrough {
            return input.map { Array(UnsafeBufferPointer(start: $0, count: count)) }
        }
        for c in 0..<channels { hist[c].append(contentsOf: UnsafeBufferPointer(start: input[c], count: count)) }
        let width = 2 * taps
        let avail = hist[0].count
        var outs = Array(repeating: [Float](), count: channels)
        let estimate = Int(Double(count) / step) + 2
        for c in 0..<channels { outs[c].reserveCapacity(estimate) }
        // need samples floor(pos) - taps + 1 … floor(pos) + taps
        while true {
            let ip = Int(pos.rounded(.down))
            if ip + taps >= avail { break }
            let frac = pos - Double(ip)
            let pf = frac * Double(phases)
            let p0 = min(Int(pf), phases - 1)
            let a = Float(pf - Double(p0))
            let base0 = p0 * width, base1 = (p0 + 1) * width
            let first = ip - taps + 1
            table.withUnsafeBufferPointer { tb in
                for c in 0..<channels {
                    hist[c].withUnsafeBufferPointer { h in
                        var s0: Float = 0, s1: Float = 0
                        for j in 0..<width {
                            let x = h[first + j]
                            s0 += x * tb[base0 + j]
                            s1 += x * tb[base1 + j]
                        }
                        outs[c].append(s0 + (s1 - s0) * a)
                    }
                }
            }
            pos += step
        }
        // drop history we no longer need (keep `width` samples before pos)
        let keepFrom = max(0, Int(pos.rounded(.down)) - taps + 1)
        if keepFrom > 0 {
            for c in 0..<channels { hist[c].removeFirst(keepFrom) }
            pos -= Double(keepFrom)
        }
        return outs
    }

    public func reset() {
        hist = Array(repeating: [Float](repeating: 0, count: taps), count: channels)
        pos = Double(taps - 1)
    }
}
