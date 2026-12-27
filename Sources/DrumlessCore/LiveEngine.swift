import CDrumlessEngine
import Foundation

/// The low-latency live separator, implemented in Rust (RustEngine/, C interface in
/// CDrumlessEngine). Captured audio goes in at any sample rate; drumless and drums stems come out at
/// 44.1 kHz, plus the beat-tracking features. The drum-mask network is run here through
/// `DrumMaskPredictor` (Core ML in the app) whenever a model window is complete.
///
/// Default layout: a model window every 16 frames (0.37 s), predictions need 8 frames (0.19 s) of
/// future audio, and each frame averages two window predictions — about 0.85 s of latency
/// (1.0 s worst case) plus inference time. With (128, 64, 1) it reproduces `StreamingSeparator`.
public final class LiveEngine {
    public struct Layout: Equatable, Sendable {
        public var center: Int
        public var lookahead: Int
        public var average: Int
        public init(center: Int, lookahead: Int, average: Int) {
            self.center = center; self.lookahead = lookahead; self.average = average
        }
        public static let lowLatency = Layout(center: 16, lookahead: 8, average: 2)
        public static let relaxed = Layout(center: 32, lookahead: 8, average: 1)
        public static let slowModel = Layout(center: 64, lookahead: 8, average: 1)
        public static let legacy = Layout(center: 128, lookahead: 64, average: 1)
        /// Worst-case latency in samples (excluding inference time).
        public var latencySamples: Int { (lookahead + average * center + 4) * Spec.hop }
        public var stepSeconds: Double { Double(center * Spec.hop) / Spec.sampleRate }
    }

    public let predictor: DrumMaskPredictor
    public let layout: Layout
    public let inputRate: Double
    /// Mix band energies of each new STFT frame (frame index, 48 values), in order.
    public var onMixBands: ((Int, UnsafePointer<Float>) -> Void)?
    /// Drum band energies (48) and drumless chroma (12) of each resynthesised frame, in order.
    public var onSeparatedFrame: ((Int, UnsafePointer<Float>, UnsafePointer<Float>) -> Void)?

    private let e: OpaquePointer
    private let scratch: [UnsafeMutablePointer<Float>]
    private let scratchCount = 16_384
    private let bandBuf = UnsafeMutablePointer<Float>.allocate(capacity: 256 * BandAnalyzer.bandCount)
    private let drumBuf = UnsafeMutablePointer<Float>.allocate(capacity: 256 * BandAnalyzer.bandCount)
    private let chromaBuf = UnsafeMutablePointer<Float>.allocate(capacity: 256 * 12)
    /// Moving average of the network's inference time (seconds).
    public private(set) var averageInferenceSeconds: Double = 0
    public private(set) var windowsProcessed = 0

    public init(predictor: DrumMaskPredictor, inputRate: Double = Spec.sampleRate, layout: Layout = .lowLatency) {
        self.predictor = predictor
        self.layout = layout
        self.inputRate = inputRate
        guard let p = dl_engine_new(inputRate, Int32(layout.center), Int32(layout.lookahead), Int32(layout.average)) else {
            fatalError("Drumless engine could not be created")
        }
        e = p
        scratch = (0..<4).map { _ in
            let b = UnsafeMutablePointer<Float>.allocate(capacity: 16_384)
            b.initialize(repeating: 0, count: 16_384)
            return b
        }
    }

    deinit {
        dl_engine_free(e)
        scratch.forEach { $0.deallocate() }
        bandBuf.deallocate(); drumBuf.deallocate(); chromaBuf.deallocate()
    }

    public typealias Emit = (_ drumlessL: UnsafePointer<Float>, _ drumlessR: UnsafePointer<Float>,
                             _ drumsL: UnsafePointer<Float>, _ drumsR: UnsafePointer<Float>, _ count: Int) -> Void

    /// Feed captured audio (`count` ≤ 1 << 20). Runs the network as windows complete and hands
    /// every finished piece of output to `emit`.
    public func push(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int, emit: Emit) throws {
        var off = 0
        var failure: Error? = nil
        while off < count {
            let n = min(count - off, 1 << 16)
            var ready = dl_engine_push(e, left + off, right + off, Int32(n)) != 0
            deliverFeatures()
            process(&ready, &failure)
            deliverAudio(emit)
            off += n
        }
        if let f = failure { throw f }
    }

    /// Feed silence at 44.1 kHz (flushes the end of a song after `setEnd`).
    public func pushSilence(_ count: Int, emit: Emit) throws {
        var failure: Error? = nil
        var ready = dl_engine_push_silence(e, Int32(max(0, count))) != 0
        deliverFeatures()
        process(&ready, &failure)
        deliverAudio(emit)
        if let f = failure { throw f }
    }

    /// Play the song out: everything up to `endSample` is separated and emitted, nothing after.
    public func finish(endSample: Int, emit: Emit) throws {
        dl_engine_set_end(e, Int64(endSample))
        var guardSamples = layout.latencySamples + 8 * Spec.nFFT
        while emitted < endSample && guardSamples > 0 {
            try pushSilence(4096, emit: emit)
            guardSamples -= 4096
        }
    }

    /// Drumless gain = (1 − drum mask)^strength. 1 = the network's mask; higher removes more.
    /// Safe to call from any thread.
    public func setStrength(_ s: Float) { dl_engine_set_strength(e, s) }

    public var emitted: Int { Int(dl_engine_emitted(e)) }
    public var streamSamples: Int { Int(dl_engine_stream_samples(e)) }
    public var frames: Int { Int(dl_engine_frames(e)) }
    /// Stream sample where audio first rose above -56 dBFS (the start of the song), if seen yet.
    public var firstAudibleSample: Int? { let v = dl_engine_first_audible(e); return v >= 0 ? Int(v) : nil }
    public var maskCountErrors: UInt64 { dl_engine_mask_count_errors(e) }
    public static var version: String { String(cString: dl_engine_version()) }

    // MARK: - internals

    private func process(_ ready: inout Bool, _ failure: inout Error?) {
        while ready {
            guard let input = dl_engine_window_input(e), let mask = dl_engine_window_mask(e) else { break }
            let t0 = DispatchTime.now().uptimeNanoseconds
            do {
                try predictor.predictDrumMask(magnitudes: input, mask: mask)
            } catch {
                mask.update(repeating: 0, count: Int(dl_engine_window_floats()))   // pass the audio through
                failure = error
            }
            let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
            averageInferenceSeconds = windowsProcessed == 0 ? dt : averageInferenceSeconds * 0.8 + dt * 0.2
            windowsProcessed += 1
            ready = dl_engine_window_done(e) != 0
            deliverFeatures()
        }
    }

    private func deliverFeatures() {
        let B = BandAnalyzer.bandCount
        var first: Int64 = 0
        while true {
            let n = Int(dl_engine_pull_mix_bands(e, &first, bandBuf, 256))
            if n == 0 { break }
            if let cb = onMixBands { for i in 0..<n { cb(Int(first) + i, bandBuf + i * B) } }
        }
        while true {
            let n = Int(dl_engine_pull_separated(e, &first, drumBuf, chromaBuf, 256))
            if n == 0 { break }
            if let cb = onSeparatedFrame { for i in 0..<n { cb(Int(first) + i, drumBuf + i * B, chromaBuf + i * 12) } }
        }
    }

    private func deliverAudio(_ emit: Emit) {
        while true {
            let n = Int(dl_engine_pull_audio(e, scratch[0], scratch[1], scratch[2], scratch[3], Int32(scratchCount)))
            if n == 0 { break }
            emit(scratch[0], scratch[1], scratch[2], scratch[3], n)
        }
    }
}
