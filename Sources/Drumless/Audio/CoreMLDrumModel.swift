import CoreML
import DrumlessCore
import Foundation

enum ModelError: LocalizedError {
    case missing
    case badOutput
    var errorDescription: String? {
        switch self {
        case .missing: return "The drum separation model (DrumSeparator.mlpackage) is missing from the app bundle. Rebuild with scripts/build_app.sh."
        case .badOutput: return "The separation model returned an unexpected result."
        }
    }
}

/// Spleeter 4-stem U-Nets compiled for Core ML (Neural Engine / GPU). Produces the drum ratio mask.
final class CoreMLDrumModel: DrumMaskPredictor, @unchecked Sendable {
    private let model: MLModel
    private let input: MLMultiArray
    private let count = 2 * Spec.modelFrames * Spec.modelBins
    private let lock = NSLock()

    private init(model: MLModel) throws {
        self.model = model
        input = try MLMultiArray(shape: [1, 2, NSNumber(value: Spec.modelFrames), NSNumber(value: Spec.modelBins)], dataType: .float32)
    }

    /// Locate (and compile once) the bundled model, then load it.
    static func load(computeUnits: MLComputeUnits = .all) async throws -> CoreMLDrumModel {
        let compiled = try await compiledModelURL()
        let cfg = MLModelConfiguration()
        cfg.computeUnits = computeUnits
        let m = try MLModel(contentsOf: compiled, configuration: cfg)
        let wrapper = try CoreMLDrumModel(model: m)
        try wrapper.warmUp()
        return wrapper
    }

    private static func compiledModelURL() async throws -> URL {
        let fm = FileManager.default
        if let pre = Bundle.main.url(forResource: "DrumSeparator", withExtension: "mlmodelc") { return pre }
        guard let pkg = Bundle.main.url(forResource: "DrumSeparator", withExtension: "mlpackage") else { throw ModelError.missing }
        let support = AppPaths.support("Models")
        // key the cache on the package's weight file size + date so a rebuilt model recompiles
        let weights = pkg.appendingPathComponent("Data/com.apple.CoreML/weights/weight.bin")
        let attrs = try? fm.attributesOfItem(atPath: weights.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let date = Int((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        let dest = support.appendingPathComponent("DrumSeparator-\(size)-\(date).mlmodelc", isDirectory: true)
        if fm.fileExists(atPath: dest.path) { return dest }
        let tmp = try await MLModel.compileModel(at: pkg)
        try? fm.removeItem(at: dest)
        do { try fm.moveItem(at: tmp, to: dest) } catch { try fm.copyItem(at: tmp, to: dest) }
        // remove stale compiled versions
        if let old = try? fm.contentsOfDirectory(at: support, includingPropertiesForKeys: nil) {
            for u in old where u.lastPathComponent.hasPrefix("DrumSeparator-") && u != dest { try? fm.removeItem(at: u) }
        }
        return dest
    }

    /// Steady-state time of one prediction (measured after the first, which loads the Neural Engine).
    private(set) var inferenceSeconds: Double = 0.05

    private func warmUp() throws {
        let z = UnsafeMutablePointer<Float>.allocate(capacity: count)
        let o = UnsafeMutablePointer<Float>.allocate(capacity: count)
        defer { z.deallocate(); o.deallocate() }
        z.initialize(repeating: 0, count: count)
        try predictDrumMask(magnitudes: z, mask: o)
        var best = Double.infinity
        for i in 0..<2 {
            for k in stride(from: i, to: count, by: 97) { z[k] = Float(k % 13) * 0.01 }
            let t0 = DispatchTime.now().uptimeNanoseconds
            try predictDrumMask(magnitudes: z, mask: o)
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9)
        }
        inferenceSeconds = best
    }

    /// The slowest average window time seen in a live song (0 until one has run). A fanless Mac
    /// gets slower when warm; the next song then picks a layout with more time per window.
    private(set) var observedInferenceSeconds: Double = 0

    /// The live engine layout this Mac can sustain at the chosen quality (see
    /// `LiveEngine.Layout.forModel`). An average window time seen in live use counts as well,
    /// scaled to the fastest-window measure the thresholds are made for.
    func liveLayout(quality: LiveEngine.Quality) -> LiveEngine.Layout {
        LiveEngine.Layout.forModel(inferenceSeconds: max(inferenceSeconds, observedInferenceSeconds / 1.5), quality: quality)
    }

    /// Records the average window time of a live song.
    func noteLiveInference(_ seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        observedInferenceSeconds = max(observedInferenceSeconds * 0.9, seconds)
    }

    func predictDrumMask(magnitudes: UnsafePointer<Float>, mask: UnsafeMutablePointer<Float>) throws {
        lock.lock()
        defer { lock.unlock() }
        let T = Spec.modelFrames, F = Spec.modelBins
        input.withUnsafeMutableBytes { raw, strides in
            let p = raw.baseAddress!.assumingMemoryBound(to: Float.self)
            if strides == [2 * T * F, T * F, F, 1] {
                p.update(from: magnitudes, count: count)
            } else {
                for c in 0..<2 { for t in 0..<T {
                    let dst = p + c * strides[1] + t * strides[2]
                    let src = magnitudes + (c * T + t) * F
                    for f in 0..<F { dst[f * strides[3]] = src[f] }
                } }
            }
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: ["magnitude": MLFeatureValue(multiArray: input)])
        let result = try model.prediction(from: provider)
        guard let out = result.featureValue(for: "drum_mask")?.multiArrayValue, out.count == count else { throw ModelError.badOutput }
        let dtype = out.dataType
        let outStrides = out.strides.map { $0.intValue }
        out.withUnsafeBytes { raw in
            let s = outStrides.count == 4 ? outStrides : [2 * T * F, T * F, F, 1]
            switch dtype {
            case .float32:
                let p = raw.baseAddress!.assumingMemoryBound(to: Float.self)
                if s == [2 * T * F, T * F, F, 1] { mask.update(from: p, count: count) } else {
                    for c in 0..<2 { for t in 0..<T {
                        let src = p + c * s[1] + t * s[2]
                        let dst = mask + (c * T + t) * F
                        for f in 0..<F { dst[f] = src[f * s[3]] }
                    } }
                }
            #if arch(arm64)
            case .float16:
                let p = raw.baseAddress!.assumingMemoryBound(to: Float16.self)
                for c in 0..<2 { for t in 0..<T {
                    let src = p + c * s[1] + t * s[2]
                    let dst = mask + (c * T + t) * F
                    for f in 0..<F { dst[f] = Float(src[f * s[3]]) }
                } }
            #endif
            case .double:
                let p = raw.baseAddress!.assumingMemoryBound(to: Double.self)
                for c in 0..<2 { for t in 0..<T {
                    let src = p + c * s[1] + t * s[2]
                    let dst = mask + (c * T + t) * F
                    for f in 0..<F { dst[f] = Float(src[f * s[3]]) }
                } }
            default:
                for i in 0..<count { mask[i] = 0 }
            }
        }
        // sanitise: the mask must be in [0, 1]
        for i in 0..<count {
            let v = mask[i]
            mask[i] = v.isFinite ? min(max(v, 0), 1) : 0
        }
    }
}
