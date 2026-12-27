import Foundation

/// Click sounds: synthesised from scratch at 44.1 kHz (no samples), plus your own samples.
public enum ClickSound: String, CaseIterable, Codable, Sendable, Identifiable {
    case classic, woodblock, cowbell, hihat, beep
    case digital, tick, sticks, rim, clave, marimba, pong, blip, kickHat, shaker, tambourine, bell, resonant, mechanical, snap
    /// Your own accent / beat samples (Settings › Metronome).
    case custom
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .classic: return "Classic"
        case .woodblock: return "Woodblock"
        case .cowbell: return "Cowbell"
        case .hihat: return "Hi-hat tick"
        case .beep: return "Beep"
        case .digital: return "Digital click"
        case .tick: return "Tick"
        case .sticks: return "Sticks"
        case .rim: return "Rimshot"
        case .clave: return "Clave"
        case .marimba: return "Marimba"
        case .pong: return "Pong"
        case .blip: return "Synth blip"
        case .kickHat: return "Kick & hat"
        case .shaker: return "Shaker"
        case .tambourine: return "Tambourine"
        case .bell: return "Bell"
        case .resonant: return "Resonant click"
        case .mechanical: return "Mechanical metronome"
        case .snap: return "Finger snap"
        case .custom: return "Custom samples…"
        }
    }
    /// The synthesised sounds (everything but `.custom`).
    public static var synthesized: [ClickSound] { allCases.filter { $0 != .custom } }
}

/// Click levels: 0 = bar downbeat, 1 = beat, 2 = subdivision.
public enum ClickSynth {
    public static func samples(_ sound: ClickSound, level: Int, sampleRate: Double = Spec.sampleRate) -> [Float] {
        let sr = sampleRate
        func env(_ n: Int, decay: Double) -> [Double] { (0..<n).map { exp(-Double($0) / (decay * sr)) } }
        var out: [Float]
        let gain: Double = level == 0 ? 1.0 : (level == 1 ? 0.72 : 0.42)
        var rng = SplitMix(seed: UInt64(17 + level * 31 + sound.rawValue.count * 7 + Int(sound.rawValue.unicodeScalars.first!.value)))
        /// pitch for this level: accent highest, subdivision lowest
        func pick(_ a: Double, _ b: Double, _ c: Double) -> Double { level == 0 ? a : (level == 1 ? b : c) }
        /// two-pole resonator (band-pass) run over an excitation
        func resonate(_ x: [Double], freq: Double, decay: Double) -> [Double] {
            let r = exp(-1 / (decay * sr)), w = 2 * Double.pi * freq / sr
            let a1 = 2 * r * cos(w), a2 = -r * r
            var y1 = 0.0, y2 = 0.0
            return x.map { v in let y = v + a1 * y1 + a2 * y2; y2 = y1; y1 = y; return y }
        }
        func impulse(_ n: Int) -> [Double] { var x = [Double](repeating: 0, count: n); if n > 0 { x[0] = 1 }; return x }
        func noiseBurst(_ n: Int, length: Double) -> [Double] {
            let m = Int(length * sr)
            return (0..<n).map { i in i < m ? rng.uniform() * exp(-Double(i) / (0.3 * length * sr)) : 0 }
        }
        func highpass(_ x: [Double], _ f: Double) -> [Double] {
            let a = exp(-2 * Double.pi * f / sr)
            var prevX = 0.0, prevY = 0.0
            return x.map { v in let y = a * (prevY + v - prevX); prevX = v; prevY = y; return y }
        }
        func lowpass(_ x: [Double], _ f: Double) -> [Double] {
            let a = exp(-2 * Double.pi * f / sr)
            var y = 0.0
            return x.map { v in y = (1 - a) * v + a * y; return y }
        }
        func add(_ a: [Double], _ b: [Double], _ gb: Double = 1) -> [Double] { zip(a, b).map { $0 + gb * $1 } }
        switch sound {
        case .classic:
            let f = pick(1760, 1320, 990)
            let n = Int(0.035 * sr)
            let e = env(n, decay: 0.007)
            out = (0..<n).map { i in Float(sin(2 * .pi * f * Double(i) / sr) * e[i]) }
        case .woodblock:
            let f1 = pick(2200, 1800, 1500)
            let n = Int(0.05 * sr)
            let e = env(n, decay: 0.009)
            out = (0..<n).map { i in
                let t = Double(i) / sr
                let v = 0.7 * sin(2 * .pi * f1 * t) + 0.3 * sin(2 * .pi * f1 * 1.59 * t) + 0.25 * rng.uniform() * exp(-t / 0.0015)
                return Float(v * e[i])
            }
        case .cowbell:
            let base = pick(800, 680, 560)
            let n = Int(0.12 * sr)
            let e = env(n, decay: 0.035)
            out = (0..<n).map { i in
                let t = Double(i) / sr
                let a = sin(2 * .pi * base * t), b = sin(2 * .pi * base * 1.48 * t)
                let sq = (a > 0 ? 1.0 : -1.0) * 0.35 + (b > 0 ? 1.0 : -1.0) * 0.25
                return Float(sq * e[i] * 0.8)
            }
        case .hihat:
            let n = Int(0.04 * sr)
            let e = env(n, decay: level == 0 ? 0.012 : 0.008)
            var prev = 0.0, prev2 = 0.0
            out = (0..<n).map { i in
                let x = rng.uniform()
                let hp = x - 2 * prev + prev2   // crude high-pass
                prev2 = prev; prev = x
                return Float(hp * 0.45 * e[i])
            }
        case .beep:
            let f = pick(1500, 1000, 800)
            let n = Int(0.05 * sr)
            out = (0..<n).map { i in
                let a = min(1.0, Double(i) / (0.002 * sr)) * min(1.0, Double(n - i) / (0.004 * sr))
                return Float(sin(2 * .pi * f * Double(i) / sr) * a * 0.8)
            }
        case .digital:
            // a short, bright click: an impulse through two tight high resonances
            let n = Int(0.02 * sr)
            let x = impulse(n)
            let f = pick(1.2, 1.0, 0.85)
            out = add(resonate(x, freq: 3500 * f, decay: 0.0022), resonate(x, freq: 6600 * f, decay: 0.0015), 0.7).map { Float($0) }
        case .tick:
            let n = Int(0.012 * sr)
            let x = highpass(noiseBurst(n, length: 0.0015), 6000)
            out = resonate(x, freq: pick(10_000, 8_200, 7_000), decay: 0.0012).map { Float($0) }
        case .sticks:
            // two sticks hitting: a noise crack plus the wood's body modes
            let n = Int(0.045 * sr)
            let x = add(impulse(n), noiseBurst(n, length: 0.0012), 0.6)
            let f = pick(1.15, 1.0, 0.9)
            out = add(add(resonate(x, freq: 1900 * f, decay: 0.010), resonate(x, freq: 4650 * f, decay: 0.006), 0.8),
                      highpass(noiseBurst(n, length: 0.002), 3000), 0.3).map { Float($0) }
        case .rim:
            let n = Int(0.06 * sr)
            let x = add(impulse(n), noiseBurst(n, length: 0.003), 0.8)
            let f = pick(1.12, 1.0, 0.9)
            out = add(add(resonate(x, freq: 1350 * f, decay: 0.016), resonate(x, freq: 3300 * f, decay: 0.009), 0.9),
                      resonate(x, freq: 520 * f, decay: 0.02), 0.4).map { Float($0) }
        case .clave:
            let n = Int(0.08 * sr)
            out = resonate(impulse(n), freq: pick(3000, 2500, 2150), decay: 0.022).map { Float($0) }
        case .marimba:
            let f = pick(880, 660, 550)
            let n = Int(0.18 * sr)
            out = (0..<n).map { i in
                let t = Double(i) / sr
                let v = sin(2 * .pi * f * t) * exp(-t / 0.06) + 0.35 * sin(2 * .pi * 3.93 * f * t) * exp(-t / 0.012)
                return Float(v * min(1, Double(i) / (0.0008 * sr)))
            }
        case .pong:
            let f = pick(1100, 880, 700)
            let n = Int(0.09 * sr)
            var ph = 0.0
            out = (0..<n).map { i in
                let t = Double(i) / sr
                ph += 2 * .pi * f * (1 + 0.6 * exp(-t / 0.006)) / sr
                return Float(sin(ph) * exp(-t / 0.035))
            }
        case .blip:
            let f = pick(1250, 940, 720)
            let n = Int(0.035 * sr)
            let sq = (0..<n).map { i -> Double in
                let t = Double(i) / sr
                return (sin(2 * .pi * f * t) >= 0 ? 1 : -1) * exp(-t / 0.012)
            }
            out = lowpass(lowpass(sq, 4500), 4500).map { Float($0) }
        case .kickHat:
            if level == 0 {
                // drum-machine kick on the downbeat
                let n = Int(0.22 * sr)
                var ph = 0.0
                out = (0..<n).map { i in
                    let t = Double(i) / sr
                    ph += 2 * .pi * (48 + 110 * exp(-t / 0.03)) / sr
                    return Float(sin(ph) * exp(-t / 0.09) + 0.3 * rng.uniform() * exp(-t / 0.0015))
                }
            } else {
                let n = Int(0.05 * sr)
                let x = highpass(highpass(noiseBurst(n, length: level == 1 ? 0.04 : 0.025), 7000), 7000)
                out = x.map { Float($0) }
            }
        case .shaker:
            let n = Int(0.07 * sr)
            let raw = (0..<n).map { i -> Double in
                let t = Double(i) / sr
                return rng.uniform() * min(1, t / 0.006) * exp(-t / 0.022)
            }
            out = lowpass(highpass(raw, 4500), 11_000).map { Float($0) }
        case .tambourine:
            let n = Int(0.14 * sr)
            let x = (0..<n).map { i -> Double in rng.uniform() * exp(-Double(i) / (0.03 * sr)) }
            var y = highpass(x, 6000)
            for jf in [5200.0, 6900, 8300, 9700] { y = add(y, resonate(x, freq: jf * pick(1.08, 1, 0.95), decay: 0.05), 0.08) }
            out = y.map { Float($0) }
        case .bell:
            let f = pick(1320, 1100, 880)
            let n = Int(0.35 * sr)
            out = (0..<n).map { i in
                let t = Double(i) / sr
                let v = sin(2 * .pi * f * t) * exp(-t / 0.16) + 0.5 * sin(2 * .pi * 2.76 * f * t) * exp(-t / 0.07)
                    + 0.25 * sin(2 * .pi * 5.40 * f * t) * exp(-t / 0.03)
                return Float(v * min(1, Double(i) / (0.0005 * sr)))
            }
        case .resonant:
            // an impulse into a tuned, high-Q resonator: a soft, pitched "tock" that cuts through
            let n = Int(0.07 * sr)
            let x = impulse(n)
            let f = pick(2093, 1568, 1319)
            out = add(resonate(x, freq: f, decay: 0.018), resonate(x, freq: f / 2, decay: 0.012), 0.35).map { Float($0) }
        case .mechanical:
            // the escapement's double tick on a wooden case; the downbeat rings its bell
            let n = Int((level == 0 ? 0.16 : 0.05) * sr)
            var x = impulse(n)
            let d = Int(0.006 * sr)
            if d < n { x[d] = 0.55 }
            var y = add(resonate(x, freq: 1150, decay: 0.008), resonate(x, freq: 3100, decay: 0.004), 0.5)
            y = add(y, highpass(noiseBurst(n, length: 0.001), 2000), 0.4)
            if level == 0 {
                let ding = (0..<n).map { i -> Double in let t = Double(i) / sr; return sin(2 * .pi * 2450 * t) * exp(-t / 0.06) }
                y = add(y, ding, 0.02)
            }
            out = y.map { Float($0) }
        case .snap:
            let n = Int(0.05 * sr)
            let x = noiseBurst(n, length: 0.004)
            out = add(resonate(x, freq: pick(2600, 2200, 1900), decay: 0.006), resonate(x, freq: 1200, decay: 0.01), 0.4).map { Float($0) }
        case .custom:
            return samples(.classic, level: level, sampleRate: sampleRate)   // the app swaps in your samples
        }
        // normalise peak, apply level gain, 0.5 ms fade-in and 2 ms fade-out to avoid clicks
        let peak = out.map { abs($0) }.max() ?? 1
        let g = Float(gain) / max(peak, 1e-6) * 0.9
        let fade = Int(0.0005 * sr), tail = min(out.count, Int(0.002 * sr))
        for i in 0..<out.count {
            var v = out[i] * g
            if i < fade { v *= Float(i) / Float(fade) }
            if i >= out.count - tail { v *= Float(out.count - i) / Float(tail) }
            out[i] = v
        }
        return out
    }

    /// A user sample prepared as a click: mono, at most 1.5 s, peak-normalised for its level.
    public static func prepareSample(_ mono: [Float], level: Int, sampleRate: Double = Spec.sampleRate) -> [Float] {
        var x = Array(mono.prefix(Int(1.5 * sampleRate)))
        // skip leading silence so the click lands on the beat
        if let first = x.firstIndex(where: { abs($0) > 0.01 }) { x.removeFirst(max(0, first - Int(0.0005 * sampleRate))) }
        let peak = x.map { abs($0) }.max() ?? 0
        guard peak > 1e-6 else { return samples(.classic, level: level, sampleRate: sampleRate) }
        let gain = Float(level == 0 ? 1.0 : (level == 1 ? 0.72 : 0.42)) * 0.9 / peak
        let tail = min(x.count, Int(0.005 * sampleRate))
        for i in 0..<x.count {
            var v = x[i] * gain
            if i >= x.count - tail { v *= Float(x.count - i) / Float(tail) }
            x[i] = v
        }
        return x
    }
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) * 2 - 1 }
}
