import Foundation
import DrumlessCore

// Self-checking tests for DrumlessCore. Usage: CoreTests [fixtures-dir]
// Fixtures are produced by the Python reference (work/make_fixtures.py).

var failures = 0
func check(_ ok: Bool, _ msg: @autoclosure () -> String) {
    print((ok ? "  PASS  " : "  FAIL  ") + msg())
    if !ok { failures += 1 }
}

func readFloats(_ path: String) -> [Float]? {
    guard let d = FileManager.default.contents(atPath: path) else { return nil }
    return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}

final class ZeroPredictor: DrumMaskPredictor {
    func predictDrumMask(magnitudes: UnsafePointer<Float>, mask: UnsafeMutablePointer<Float>) throws {
        mask.update(repeating: 0, count: 2 * Spec.modelFrames * Spec.modelBins)
    }
}

final class ReplayPredictor: DrumMaskPredictor {
    let data: [Float]
    var index = 0
    init(_ d: [Float]) { data = d }
    func predictDrumMask(magnitudes: UnsafePointer<Float>, mask: UnsafeMutablePointer<Float>) throws {
        let sz = 2 * Spec.modelFrames * Spec.modelBins
        let w = index % (data.count / sz)
        data.withUnsafeBufferPointer { mask.update(from: $0.baseAddress! + w * sz, count: sz) }
        index += 1
    }
}

// ---------------------------------------------------------------- FFT
print("FFT")
do {
    var rng = SystemRandomNumberGenerator()
    for n in [64, 4096] {
        let fft = RealFFT(n: n)
        var x = (0..<n).map { _ in Float.random(in: -1...1, using: &rng) }
        var re = [Float](repeating: 0, count: n / 2 + 1), im = re
        x.withUnsafeBufferPointer { xp in re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
            fft.forward(xp.baseAddress!, re: r.baseAddress!, im: i.baseAddress!) } } }
        // naive DFT for a few bins
        var maxErr: Double = 0
        for k in [0, 1, 5, n / 4, n / 2] {
            var sr = 0.0, si = 0.0
            for t in 0..<n { let a = -2 * Double.pi * Double(k * t) / Double(n); sr += Double(x[t]) * cos(a); si += Double(x[t]) * sin(a) }
            maxErr = max(maxErr, abs(sr - Double(re[k])), abs(si - Double(im[k])))
        }
        check(maxErr < 1e-3 * Double(n).squareRoot(), "forward DFT n=\(n) max err \(maxErr)")
        var y = [Float](repeating: 0, count: n)
        re.withUnsafeBufferPointer { r in im.withUnsafeBufferPointer { i in y.withUnsafeMutableBufferPointer { yp in
            fft.inverse(re: r.baseAddress!, im: i.baseAddress!, yp.baseAddress!) } } }
        let rt = zip(x, y).map { abs($0 - $1) }.max() ?? 1
        check(rt < 1e-5, "round trip n=\(n) max err \(rt)")
        x[0] = 0
    }
}

// ---------------------------------------------------------------- separator perfect reconstruction
print("Separator")
do {
    let n = 100_000
    var l = [Float](repeating: 0, count: n), r = l
    for i in 0..<n { l[i] = Float(sin(Double(i) * 0.01) * 0.5); r[i] = Float.random(in: -0.3...0.3) }
    let mix = PCMStereo(left: l, right: r)
    let sep = OfflineSeparator(predictor: ZeroPredictor())
    let out = try sep.separate(mix)
    var err: Float = 0
    for i in 0..<n { err = max(err, abs(out.drumless.left[i] - l[i]), abs(out.drumless.right[i] - r[i])) }
    check(err < 2e-5, "zero mask reproduces the mix (max err \(err))")
} catch { check(false, "separator threw \(error)") }

// ---------------------------------------------------------------- streaming separator == offline (pointwise mask)
final class PointwisePredictor: DrumMaskPredictor {
    func predictDrumMask(magnitudes: UnsafePointer<Float>, mask: UnsafeMutablePointer<Float>) throws {
        let n = 2 * Spec.modelFrames * Spec.modelBins
        for i in 0..<n { let m = magnitudes[i]; mask[i] = m / (m + 3) }
    }
}
print("Streaming separator")
do {
    let n = 44_100 * 12 + 777
    var l = [Float](repeating: 0, count: n), r = l
    var rng = SystemRandomNumberGenerator()
    for i in 0..<n { l[i] = Float(sin(Double(i) * 0.031) * 0.4) + Float.random(in: -0.1...0.1, using: &rng); r[i] = Float(sin(Double(i) * 0.017) * 0.3) }
    let mix = PCMStereo(left: l, right: r)
    let off = try OfflineSeparator(predictor: PointwisePredictor()).separate(mix).drumless
    let ss = StreamingSeparator(predictor: PointwisePredictor())
    var gotL: [Float] = [], gotR: [Float] = [], drL: [Float] = []
    var contiguous = true
    var maxLatency = 0
    var pos = 0
    while pos < n {
        let len = min(n - pos, Int.random(in: 100...3000, using: &rng))
        try l.withUnsafeBufferPointer { lb in try r.withUnsafeBufferPointer { rb in
            try ss.push(left: lb.baseAddress! + pos, right: rb.baseAddress! + pos, count: len) { ch in
                if ch.start != gotL.count { contiguous = false }
                gotL += ch.drumlessL; gotR += ch.drumlessR; drL += ch.drumsL
                maxLatency = max(maxLatency, pos + len - ch.start)
            } } }
        pos += len
    }
    check(contiguous, "chunks are contiguous")
    check(maxLatency <= ss.maxLatencySamples + 3000, "latency \(maxLatency) <= bound \(ss.maxLatencySamples) (+push size)")
    let m = min(gotL.count, n)
    var e: Float = 0, eDr: Float = 0
    for i in 0..<m {
        e = max(e, abs(gotL[i] - off.left[i]), abs(gotR[i] - off.right[i]))
        eDr = max(eDr, abs((drL[i] + gotL[i]) - l[i]))
    }
    check(m > n - ss.maxLatencySamples - 5000 && e < 1e-4, "streaming == offline for \(m) samples (max diff \(e))")
    check(eDr < 1e-5, "drums + drumless == mix (max diff \(eDr))")
} catch { check(false, "streaming threw \(error)") }

// ---------------------------------------------------------------- Rust live engine
print("Rust live engine (\(LiveEngine.version))")
do {
    let n = 44_100 * 10 + 1234
    var l = [Float](repeating: 0, count: n), r = l
    var rng = SystemRandomNumberGenerator()
    for i in 0..<n { l[i] = Float(sin(Double(i) * 0.029) * 0.4) + Float.random(in: -0.15...0.15, using: &rng); r[i] = Float(sin(Double(i) * 0.013) * 0.3) + Float.random(in: -0.05...0.05, using: &rng) }
    struct Run { var dl: [Float] = []; var dr: [Float] = []; var mix: [[Float]] = []; var sep: [[Float]] = []; var maxLag = 0 }
    func runRust(_ layout: LiveEngine.Layout, chunk: ClosedRange<Int>) throws -> Run {
        var run = Run()
        let eng = LiveEngine(predictor: PointwisePredictor(), layout: layout)
        eng.onMixBands = { f, b in if f == run.mix.count { run.mix.append(Array(UnsafeBufferPointer(start: b, count: 48))) } }
        eng.onSeparatedFrame = { f, d, c in if f == run.sep.count { run.sep.append(Array(UnsafeBufferPointer(start: d, count: 48)) + Array(UnsafeBufferPointer(start: c, count: 12))) } }
        var pos = 0
        let emit: LiveEngine.Emit = { a, _, c, _, k in run.dl += UnsafeBufferPointer(start: a, count: k); run.dr += UnsafeBufferPointer(start: c, count: k) }
        while pos < n {
            let len = min(n - pos, Int.random(in: chunk, using: &rng))
            try l.withUnsafeBufferPointer { lb in try r.withUnsafeBufferPointer { rb in
                try eng.push(left: lb.baseAddress! + pos, right: rb.baseAddress! + pos, count: len, emit: emit)
            } }
            pos += len
            run.maxLag = max(run.maxLag, pos - run.dl.count)
        }
        try eng.finish(endSample: n, emit: emit)
        check(eng.maskCountErrors == 0, "layout \(layout.center)/\(layout.lookahead)/\(layout.average): every frame averaged over exactly \(layout.average) prediction(s)")
        return run
    }
    // 1) legacy layout == the Swift streaming separator (audio and features)
    let legacy = try runRust(.legacy, chunk: 100...3000)
    let ss = StreamingSeparator(predictor: PointwisePredictor())
    var sw = Run()
    ss.onMixBands = { f, b in if f == sw.mix.count { sw.mix.append(Array(UnsafeBufferPointer(start: b, count: 48))) } }
    ss.onSeparatedFrame = { f, d, c in if f == sw.sep.count { sw.sep.append(Array(UnsafeBufferPointer(start: d, count: 48)) + Array(UnsafeBufferPointer(start: c, count: 12))) } }
    try l.withUnsafeBufferPointer { lb in try r.withUnsafeBufferPointer { rb in
        var pos = 0
        while pos < n {
            let len = min(n - pos, 2000)
            try ss.push(left: lb.baseAddress! + pos, right: rb.baseAddress! + pos, count: len) { ch in sw.dl += ch.drumlessL; sw.dr += ch.drumsL }
            pos += len
        }
        try ss.finish(endSample: n) { ch in sw.dl += ch.drumlessL; sw.dr += ch.drumsL }
    } }
    let m1 = min(legacy.dl.count, sw.dl.count)
    var dA: Float = 0
    for i in 0..<m1 { dA = max(dA, abs(legacy.dl[i] - sw.dl[i]), abs(legacy.dr[i] - sw.dr[i])) }
    let fm = min(legacy.mix.count, sw.mix.count), fs = min(legacy.sep.count, sw.sep.count)
    var dM: Float = 0, dS: Float = 0
    for i in 0..<fm { for j in 0..<48 { dM = max(dM, abs(legacy.mix[i][j] - sw.mix[i][j])) } }
    for i in 0..<fs { for j in 0..<60 { dS = max(dS, abs(legacy.sep[i][j] - sw.sep[i][j])) } }
    check(legacy.dl.count == n && sw.dl.count == n && dA < 2e-5, "Rust engine == Swift StreamingSeparator: \(m1) samples, max diff \(dA)")
    check(fm > 400 && fs > 400 && dM < 1e-3 && dS < 1e-3, "beat features identical: \(fm) mix frames (max diff \(dM)), \(fs) separated frames (max diff \(dS))")
    // 2) low-latency layout == offline separation (a pointwise mask doesn't depend on the windows)
    let fast = try runRust(.lowLatency, chunk: 64...2048)
    let off = try OfflineSeparator(predictor: PointwisePredictor()).separate(PCMStereo(left: l, right: r)).drumless
    var dO: Float = 0
    for i in 0..<min(n, fast.dl.count) { dO = max(dO, abs(fast.dl[i] - off.left[i])) }
    check(fast.dl.count == n && dO < 1e-4, "low-latency engine == offline separation, played to the last sample (max diff \(dO))")
    let lagS = Double(fast.maxLag) / Spec.sampleRate
    check(lagS < 1.1, "low-latency engine delay \(String(format: "%.2f", lagS)) s worst case (was 4.5 s + safety before)")
    // 3) real-time playback from 48 kHz capture in 2048-frame blocks: how long after the first audio
    //    arrives must playback wait so it never runs dry? (the app waits 4 hops + 1.5 × inference + 30 ms)
    for layout in [LiveEngine.Layout.lowLatency, .relaxed, .slowModel] {
        let rate = 48_000.0
        let secs = 30.0
        let m = Int(secs * rate)
        var il = [Float](repeating: 0, count: m), ir = il
        for i in 0..<m { il[i] = Float(sin(Double(i) * 0.05) * 0.3); ir[i] = il[i] }
        let eng = LiveEngine(predictor: PointwisePredictor(), inputRate: rate, layout: layout)
        var chunks: [(wall: Double, end: Int)] = []
        var produced = 0
        var pos = 0
        while pos < m {
            let k = min(2048, m - pos)
            try il.withUnsafeBufferPointer { a in try ir.withUnsafeBufferPointer { b in
                try eng.push(left: a.baseAddress! + pos, right: b.baseAddress! + pos, count: k) { _, _, _, _, c in produced += c }
            } }
            pos += k
            if chunks.last?.end != produced && produced > 0 { chunks.append((Double(pos) / rate, produced)) }
        }
        let t0 = chunks[0].wall
        var need = 0.0
        for j in 1..<chunks.count { need = max(need, chunks[j].wall - t0 - Double(chunks[j - 1].end) / Spec.sampleRate) }
        let appWait = Double(4 * Spec.hop) / Spec.sampleRate + 0.03
        let firstHeard = t0 + max(need, appWait)
        check(need <= appWait + 1e-9,
              "layout \(layout.center)/\(layout.lookahead)/\(layout.average): first audio after \(String(format: "%.2f", t0)) s, needs \(String(format: "%.0f", need * 1000)) ms more buffering (app waits \(String(format: "%.0f", appWait * 1000)) ms + inference margin) → song heard \(String(format: "%.2f", firstHeard)) s behind Music")
    }
    // 3) 48 kHz capture through the Rust resampler
    let eng48 = LiveEngine(predictor: ZeroPredictor(), inputRate: 48_000)
    let n48 = 48_000 * 4
    let s48 = (0..<n48).map { Float(sin(2 * Double.pi * 440 * Double($0) / 48_000) * 0.5) }
    var out48: [Float] = []
    try s48.withUnsafeBufferPointer { b in
        var pos = 0
        while pos < n48 { let len = min(n48 - pos, 512); try eng48.push(left: b.baseAddress! + pos, right: b.baseAddress! + pos, count: len) { a, _, _, _, k in out48 += UnsafeBufferPointer(start: a, count: k) }; pos += len }
    }
    let mid = out48[20_000..<min(out48.count, 120_000)]
    let rms = (mid.reduce(0.0) { $0 + Double($1 * $1) } / Double(mid.count)).squareRoot()
    check(abs(rms - 0.5 / 2.0.squareRoot()) < 0.01 && (eng48.firstAudibleSample ?? 99) <= 2, "48 kHz capture resampled to 44.1 kHz (rms \(String(format: "%.3f", rms)))")
} catch { check(false, "Rust engine threw \(error)") }

// ---------------------------------------------------------------- resampler
print("Resampler")
do {
    let rs = StreamingResampler(inputRate: 48_000, outputRate: 44_100)
    let n = 48_000 * 2
    var outL: [Float] = []
    var x = [Float](repeating: 0, count: n), hf = x
    for i in 0..<n { x[i] = Float(sin(2 * Double.pi * 1000 * Double(i) / 48_000)); hf[i] = Float(sin(2 * Double.pi * 23_000 * Double(i) / 48_000)) }
    var p = 0
    while p < n {
        let len = min(n - p, 997)
        x.withUnsafeBufferPointer { xb in hf.withUnsafeBufferPointer { hb in
            let o = rs.process([xb.baseAddress! + p, hb.baseAddress! + p], count: len)
            outL += o[0]
        } }
        p += len
    }
    let expected = Int(Double(n) * 44_100 / 48_000)
    check(abs(outL.count - expected) < 40, "output length \(outL.count) ≈ \(expected)")
    // amplitude & frequency of the 1 kHz tone (skip edges)
    let seg = Array(outL[2000..<(outL.count - 2000)])
    let rms = (seg.map { Double($0 * $0) }.reduce(0, +) / Double(seg.count)).squareRoot()
    check(abs(rms - 0.7071) < 0.005, "1 kHz tone RMS \(rms)")
    var zc = 0
    for i in 1..<seg.count where (seg[i - 1] < 0) != (seg[i] < 0) { zc += 1 }
    let freq = Double(zc) / 2 / (Double(seg.count) / 44_100)
    check(abs(freq - 1000) < 2, "1 kHz tone frequency \(freq)")
    // 23 kHz (above the 22.05 kHz output Nyquist) must be suppressed
    let rs2 = StreamingResampler(inputRate: 48_000, outputRate: 44_100, channels: 1)
    var o2: [Float] = []
    hf.withUnsafeBufferPointer { hb in o2 = rs2.process([hb.baseAddress!], count: n)[0] }
    let r2 = (o2[2000..<(o2.count - 2000)].map { Double($0 * $0) }.reduce(0, +) / Double(o2.count - 4000)).squareRoot()
    check(r2 < 0.01, "23 kHz alias suppressed (rms \(r2))")
}

// ---------------------------------------------------------------- SPSC ring
print("SPSC ring")
do {
    let ring = SPSCRing(channels: 2, minimumCapacity: 1000)
    var a = (0..<700).map { Float($0) }, b = a.map { -$0 }
    var outA = [Float](repeating: 0, count: 700), outB = outA
    var ok = true
    for round in 0..<20 {
        let w = a.withUnsafeBufferPointer { ab in b.withUnsafeBufferPointer { bb in ring.write([ab.baseAddress!, bb.baseAddress!], count: 700) } }
        let rd = outA.withUnsafeMutableBufferPointer { oa in outB.withUnsafeMutableBufferPointer { ob in ring.read(into: [oa.baseAddress!, ob.baseAddress!], count: 700) } }
        if w != 700 || rd != 700 || outA != a || outB != b { ok = false; print("    round \(round) w \(w) r \(rd)") }
        a = a.map { $0 + 700 }; b = a.map { -$0 }
    }
    check(ok && ring.totalRead == 14000, "wrap-around integrity (read counter \(ring.totalRead))")
    let full = a.withUnsafeBufferPointer { ab in b.withUnsafeBufferPointer { bb in ring.write([ab.baseAddress!, bb.baseAddress!], count: 700) } }
    let full2 = a.withUnsafeBufferPointer { ab in b.withUnsafeBufferPointer { bb in ring.write([ab.baseAddress!, bb.baseAddress!], count: 700) } }
    check(full == 700 && full2 == ring.capacity - 700, "never overwrites unread data (\(full2) of 700 accepted)")
}

// ---------------------------------------------------------------- metronome schedule
print("Metronome")
do {
    let beats = (0..<40).map { 0.6 + Double($0) * 0.5 }
    let a = BeatAnalysis(bpm: 120, acfBPM: 120, beats: beats, gridOrigin: 0.6, gridPeriod: 0.5, downbeatIndex: 2, beatsPerBar: 4, confidence: 1)
    var s = MetronomeSettings()
    let sch = MetronomeBuilder.schedule(a, s, duration: 22)
    let accents = zip(sch.times, sch.levels).filter { $0.1 == 0 }.map { $0.0 }
    check(abs(sch.times.first! - 0.1) < 1e-9 && sch.times.last! <= 22 + 1e-9, "follow mode extrapolates to 0…duration (first \(sch.times.first!))")
    check(accents.contains { abs($0 - 1.6) < 1e-9 } && accents.contains { abs($0 - 3.6) < 1e-9 }, "accent on analysed downbeat (beat 2 = 1.6 s)")
    s.subdivision = 4
    let sub = MetronomeBuilder.schedule(a, s, duration: 22)
    check(sub.count == sch.count * 4, "16ths: \(sub.count) events")
    s.subdivision = 1; s.mode = .steady; s.manualBPM = 100
    let st = MetronomeBuilder.schedule(a, s, duration: 22)
    let d = zip(st.times.dropFirst(), st.times).map { $0 - $1 }
    check(d.allSatisfy { abs($0 - 0.6) < 1e-9 }, "steady 100 BPM grid")
    check(zip(st.times, st.levels).contains { abs($0.0 - 1.6) < 1e-9 && $0.1 == 0 }, "steady grid anchored on the downbeat")
    s = MetronomeSettings(); s.tempoMultiplier = 2
    let dbl = MetronomeBuilder.schedule(a, s, duration: 22)
    check(abs((dbl.times[1] - dbl.times[0]) - 0.25) < 1e-9, "double-time")
    s.tempoMultiplier = 0.5; s.offsetMs = 20
    let half = MetronomeBuilder.schedule(a, s, duration: 22)
    check(abs((half.times[1] - half.times[0]) - 1.0) < 1e-9 && half.times.contains { abs($0 - 1.62) < 1e-9 }, "half-time keeps bar line + offset")
    for snd in ClickSound.allCases { for lv in 0..<3 {
        let c = ClickSynth.samples(snd, level: lv)
        check(!c.isEmpty && c.allSatisfy { $0.isFinite && abs($0) <= 1 }, "click \(snd.rawValue) level \(lv) (\(c.count) samples)")
    } }
    var tap = TapTempo()
    var bpm: Double? = nil
    for i in 0..<6 { bpm = tap.tap(at: Double(i) * 0.4) }
    check(abs((bpm ?? 0) - 150) < 1e-6, "tap tempo 150")
}

// ---------------------------------------------------------------- stem cache file
print("Stem file")
do {
    let s = PCMStereo(count: 5000)
    for i in 0..<5000 { s.left[i] = Float(sin(Double(i) * 0.01)) * 0.8; s.right[i] = -s.left[i] * 0.5 }
    let back = StemFile.decode(StemFile.encode(s))!
    var e: Float = 0
    for i in 0..<5000 { e = max(e, abs(back.left[i] - s.left[i]), abs(back.right[i] - s.right[i])) }
    check(back.count == 5000 && e < 1e-4, "int16 round trip (max err \(e))")
    let w = WAVWriter.data(left: s.left, right: s.right, count: 5000)
    check(w.count == 44 + 5000 * 4, "WAV size")
}

// ---------------------------------------------------------------- live beat tracking (synthetic grooves)
/// Rock groove (kick 1&3, snare 2&4, 8th hats, crash every 4 bars) over a sustained chord pad.
func synthGroove(bpm: Double, seconds: Double, firstBeat: Double = 0.5) -> (l: [Float], r: [Float]) {
    let sr = 44_100.0
    let n = Int(seconds * sr)
    var l = [Float](repeating: 0, count: n), r = l
    var seed: UInt64 = 0x1234_5678
    func noise() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(Int64(bitPattern: seed >> 11) % 2_000_001) / 1_000_000 - 1 }
    func add(_ start: Double, _ dur: Double, gain: Double, pan: Double, _ f: (Double) -> Double) {
        let a = Int(start * sr), m = Int(dur * sr)
        for i in 0..<m where a + i < n && a + i >= 0 {
            let v = f(Double(i) / sr) * gain
            l[a + i] += Float(v * (1 - pan)); r[a + i] += Float(v * pan)
        }
    }
    let beat = 60 / bpm
    var k = 0
    var t = firstBeat
    while t < seconds {
        let b = k % 4
        if b == 0 || b == 2 {
            var ph = 0.0
            add(t, 0.5, gain: 0.9, pan: 0.5) { x in ph += 2 * Double.pi * (45 + 90 * exp(-x * 25)) / sr; return sin(ph) * exp(-x * 7) }
        }
        if b == 1 || b == 3 { add(t, 0.4, gain: 0.5, pan: 0.55) { x in (0.5 * sin(2 * Double.pi * 190 * x) * exp(-x * 20) + noise() * exp(-x * 14)) } }
        var p1 = 0.0, p2 = 0.0
        for off in [0.0, beat / 2] {
            add(t + off, 0.08, gain: off == 0 ? 0.12 : 0.07, pan: 0.35) { x in let z = noise(); let hp = z - 2 * p1 + p2; p2 = p1; p1 = z; return hp * exp(-x * 60) }
        }
        if k % 16 == 0 { add(t, 2.0, gain: 0.12, pan: 0.7) { x in noise() * exp(-x * 1.5) } }
        k += 1
        t += beat
    }
    // chord pad changing every bar
    let roots = [220.0, 174.6, 196.0, 164.8]
    for i in 0..<n {
        let x = Double(i) / sr
        let bar = Int(max(0, x - firstBeat) / (4 * beat)) % 4
        let f = roots[bar]
        let v = 0.05 * (sin(2 * .pi * f * x) + sin(2 * .pi * f * 1.26 * x) + sin(2 * .pi * f * 1.5 * x))
        l[i] += Float(v); r[i] += Float(v)
    }
    return (l, r)
}

print("Live beat tracker (synthetic grooves through the Rust engine)")
for bpmTrue in [120.0, 97.0, 140.0] {
    let (l, r) = synthGroove(bpm: bpmTrue, seconds: 40)
    let n = l.count
    let tracker = LiveBeatTracker()
    let eng = LiveEngine(predictor: PointwisePredictor())
    eng.onMixBands = { f, b in tracker.addMixBands(frame: f, b) }
    eng.onSeparatedFrame = { f, d, c in tracker.addSeparated(frame: f, drumBands: d, chroma: c) }
    var pos = 0
    var played = 0
    var firstClickAt: Double? = nil, finalAt: Double? = nil
    var finalBPMs = Set<Double>()
    while pos < n {
        let len = min(n - pos, 2205)
        try! l.withUnsafeBufferPointer { lb in try r.withUnsafeBufferPointer { rb in
            try eng.push(left: lb.baseAddress! + pos, right: rb.baseAddress! + pos, count: len) { _, _, _, _, k in played += k }
        } }
        pos += len
        if let s = eng.firstAudibleSample { tracker.setSongStart(Double(s) / Spec.sampleRate) }
        tracker.playbackSeconds = max(0, Double(played) / Spec.sampleRate - 0.2)
        tracker.update()
        if firstClickAt == nil && tracker.isLocked { firstClickAt = Double(pos) / 44_100 }
        if tracker.isFinal { if finalAt == nil { finalAt = Double(pos) / 44_100 }; finalBPMs.insert(tracker.bpm ?? 0) }
    }
    let truth = (0..<200).map { 0.5 + Double($0) * 60 / bpmTrue }
    let errs = tracker.beatTimes.map { t in truth.map { abs($0 - t) }.min()! }
    guard !errs.isEmpty else { check(false, "live tracker found no beats at \(bpmTrue) BPM"); continue }
    let medErr = errs.sorted()[errs.count / 2]
    check(finalBPMs.count == 1 && abs((finalBPMs.first ?? 0) - bpmTrue) < 1e-6,
          "live tempo \(String(format: "%.3f", tracker.bpm ?? 0)) (true \(bpmTrue)): click after \(String(format: "%.1f", firstClickAt ?? -1)) s, final after \(String(format: "%.1f", finalAt ?? -1)) s, never changed")
    check(medErr < 0.02, "live beats on time: median err \(String(format: "%.1f", medErr * 1000)) ms, \(tracker.beatTimes.count) beats")
    let sch = tracker.schedule(MetronomeSettings())
    let bt = sch.beatTimes.filter { $0 > (finalAt ?? 99) + 6 }
    let biv = zip(bt.dropFirst(), bt).map { $0 - $1 }
    let gErr = sch.beatTimes.filter { $0 > 3 && $0 < 38 }.map { t in truth.map { abs($0 - t) }.min()! }
    check(!biv.isEmpty && biv.allSatisfy { abs($0 - 60 / bpmTrue) < 1e-9 } && (gErr.max() ?? 1) < 0.02,
          "click grid even once final and on the beat (max err \(String(format: "%.1f", (gErr.max() ?? 1) * 1000)) ms)")
    // offline analysis of the same groove
    let mix = PCMStereo(left: l, right: r)
    let out = try! OfflineSeparator(predictor: PointwisePredictor()).separate(mix)
    let a = RhythmAnalyzer.analyze(out.features)
    let offErr = a.beats.map { t in truth.map { abs($0 - t) }.min()! }.sorted()
    check(abs(a.bpm - bpmTrue) < 0.1 && offErr[offErr.count / 2] < 0.015, "offline tempo \(String(format: "%.2f", a.bpm)), median beat err \(String(format: "%.1f", offErr[offErr.count / 2] * 1000)) ms")
    let downTimes = a.beats.enumerated().filter { (($0.offset - a.downbeatIndex) % 4 + 4) % 4 == 0 }.map { $0.element }
    let barTruth = (0..<60).map { 0.5 + Double($0) * 4 * 60 / bpmTrue }
    let downOK = downTimes.filter { t in barTruth.contains { abs($0 - t) < 0.05 } }.count
    check(downOK * 10 >= downTimes.count * 8, "downbeat found (\(downOK)/\(downTimes.count) bar lines on beat 1)")
}

// ---------------------------------------------------------------- live click grid (DJ-style lock)
struct TestRNG {
    var s: UInt64
    mutating func next() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) }
    mutating func gauss() -> Double { let u = max(1e-12, next()), v = next(); return (-2 * log(u)).squareRoot() * cos(2 * .pi * v) }
}

struct GridRun {
    var heads: [Double] = []
    var grids: [[Double]] = []
    var frozen: [Int] = []
    var periods: [Double] = []
    var states: [SongGridLock.State] = []
    var provisionalAt: Double? = nil
    var finalAt: Double? = nil
    var lock = SongGridLock()
    let lag: Double
}

/// Mirrors LiveBeatTracker's use of SongGridLock: analysis every 0.5 s (2 s once final) of all beats
/// up to head − 0.4 s; playback runs `lag` seconds behind the capture head.
func simulateGrid(truth: [Double], duration: Double, jitter: Double, offbeatRate: Double, silent: [ClosedRange<Double>] = [],
                  follow: Bool = true, seed: UInt64 = 7, prior: Double? = nil, cache: (period: Double, first: Double)? = nil,
                  lag: Double = 1.2, transform: ((Double) -> [Double])? = nil) -> GridRun {
    var rng = TestRNG(s: seed)
    var detected: [Double] = []
    for (i, t) in truth.enumerated() where t < duration {
        if silent.contains(where: { $0.contains(t) }) { continue }
        var x = t + jitter * rng.gauss()
        if rng.next() < offbeatRate, i + 1 < truth.count { x = t + 0.5 * (truth[i + 1] - t) }
        if let f = transform { detected.append(contentsOf: f(x)) } else { detected.append(x) }
    }
    detected.sort()
    var run = GridRun(lag: lag)
    run.lock.priorBPM = prior
    var head = cache == nil ? 2.0 : lag
    var lastAnalysis = -10.0
    if let c = cache { run.lock.startFromCache(period: c.period, firstBeat: c.first, songStart: 0, head: head, freezeBefore: head - lag + 0.6) }
    while head <= duration {
        let freeze = head - lag + 0.6
        let interval = run.lock.state == .final && !run.lock.wantsFrequentAnalysis ? 2.0 : 0.5
        if head - lastAnalysis >= interval - 1e-9 {
            lastAnalysis = head
            run.lock.update(beats: detected.filter { $0 <= head - 0.4 }, head: head, freezeBefore: freeze, follow: follow)
        } else {
            run.lock.tick(head: head, freezeBefore: freeze)
        }
        if run.lock.state != .listening && run.provisionalAt == nil { run.provisionalAt = head }
        if run.lock.state == .final && run.finalAt == nil { run.finalAt = head }
        run.heads.append(head); run.grids.append(run.lock.grid); run.frozen.append(run.lock.frozenCount)
        run.periods.append(run.lock.period); run.states.append(run.lock.state)
        head += 0.25
    }
    return run
}

/// Beats close to playback never change between updates.
func frozenNeverMoves(_ r: GridRun) -> Bool {
    for n in 1..<max(1, r.grids.count) {
        let f = r.frozen[n - 1]
        if f == 0 { continue }
        if r.grids[n].count < f || Array(r.grids[n][0..<f]) != Array(r.grids[n - 1][0..<f]) { return false }
    }
    return true
}

/// The clicks a listener hears: each beat as it was when playback reached it.
func heardClicks(_ r: GridRun) -> [Double] {
    var out: [Double] = []
    for n in 0..<r.grids.count {
        let a = r.heads[n] - r.lag, b = a + 0.25
        for t in r.grids[n] where t >= a && t < b { out.append(t) }
    }
    return out
}

func nearestErr(_ t: Double, _ truth: [Double]) -> Double {
    var lo = 0, hi = truth.count
    while lo < hi { let m = (lo + hi) / 2; if truth[m] < t { lo = m + 1 } else { hi = m } }
    var e = Double.infinity
    if lo < truth.count { e = min(e, abs(truth[lo] - t)) }
    if lo > 0 { e = min(e, abs(truth[lo - 1] - t)) }
    return e
}

print("Online tempo lookup (Deezer response parsing)")
do {
    check(DeezerTempo.normalizedTitle("Back In Black (2003 Remaster)") == "backinblack", "title normalization drops bracketed parts")
    check(DeezerTempo.normalizedTitle("Uptown Funk (feat. Bruno Mars)") == "uptownfunk", "title normalization drops feat. credits")
    check(DeezerTempo.normalizedTitle("Song 2 - 2012 Remaster") == "song2", "title normalization drops \" - \" suffixes")
    check(DeezerTempo.normalizedArtist("Mark Ronson & Bruno Mars") == "markronson", "first credited artist")
    let search = """
    {"data":[
      {"id":1,"title":"Back In Black (Live)","title_short":"Back In Black","duration":290,"artist":{"name":"AC/DC"}},
      {"id":2,"title":"Back In Black","title_short":"Back In Black","duration":255,"artist":{"name":"AC/DC"}},
      {"id":3,"title":"Back In Black","title_short":"Back In Black","duration":256,"artist":{"name":"Cover Band"}},
      {"id":4,"title":"Back In Black (Remastered)","title_short":"Back In Black","duration":254,"artist":{"name":"AC/DC"}}
    ],"total":4}
    """.data(using: .utf8)!
    let c = DeezerTempo.candidates(searchJSON: search, title: "Back In Black", artist: "AC/DC", duration: 255.3)
    check(c.map(\.id) == [2, 4], "matches title, artist and length, closest first (got \(c.map(\.id)))")
    check(DeezerTempo.bpm(trackJSON: #"{"id":2,"bpm":94.1}"#.data(using: .utf8)!) == 94.1, "reads the track's bpm")
    check(DeezerTempo.bpm(trackJSON: #"{"id":2,"bpm":0}"#.data(using: .utf8)!) == nil, "bpm 0 means unknown")
    check(DeezerTempo.bpm(trackJSON: #"{"error":{"type":"DataException"}}"#.data(using: .utf8)!) == nil, "error responses are ignored")
    let u = DeezerTempo.searchURL(title: "Back In Black (2003 Remaster)", artist: "AC/DC")!.absoluteString
    check(u.hasPrefix("https://api.deezer.com/search?q=") && u.contains("Back%20In%20Black%22") && !u.contains("Remaster"), "search URL: \(u)")
}

print("Tempo databases (ReccoBeats, GetSongBPM, consensus)")
do {
    let rbSearch = """
    {"content":[
      {"id":"aaaa-1","trackTitle":"Back In Black (Live)","artists":[{"id":"x","name":"AC/DC"}],"durationMs":290000,"isrc":"AUAP08000001","href":"https://open.spotify.com/track/1"},
      {"id":"bbbb-2","trackTitle":"Back In Black","artists":[{"id":"x","name":"AC/DC"}],"durationMs":255000,"isrc":"AUAP08000002","href":"https://open.spotify.com/track/2"},
      {"id":"cccc-3","trackTitle":"Back In Black","artists":[{"id":"y","name":"Tribute Band"}],"durationMs":255000}
    ],"page":0,"size":10,"totalElements":3,"totalPages":1}
    """.data(using: .utf8)!
    check(ReccoBeatsTempo.matchingIDs(json: rbSearch, title: "Back In Black", artist: "AC/DC", duration: 255.3) == ["bbbb-2"], "ReccoBeats: title, artist and length pick the studio track")
    check(ReccoBeatsTempo.tempo(featuresJSON: #"{"content":[{"id":"bbbb-2","tempo":94.12,"energy":0.7}]}"#.data(using: .utf8)!) == 94.12, "ReccoBeats tempo (number)")
    check(ReccoBeatsTempo.tempo(featuresJSON: #"{"content":[{"id":"bbbb-2","tempo":"120.0"}]}"#.data(using: .utf8)!) == 120, "ReccoBeats tempo (string)")
    check(ReccoBeatsTempo.tempo(featuresJSON: #"{"content":[]}"#.data(using: .utf8)!) == nil, "ReccoBeats without features")
    let u = ReccoBeatsTempo.featuresURL(ids: ["bbbb-2", "bad id&x=1"])!.absoluteString
    check(u == "https://api.reccobeats.com/v1/audio-features?ids=bbbb-2", "ReccoBeats ids are sanitised (\(u))")
    check(SongMatch.isISRC("USUM71703861") && !SongMatch.isISRC("US-UM7-17-03861"), "ISRC check")
    let gsb = #"{"search":[{"id":"abc","title":"Enter Sandman","tempo":"123","artist":{"name":"Metallica"}},{"id":"d","title":"Enter Sandman","tempo":"90","artist":{"name":"Someone Else"}}]}"#.data(using: .utf8)!
    check(GetSongBPMTempo.tempo(json: gsb, title: "Enter Sandman", artist: "Metallica") == 123, "GetSongBPM: matching artist only")
    check(GetSongBPMTempo.tempo(json: #"{"search":{"error":"no result"}}"#.data(using: .utf8)!, title: "x", artist: "y") == nil, "GetSongBPM: no result")
    let c1 = TempoConsensus.combine([("ReccoBeats", 127.98), ("Deezer", 128), ("GetSongBPM", 64)])!
    check(c1.confirmed && abs(c1.bpm - 127.98) < 1e-9 && c1.sources.count == 3, "consensus: half-time answer agrees, precise value kept (\(c1.bpm))")
    let c2 = TempoConsensus.combine([("ReccoBeats", 96.0), ("Deezer", 128.0)])!
    check(!c2.confirmed && c2.bpm == 96, "consensus: disagreeing sources aren't 'confirmed'; the first wins")
    let c3 = TempoConsensus.combine([("Music BPM field", 140), ("Deezer", 70.2), ("ReccoBeats", 70.1)])!
    check(c3.confirmed && abs(c3.bpm - 70.15) < 1e-9, "consensus: the level most sources report (\(c3.bpm))")
}

print("Tap tempo and steady grids keep counting")
do {
    var tap = TapTempo()
    var b: Double? = nil
    for t in [0.0, 0.5, 1.0, 1.5, 2.62, 2.5 + 0.5, 3.5] { b = tap.tap(at: t) }   // one late tap
    check(b.map { abs($0 - 120) < 1.5 } ?? false, "a late tap doesn't throw the tempo off (\(b.map { String(format: "%.2f", $0) } ?? "-"))")
    var tap2 = TapTempo()
    for t in [0.0, 0.5, 1.0, 1.5] { _ = tap2.tap(at: t) }
    let fast = [1.8, 2.1, 2.4, 2.7].compactMap { tap2.tap(at: $0) }.last
    check(fast.map { abs($0 - 200) < 1 } ?? false, "a clearly new tempo starts over (\(fast ?? 0))")
    // offline: a steady grid through the anchor keeps the anchor's place in the bar
    var a = BeatAnalysis(bpm: 120, acfBPM: 120, beats: (0..<200).map { 0.5 + Double($0) * 0.5 }, gridOrigin: 0.5, gridPeriod: 0.5,
                         downbeatIndex: 1, beatsPerBar: 4, confidence: 1)
    a.downbeatIndex = 1
    var s = MetronomeSettings()
    let (b0, d0) = MetronomeBuilder.beats(a, s, duration: 100)
    let anchor = MetronomeBuilder.anchor(after: 30.01, beats: b0, downbeat: d0, beatsPerBar: 4, shift: 0)!
    s.mode = .steady; s.manualBPM = 133.3
    let (b1, d1) = MetronomeBuilder.beats(a, s, duration: 100, steadyAnchor: anchor)
    let i1 = b1.firstIndex { abs($0 - anchor.time) < 1e-9 }
    check(i1 != nil && ((i1! - d1) % 4 + 4) % 4 == anchor.barPosition, "tapped tempo continues from the next beat at the same bar position (beat \(anchor.barPosition + 1))")
}

print("Live click: no accent until beat 1 is known; tapping keeps the count")
do {
    let tracker = LiveBeatTracker()
    let lock = tracker.lock
    // a steady 120 BPM song: feed clean beats straight to the lock through the tracker's grid
    var beats: [Double] = []
    var t = 0.31
    while t < 60 { beats.append(t); t += 0.5 }
    var heard: [(Double, UInt8)] = []
    var schedule = ClickSchedule.empty
    var s = MetronomeSettings()
    var played = 0.0
    var tapped = false
    for step in 1...240 {
        let head = Double(step) * 0.25
        tracker.playbackSeconds = max(0, head - 1.1)
        lock.update(beats: beats.filter { $0 < head - 0.4 }, head: head, freezeBefore: tracker.playbackSeconds + 0.6, follow: true)
        if head > 30 && !tapped { tapped = true; s.mode = .steady; s.manualBPM = 126 }    // the drummer taps a new tempo
        if head > 40 { s.manualBPM = 118 }                                                // and again
        let new = tracker.schedule(s)
        for (i, ct) in new.times.enumerated() where ct >= played && ct < tracker.playbackSeconds { heard.append((ct, new.levels[i])) }
        if !new.times.isEmpty { schedule = new }
        played = tracker.playbackSeconds
    }
    _ = schedule
    let accents = heard.filter { $0.1 == 0 }
    check(accents.isEmpty, "no accents while beat 1 is undecided (\(accents.count) heard)")
    let times = heard.filter { $0.1 <= 1 }.map(\.0)
    let iv = zip(times.dropFirst(), times).map { $0 - $1 }
    let odd = iv.filter { $0 < 0.4 || $0 > 0.56 }.count
    check(!times.isEmpty && odd == 0, "tapping 126 then 118 BPM: no doubled or skipped click (\(times.count) clicks, intervals \(String(format: "%.3f", iv.min() ?? 0))…\(String(format: "%.3f", iv.max() ?? 0)) s)")
}

print("FLAC decoder (Rust, from memory, parallel)")
do {
    let dir = URL(fileURLWithPath: CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "RustEngine/tests/flac")
    let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "flac" }
    if files.isEmpty { print("  (no FLAC fixtures found in \(dir.path); skipped)") }
    var exact = 0
    for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
        guard let data = try? Data(contentsOf: f), let ref = try? Data(contentsOf: f.deletingPathExtension().appendingPathExtension("s32")) else { continue }
        do {
            let inf = try FlacDecoder.info(data)
            let (pcm, rate) = try FlacDecoder.decode(data, threads: 4)
            let refs = ref.withUnsafeBytes { Array($0.bindMemory(to: Int32.self)) }
            let ch = inf.channels
            var worst: Float = 0
            for i in 0..<pcm.count {
                let rl = Float(refs[ch * i]) / 2_147_483_648, rr = Float(refs[ch == 1 ? i : ch * i + 1]) / 2_147_483_648
                worst = max(worst, abs(pcm.left[i] - rl), abs(pcm.right[i] - rr))
            }
            if worst < 1e-6 && rate == inf.sampleRate && refs.count == ch * pcm.count { exact += 1 } else { print("  \(f.lastPathComponent): max error \(worst)") }
        } catch { print("  \(f.lastPathComponent): \(error)") }
    }
    if !files.isEmpty { check(exact == files.count, "\(exact)/\(files.count) FLAC files decode bit-exactly (16/24-bit, 44.1 to 96 kHz, mono, all stereo modes, libFLAC and ffmpeg encoders)") }
    var junk = Data(repeating: 0xFF, count: 100_000); junk.replaceSubrange(0..<4, with: Array("fLaC".utf8))
    check((try? FlacDecoder.decode(junk)) == nil, "garbage after a FLAC marker is refused, not crashed on")
}

print("Live click grid (constant-tempo lock)")
do {
    // 1. a studio song at 128 BPM: locks, goes final at exactly 128, and never changes again
    let p = 60.0 / 128
    let truth = (0..<500).map { 0.37 + Double($0) * p }
    for seed in [7, 8, 9] as [UInt64] {
        let r = simulateGrid(truth: truth, duration: 180, jitter: 0.012, offbeatRate: 0.06, seed: seed)
        let finalPeriods = Set(zip(r.states, r.periods).filter { $0.0 == .final }.map { $0.1 })
        let heard = heardClicks(r)
        let afterFinal = heard.filter { $0 > (r.finalAt ?? 999) + 6 }
        let iv = zip(afterFinal.dropFirst(), afterFinal).map { $0 - $1 }
        let errs = heard.filter { $0 > (r.finalAt ?? 0) - r.lag }.map { nearestErr($0, truth) }
        let early = heard.filter { $0 <= (r.finalAt ?? 0) - r.lag }.map { nearestErr($0, truth) }
        check((r.provisionalAt ?? 99) <= 7 && (r.finalAt ?? 99) <= 25 && (early.max() ?? 0) < 0.025,
              "studio 128 (seed \(seed)): click starts after \(r.provisionalAt ?? -1) s of audio, final after \(r.finalAt ?? -1) s")
        check(finalPeriods.count == 1 && abs(60 / (finalPeriods.first ?? 1) - 128) < 1e-9,
              "studio 128: final tempo exactly \(String(format: "%.4f", 60 / (finalPeriods.first ?? 1))) BPM, unchanged for the rest of the song")
        check(!iv.isEmpty && iv.allSatisfy { abs($0 - p) < 1e-9 }, "studio 128: every click interval identical after the lock (\(iv.count) intervals)")
        check((errs.max() ?? 1) < 0.01 && frozenNeverMoves(r) && r.lock.relocks == 0 && r.lock.verified,
              "studio 128: on the beat once final (max err \(String(format: "%.1f", (errs.max() ?? 1) * 1000)) ms; \(String(format: "%.1f", (early.max() ?? 0) * 1000)) ms while locking), nothing audible moved, verified")
    }
}
do {
    // 2. a tempo between whole numbers (127.37 BPM) stays on the beat for three minutes
    let p = 60.0 / 127.37
    let truth = (0..<500).map { 0.2 + Double($0) * p }
    let r = simulateGrid(truth: truth, duration: 200, jitter: 0.01, offbeatRate: 0.05)
    let errs = heardClicks(r).filter { $0 > (r.finalAt ?? 999) }.map { nearestErr($0, truth) }
    check(abs((r.lock.bpm ?? 0) - 127.37) < 0.05 && (errs.max() ?? 1) < 0.02,
          "127.37 BPM song: locked at \(String(format: "%.3f", r.lock.bpm ?? 0)), max err over 3 min \(String(format: "%.1f", (errs.max() ?? 1) * 1000)) ms")
}
do {
    // 3. an 8 s break without beats: the click carries on unchanged
    let p = 0.6
    let truth = (0..<300).map { 0.5 + Double($0) * p }
    let r = simulateGrid(truth: truth, duration: 120, jitter: 0.01, offbeatRate: 0.05, silent: [50...58])
    let heard = heardClicks(r).filter { $0 > 30 }
    let iv = zip(heard.dropFirst(), heard).map { $0 - $1 }
    check(iv.allSatisfy { abs($0 - p) < 1e-9 } && (heard.map { nearestErr($0, truth) }.max() ?? 1) < 0.02, "break: click carries on through 8 s without beats, unchanged")
}
do {
    // 4. a live band drifting 118 -> 126 BPM: follow mode keeps up smoothly; steady mode doesn't move
    var truth: [Double] = []
    var t = 0.4
    while t < 140 { truth.append(t); t += 60 / (118 + 8 * min(1, t / 120)) }
    let r = simulateGrid(truth: truth, duration: 130, jitter: 0.01, offbeatRate: 0.05)
    let heard = heardClicks(r).filter { $0 > (r.provisionalAt ?? 0) + 2 }
    let iv = zip(heard.dropFirst(), heard).map { $0 - $1 }
    let jump = zip(iv.dropFirst(), iv).map { abs($0 - $1) }.max() ?? 1
    let errs = heard.map { nearestErr($0, truth) }
    check((errs.max() ?? 1) < 0.045 && jump < 0.005 && r.lock.relocks == 0,
          "drifting band: follows (max err \(String(format: "%.1f", (errs.max() ?? 1) * 1000)) ms, largest interval change \(String(format: "%.1f", jump * 1000)) ms)")
    let st = (0..<400).map { 0.3 + Double($0) * 0.5 }
    let s = simulateGrid(truth: st, duration: 150, jitter: 0.015, offbeatRate: 0.08, follow: false)
    let sh = heardClicks(s).filter { $0 > (s.finalAt ?? 999) + 6 }
    let siv = zip(sh.dropFirst(), sh).map { $0 - $1 }
    check(!siv.isEmpty && siv.allSatisfy { abs($0 - siv[0]) < 1e-9 }, "no-follow grid: perfectly even once final (\(siv.count) intervals)")
}
do {
    // 5. a real tempo change (120 -> 150 BPM at 50 s): one clean re-lock
    var truth: [Double] = []
    var t = 0.5
    while t < 120 { truth.append(t); t += t < 50 ? 0.5 : 0.4 }
    let r = simulateGrid(truth: truth, duration: 110, jitter: 0.01, offbeatRate: 0.03)
    let late = heardClicks(r).filter { $0 > 66 }.map { nearestErr($0, truth) }
    check(r.lock.relocks == 1 && abs((r.lock.bpm ?? 0) - 150) < 0.3 && (late.max() ?? 1) < 0.03 && frozenNeverMoves(r),
          "tempo change: \(r.lock.relocks) re-lock, now \(String(format: "%.2f", r.lock.bpm ?? 0)) BPM, on the new beat (max err \(String(format: "%.1f", (late.max() ?? 1) * 1000)) ms)")
}
do {
    // 6. busy double-time hi-hats for a section don't double the click
    let p = 0.5
    let truth = (0..<240).map { 0.5 + Double($0) * p }
    let r = simulateGrid(truth: truth, duration: 110, jitter: 0.008, offbeatRate: 0, transform: { x in (40...60).contains(x) ? [x, x + p / 2] : [x] })
    let heard = heardClicks(r).filter { $0 > 20 }
    let iv = zip(heard.dropFirst(), heard).map { $0 - $1 }
    check(abs((r.lock.bpm ?? 0) - 120) < 1e-6 && iv.allSatisfy { abs($0 - p) < 1e-9 }, "double-time section: click stays at 120 BPM, unchanged")
}
do {
    // 7. a known BPM (Deezer) locks the click within ~2 s of audio
    let p = 60.0 / 96
    let truth = (0..<200).map { 0.3 + Double($0) * p }
    let r = simulateGrid(truth: truth, duration: 60, jitter: 0.012, offbeatRate: 0.03, prior: 96)
    let errs = heardClicks(r).map { nearestErr($0, truth) }
    check((r.provisionalAt ?? 99) <= 3.25 && (errs.max() ?? 1) < 0.03,
          "known BPM: click starts after \(r.provisionalAt ?? -1) s of audio, on the beat (max err \(String(format: "%.1f", (errs.max() ?? 1) * 1000)) ms)")
    // half-time report (Deezer says 48) still locks at the song's 96
    let h = simulateGrid(truth: truth, duration: 40, jitter: 0.012, offbeatRate: 0.03, prior: 48)
    check(abs((h.lock.bpm ?? 0) - 96) < 0.2, "known BPM at half speed: locks at \(String(format: "%.2f", h.lock.bpm ?? 0)) BPM")
}
do {
    // 8. a cached grid: the click is there from the first beat, and never changes
    let p = 60.0 / 140
    let truth = (0..<300).map { 0.41 + Double($0) * p }
    let r = simulateGrid(truth: truth, duration: 90, jitter: 0.01, offbeatRate: 0.04, cache: (p, 0.41))
    let heard = heardClicks(r)
    let iv = zip(heard.dropFirst(), heard).map { $0 - $1 }
    let errs = heard.map { nearestErr($0, truth) }
    check((heard.first ?? 99) < 0.5 && iv.allSatisfy { abs($0 - p) < 1e-9 } && (errs.max() ?? 1) < 0.002 && r.lock.fromCache,
          "cached grid: first click at \(String(format: "%.2f", heard.first ?? -1)) s (song's first beat 0.41 s), \(heard.count) clicks, all exact")
    // a stale cache entry (wrong tempo) is noticed and replaced
    let w = simulateGrid(truth: truth, duration: 60, jitter: 0.01, offbeatRate: 0.04, cache: (60.0 / 133, 0.2))
    let late = heardClicks(w).filter { $0 > 35 }.map { nearestErr($0, truth) }
    check(!w.lock.fromCache && abs((w.lock.bpm ?? 0) - 140) < 0.3 && (late.max() ?? 1) < 0.025, "wrong cached grid: dropped, re-locked at \(String(format: "%.2f", w.lock.bpm ?? 0)) BPM")
}
do {
    // 9. DJ-style analysis on its own: whole-BPM snapping and its limits
    var rng = TestRNG(s: 5)
    let b = (0..<200).map { 1.0 + Double($0) * 0.5 + 0.01 * rng.gauss() }
    let e = ConstantGridAnalyzer.estimate(b)
    check(e != nil && e!.snapped && abs(e!.bpm - 120) < 1e-9 && e!.regionBeats >= 190, "constant grid: 120 BPM snapped from jittery beats (\(e?.regionBeats ?? 0) beats)")
    let r1 = ConstantGridAnalyzer.roundBPM(min: 127.9, center: 127.96, max: 128.02)
    let r2 = ConstantGridAnalyzer.roundBPM(min: 127.30, center: 127.37, max: 127.42)
    let r3 = ConstantGridAnalyzer.roundBPM(min: 127.36, center: 127.37, max: 127.38)
    check(r1.bpm == 128 && abs(r2.bpm - 382.0 / 3) < 1e-9 && !r3.snapped && r3.bpm == 127.37,
          "BPM rounding: whole BPM, then simple fractions, only inside the measurement window")
}

do {
    // 7. local songs: jittery tracked beats of a steady song become one straight grid
    let p = 60.0 / 112
    var rng = TestRNG(s: 3)
    let tracked = (0..<300).map { 0.25 + Double($0) * p + 0.012 * rng.gauss() }
    let (t0, gp) = BeatTracker.fitGrid(tracked)
    let a = BeatAnalysis(bpm: 60 / gp, acfBPM: 112, beats: tracked, gridOrigin: t0, gridPeriod: gp,
                         downbeatIndex: 2, beatsPerBar: 4, confidence: 0.9)
    let st = MetronomeBuilder.stabilizedBeats(a)
    let iv = zip(st.beats.dropFirst(), st.beats).map { $0 - $1 }
    check(st.locked && iv.allSatisfy { abs($0 - iv[0]) < 1e-9 } && abs(60 / iv[0] - 112) < 0.02, "local steady song: one locked grid at \(String(format: "%.3f", 60 / iv[0])) BPM")
    check(abs(st.beats[st.downbeat] - tracked[2]) < 0.05, "local steady song: downbeat kept")
    let sch = MetronomeBuilder.schedule(a, MetronomeSettings(), duration: 170)
    let bt = sch.beatTimes
    let siv = zip(bt.dropFirst(), bt).map { $0 - $1 }
    check(siv.allSatisfy { abs($0 - siv[0]) < 1e-6 }, "local steady song: follow-mode clicks evenly spaced start to end (\(bt.count))")
    // a song that speeds up: smooth curve, no jitter
    var t = 0.3
    var truth: [Double] = []
    while t < 150 { truth.append(t); t += 60 / (100 + 20 * t / 150) }
    let tr2 = truth.map { $0 + 0.012 * rng.gauss() }
    let (t2, p2) = BeatTracker.fitGrid(tr2)
    let a2 = BeatAnalysis(bpm: 60 / p2, acfBPM: 110, beats: tr2, gridOrigin: t2, gridPeriod: p2,
                          downbeatIndex: 0, beatsPerBar: 4, confidence: 0.8)
    let st2 = MetronomeBuilder.stabilizedBeats(a2)
    let e2 = zip(st2.beats, truth).map { abs($0 - $1) }.max() ?? 1
    let iv2 = zip(st2.beats.dropFirst(), st2.beats).map { $0 - $1 }
    let j2 = zip(iv2.dropFirst(), iv2).map { abs($0 - $1) }.max() ?? 1
    check(!st2.locked && e2 < 0.02, "local accelerating song: follows the tempo (max err \(String(format: "%.1f", e2 * 1000)) ms)")
    check(j2 < 0.006, "local accelerating song: smooth (largest interval change \(String(format: "%.1f", j2 * 1000)) ms)")
}
do {
    // 8. end of a live stream: the separator flushes exactly up to the end
    let n = 44_100 * 12 + 777
    var rng = TestRNG(s: 11)
    let l = (0..<n).map { _ in Float(rng.next() - 0.5) * 0.5 }
    let r = l.map { $0 * 0.8 }
    let ss = StreamingSeparator(predictor: ZeroPredictor())
    var outL = [Float](), total = 0, contiguous = true
    let sink: (StreamingSeparator.Chunk) -> Void = { c in
        if c.start != total { contiguous = false }
        outL.append(contentsOf: c.drumlessL); total += c.count
    }
    try! l.withUnsafeBufferPointer { lb in try r.withUnsafeBufferPointer { rb in
        var pos = 0
        while pos < n { let len = min(4410, n - pos); try ss.push(left: lb.baseAddress! + pos, right: rb.baseAddress! + pos, count: len, emit: sink); pos += len }
    } }
    let before = total
    try! ss.finish(endSample: n, emit: sink)
    check(before < n - 44_100 && total == n && contiguous, "stream end: \(n - before) held-back samples flushed, exactly \(total) emitted")
    let tailErr = (n - 44_100..<n).map { abs(outL[$0] - l[$0]) }.max() ?? 1
    check(tailErr < 1e-3, "stream end: last second reproduced (max err \(tailErr))")
}

// ---------------------------------------------------------------- fixtures
let dir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Tests/fixtures"
if let input = readFloats(dir + "/input.f32"),
   let wm = readFloats(dir + "/window_masks.f32"),
   let expDrumless = readFloats(dir + "/drumless.f32"),
   let expMix = readFloats(dir + "/mix_bands.f32"),
   let expDrum = readFloats(dir + "/drum_bands.f32"),
   let expChroma = readFloats(dir + "/chroma.f32"),
   let jd = FileManager.default.contents(atPath: dir + "/expected.json"),
   let exp = try? JSONSerialization.jsonObject(with: jd) as? [String: Any] {
    print("Fixture comparison (\(dir))")
    let n = input.count / 2
    var l = [Float](repeating: 0, count: n), r = l
    for i in 0..<n { l[i] = input[2 * i]; r[i] = input[2 * i + 1] }
    let mix = PCMStereo(left: l, right: r)
    let replay = ReplayPredictor(wm)
    let t0 = Date()
    let out = try! OfflineSeparator(predictor: replay).separate(mix)
    print("  separation took \(String(format: "%.2f", Date().timeIntervalSince(t0))) s (portable FFT, debug/release as built)")
    check(replay.index == exp["windows"] as! Int, "window count \(replay.index) == \(exp["windows"]!)")
    var maxd: Float = 0
    var sig = 0.0, noise = 0.0
    for i in 0..<n {
        for c in 0..<2 {
            let a = c == 0 ? out.drumless.left[i] : out.drumless.right[i]
            let b = expDrumless[2 * i + c]
            maxd = max(maxd, abs(a - b)); sig += Double(b * b); noise += Double((a - b) * (a - b))
        }
    }
    let snr = 10 * log10(sig / max(noise, 1e-30))
    check(snr > 80, "drumless matches reference: SNR \(String(format: "%.1f", snr)) dB, max diff \(maxd)")
    func cmp(_ a: [Float], _ b: [Float], _ name: String, tol: Float) {
        let d = zip(a, b).map { abs($0 - $1) }.max() ?? 1
        check(a.count == b.count && d < tol, "\(name): max diff \(d) (n=\(a.count) vs \(b.count))")
    }
    cmp(out.features.mixBands, expMix, "mix band energies", tol: 2e-3)
    cmp(out.features.drumBands, expDrum, "drum band energies", tol: 2e-3)
    cmp(out.features.chroma, expChroma, "chroma", tol: 2e-3)

    // Beat analysis with the *reference* features (isolates the tracker from float noise)
    var f = RhythmFeatures(frames: exp["frames"] as! Int)
    f.mixBands = expMix; f.drumBands = expDrum; f.chroma = expChroma
    let mixEnv = OnsetEnvelope.normalize(OnsetEnvelope.flux(bands: f.mixBands, frames: f.frames))
    let drumEnv = OnsetEnvelope.normalize(OnsetEnvelope.flux(bands: f.drumBands, frames: f.frames))
    let env = zip(mixEnv, drumEnv).map { $0 + $1 }
    let (bpm, lag) = BeatTracker.estimateTempo(env)
    check(abs(bpm - (exp["acf_bpm"] as! Double)) < 1e-6, "ACF tempo \(bpm) vs \(exp["acf_bpm"]!)")
    check(abs(lag - (exp["lag"] as! Double)) < 1e-6, "lag \(lag)")
    let (bf, _) = BeatTracker.track(env, period: lag)
    let expBF = exp["beat_frames"] as! [Int]
    check(bf == expBF, "beat frames identical (\(bf.count) beats)")
    let times = BeatTracker.refine(env, beats: bf).map { BeatTracker.frameToSeconds($0) }
    let expT = exp["beat_times"] as! [Double]
    let td = zip(times, expT).map { abs($0 - $1) }.max() ?? 1
    check(times.count == expT.count && td < 1e-6, "beat times match (max diff \(td) s)")
    let g = BeatTracker.fitGrid(times)
    check(abs(60 / g.period - (exp["grid_bpm"] as! Double)) < 1e-6, "grid tempo \(60 / g.period) vs \(exp["grid_bpm"]!)")
    let a = RhythmAnalyzer.analyze(out.features)
    print("  full analysis on Swift features: \(String(format: "%.2f", a.bpm)) BPM, \(a.beats.count) beats, downbeat idx \(a.downbeatIndex), confidence \(String(format: "%.2f", a.confidence))")
    // the clip is the opening of "Vibe Ace" (Kevin MacLeod): 130.4 BPM per madmom's neural beat
    // tracker. Plain autocorrelation (above) reads 2/3 of it; the metrical estimator gets it right.
    check(abs(a.bpm - 130.4) < 0.8, "end-to-end tempo \(String(format: "%.2f", a.bpm)) BPM = reference 130.4 (old estimator: \(String(format: "%.2f", 60 / g.period)))")
} else {
    print("(Python reference fixtures not present in \(dir); skipped bit-exact comparison; run Tools/make_fixtures.py to generate them)")
}

runPlaybackTests()
runFeatureTests()
runCueTimingTests()
runQueueTests()
if ProcessInfo.processInfo.environment["DL_QUICK"] == nil { runStructureTests() }
runLiveMapTests()
runMultiTempoTests()

print(failures == 0 ? "\nALL TESTS PASSED" : "\n\(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
