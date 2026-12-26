import Foundation

/// Real-time drum removal for a continuous 44.1 kHz stereo stream (live mode).
///
/// Frames are produced as audio arrives. Every `center` frames the network runs on a 512-frame
/// window made of `history` past frames, the `center` frames to output and `lookahead` future frames.
/// Output (drumless + drums) is emitted in order with absolute stream sample indices.
/// Worst-case latency is `maxLatencySamples` (~4.5 s with the defaults).
public final class StreamingSeparator {
    public let history: Int
    public let center: Int
    public let lookahead: Int
    public var maxLatencySamples: Int { (center + lookahead + 3) * Spec.hop }

    /// Emitted audio: absolute start index (stream samples) + drumless and drums stereo.
    public struct Chunk {
        public let start: Int
        public let drumlessL: [Float], drumlessR: [Float]
        public let drumsL: [Float], drumsR: [Float]
        public var count: Int { drumlessL.count }
    }

    /// Called for every new STFT frame with its mix band energies (48 values) — feeds live beat tracking.
    public var onMixBands: ((Int, UnsafePointer<Float>) -> Void)?
    /// Called when a frame is resynthesised: (frame, drum bands[48], drumless chroma[12]).
    public var onSeparatedFrame: ((Int, UnsafePointer<Float>, UnsafePointer<Float>) -> Void)?

    private let predictor: DrumMaskPredictor
    private let kernel = FrameKernel()
    private let NB = Spec.bins, MB = Spec.modelBins, T = Spec.modelFrames, hop = Spec.hop, nfft = Spec.nFFT
    private let ringFrames = Spec.modelFrames

    // input: last nFFT samples per channel (ending at histEnd), plus samples waiting for a full hop
    private var hist: [[Float]]
    private var pending: [[Float]] = [[], []]
    private var histEnd = 0
    // mix samples kept until emitted (to derive the drum stem = mix - drumless)
    private var inStore: [[Float]] = [[], []]
    private var inBase = 0

    // rings indexed by frame % ringFrames
    private let specRe: UnsafeMutablePointer<Float>   // ringFrames × 2 × NB
    private let specIm: UnsafeMutablePointer<Float>
    private let mags: UnsafeMutablePointer<Float>     // ringFrames × 2 × MB
    private let winIn: UnsafeMutablePointer<Float>
    private let winOut: UnsafeMutablePointer<Float>
    private let tmpRe = UnsafeMutablePointer<Float>.allocate(capacity: Spec.bins)
    private let tmpIm = UnsafeMutablePointer<Float>.allocate(capacity: Spec.bins)
    private let gRe = [UnsafeMutablePointer<Float>.allocate(capacity: Spec.bins), UnsafeMutablePointer<Float>.allocate(capacity: Spec.bins)]
    private let gIm = [UnsafeMutablePointer<Float>.allocate(capacity: Spec.bins), UnsafeMutablePointer<Float>.allocate(capacity: Spec.bins)]
    private let bandsBuf = UnsafeMutablePointer<Float>.allocate(capacity: BandAnalyzer.bandCount)
    private let chromaBuf = UnsafeMutablePointer<Float>.allocate(capacity: 12)
    private let powBuf = UnsafeMutablePointer<Float>.allocate(capacity: Spec.bins)
    private let monoBuf = UnsafeMutablePointer<Float>.allocate(capacity: Spec.bins)

    private var framesProduced = 0
    private var nextBlock = 0
    // overlap-add accumulator covering [outBase, outBase + out[c].count)
    private var out: [[Float]] = [[], []]
    private var outBase = 0
    public private(set) var emitted = 0

    public init(predictor: DrumMaskPredictor, history: Int = 320, center: Int = 128, lookahead: Int = 64) {
        precondition(history + center + lookahead == Spec.modelFrames)
        precondition(lookahead >= 4)
        self.predictor = predictor
        self.history = history
        self.center = center
        self.lookahead = lookahead
        hist = [[Float](repeating: 0, count: Spec.nFFT), [Float](repeating: 0, count: Spec.nFFT)]
        specRe = .allocate(capacity: ringFrames * 2 * Spec.bins)
        specIm = .allocate(capacity: ringFrames * 2 * Spec.bins)
        mags = .allocate(capacity: ringFrames * 2 * Spec.modelBins)
        winIn = .allocate(capacity: 2 * Spec.modelFrames * Spec.modelBins)
        winOut = .allocate(capacity: 2 * Spec.modelFrames * Spec.modelBins)
        specRe.initialize(repeating: 0, count: ringFrames * 2 * Spec.bins)
        specIm.initialize(repeating: 0, count: ringFrames * 2 * Spec.bins)
        mags.initialize(repeating: 0, count: ringFrames * 2 * Spec.modelBins)
    }

    deinit {
        specRe.deallocate(); specIm.deallocate(); mags.deallocate(); winIn.deallocate(); winOut.deallocate()
        tmpRe.deallocate(); tmpIm.deallocate(); gRe.forEach { $0.deallocate() }; gIm.forEach { $0.deallocate() }
        bandsBuf.deallocate(); chromaBuf.deallocate(); powBuf.deallocate(); monoBuf.deallocate()
    }

    /// Feed audio. `emit` receives finished chunks (possibly several per call).
    public func push(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int, emit: (Chunk) -> Void) throws {
        if count <= 0 { return }
        if framesProduced == 0 { produceFrame() }   // frame 0 = the prepended zeros (after callbacks are set)
        pending[0].append(contentsOf: UnsafeBufferPointer(start: left, count: count))
        pending[1].append(contentsOf: UnsafeBufferPointer(start: right, count: count))
        inStore[0].append(contentsOf: UnsafeBufferPointer(start: left, count: count))
        inStore[1].append(contentsOf: UnsafeBufferPointer(start: right, count: count))
        var consumed = 0
        while pending[0].count - consumed >= hop {
            for c in 0..<2 {
                hist[c].removeFirst(hop)
                hist[c].append(contentsOf: pending[c][consumed..<(consumed + hop)])
            }
            consumed += hop
            histEnd += hop
            produceFrame()
            if framesProduced >= nextBlock + center + lookahead {
                try processBlock(emit: emit)
            }
        }
        if consumed > 0 { for c in 0..<2 { pending[c].removeFirst(consumed) } }
    }

    /// End of stream: push silence until everything up to `endSample` has been emitted. Chunks are
    /// trimmed so nothing at or after `endSample` is emitted. Returns the number of samples emitted
    /// by this call.
    @discardableResult
    public func finish(endSample: Int, emit: (Chunk) -> Void) throws -> Int {
        var produced = 0
        let zeros = [Float](repeating: 0, count: 8192)
        var guardSamples = maxLatencySamples + 4 * nfft + max(0, endSample - (histEnd + pending[0].count))
        try withoutActuallyEscaping(emit) { out in
            let trimmed: (Chunk) -> Void = { c in
                let keep = min(c.count, max(0, endSample - c.start))
                if keep <= 0 { return }
                if keep == c.count { out(c) } else {
                    out(Chunk(start: c.start, drumlessL: Array(c.drumlessL[0..<keep]), drumlessR: Array(c.drumlessR[0..<keep]),
                              drumsL: Array(c.drumsL[0..<keep]), drumsR: Array(c.drumsR[0..<keep])))
                }
                produced += keep
            }
            while emitted < endSample && guardSamples > 0 {
                try zeros.withUnsafeBufferPointer { z in
                    try push(left: z.baseAddress!, right: z.baseAddress!, count: z.count, emit: trimmed)
                }
                guardSamples -= zeros.count
            }
        }
        return produced
    }

    private func produceFrame() {
        let f = framesProduced
        let slot = f % ringFrames
        for c in 0..<2 {
            let re = specRe + (slot * 2 + c) * NB, im = specIm + (slot * 2 + c) * NB
            hist[c].withUnsafeBufferPointer { h in
                kernel.analyze(h.baseAddress!, count: nfft, start: 0, re: re, im: im)
            }
            let m = mags + (slot * 2 + c) * MB
            for k in 0..<MB { m[k] = (re[k] * re[k] + im[k] * im[k]).squareRoot() }
        }
        let r0 = specRe + (slot * 2) * NB, r1 = specRe + (slot * 2 + 1) * NB
        let i0 = specIm + (slot * 2) * NB, i1 = specIm + (slot * 2 + 1) * NB
        for k in 0..<NB {
            let r = 0.5 * (r0[k] + r1[k]), q = 0.5 * (i0[k] + i1[k])
            powBuf[k] = r * r + q * q
        }
        kernel.analyzer.bands(power: powBuf, out: bandsBuf)
        onMixBands?(f, bandsBuf)
        framesProduced += 1
    }

    private func processBlock(emit: (Chunk) -> Void) throws {
        let s = nextBlock - history
        for c in 0..<2 {
            let base = winIn + c * T * MB
            for t in 0..<T {
                let f = s + t
                let row = base + t * MB
                if f >= 0 { row.update(from: mags + ((f % ringFrames) * 2 + c) * MB, count: MB) } else { row.update(repeating: 0, count: MB) }
            }
        }
        try predictor.predictDrumMask(magnitudes: winIn, mask: winOut)
        // make room in the overlap-add accumulator up to (nextBlock+center)*hop
        let needEnd = (nextBlock + center) * hop
        let have = outBase + out[0].count
        if needEnd > have { for c in 0..<2 { out[c].append(contentsOf: [Float](repeating: 0, count: needEnd - have)) } }
        let ext = Spec.extensionBins
        for j in 0..<center {
            let f = nextBlock + j
            let slot = f % ringFrames
            for c in 0..<2 {
                let m = winOut + c * T * MB + (history + j) * MB
                var hf: Float = 0
                for k in (MB - ext)..<MB { hf += m[k] }
                hf /= Float(ext)
                let re = specRe + (slot * 2 + c) * NB, im = specIm + (slot * 2 + c) * NB
                for k in 0..<NB {
                    let g = 1 - (k < MB ? m[k] : hf)
                    gRe[c][k] = re[k] * g; gIm[c][k] = im[k] * g
                }
                // synthesize into the accumulator (absolute start f*hop - nfft)
                let start = f * hop - nfft - outBase
                out[c].withUnsafeMutableBufferPointer { o in
                    kernel.synthesize(re: gRe[c], im: gIm[c], into: o.baseAddress!, count: o.count, start: start)
                }
            }
            if let cb = onSeparatedFrame {
                let r0 = specRe + (slot * 2) * NB, r1 = specRe + (slot * 2 + 1) * NB
                let i0 = specIm + (slot * 2) * NB, i1 = specIm + (slot * 2 + 1) * NB
                for k in 0..<NB {
                    let mr = 0.5 * (r0[k] + r1[k]), mi = 0.5 * (i0[k] + i1[k])
                    let gr = 0.5 * (gRe[0][k] + gRe[1][k]), gi = 0.5 * (gIm[0][k] + gIm[1][k])
                    let dr = mr - gr, di = mi - gi
                    powBuf[k] = dr * dr + di * di
                    monoBuf[k] = (gr * gr + gi * gi).squareRoot()
                }
                kernel.analyzer.bands(power: powBuf, out: bandsBuf)
                kernel.analyzer.chroma(magnitude: monoBuf, out: chromaBuf)
                cb(f, bandsBuf, chromaBuf)
            }
        }
        nextBlock += center
        // samples final once every overlapping frame has been added
        let finalEnd = max(0, (nextBlock - 4) * hop)
        if finalEnd > emitted {
            let a = emitted - outBase, b = finalEnd - outBase
            let ia = emitted - inBase, ib = finalEnd - inBase
            let dlL = Array(out[0][a..<b]), dlR = Array(out[1][a..<b])
            var drL = [Float](repeating: 0, count: b - a), drR = drL
            for i in 0..<(b - a) {
                drL[i] = inStore[0][ia + i] - dlL[i]
                drR[i] = inStore[1][ia + i] - dlR[i]
            }
            emit(Chunk(start: emitted, drumlessL: dlL, drumlessR: dlR, drumsL: drL, drumsR: drR))
            for c in 0..<2 { out[c].removeFirst(b); inStore[c].removeFirst(ib) }
            outBase = finalEnd
            inBase = finalEnd
            emitted = finalEnd
        }
    }
}
