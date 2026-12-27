import AVFoundation
import DrumlessCore
import Foundation

/// The spoken cue words, rendered once per voice with the Mac's speech synthesiser into sample
/// buffers (nothing leaves the Mac), trimmed, levelled and kept in Caches/Drumless/Cues so later
/// launches load them at once.
@MainActor
final class CueVoice {
    /// Spoken length of each word in seconds (index = `CueWord.rawValue`).
    private(set) var lengths: [Double] = []
    private(set) var isReady = false
    /// Why there are no cues (no voice installed).
    private(set) var problem: String?
    private var synth: AVSpeechSynthesizer?
    private var generation = 0

    /// English voices installed on this Mac.
    static func voices() -> [(id: String, name: String)] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix("en") }
            .map { ($0.identifier, "\($0.name) (\($0.language))") }
            .sorted { $0.1 < $1.1 }
    }

    /// Renders (or loads) the words for a voice; `done` gets the sample bank.
    func prepare(voiceID: String?, done: @escaping @MainActor (SampleBank) -> Void) {
        generation += 1
        let gen = generation
        let voice = voiceID.flatMap { AVSpeechSynthesisVoice(identifier: $0) } ?? AVSpeechSynthesisVoice(language: "en-US")
        guard let v = voice else { problem = "No English voice is installed (System Settings › Accessibility › Spoken Content)."; return }
        let file = AppPaths.caches("Cues").appendingPathComponent(Self.fileName(v.identifier))
        if let words = Self.load(file), words.count == CueWord.allCases.count {
            finish(words, gen: gen, done: done)
            return
        }
        let s = AVSpeechSynthesizer()
        synth = s
        var words: [[Float]] = []
        func next() {
            guard gen == generation else { return }
            guard words.count < CueWord.allCases.count else {
                // a word that came out silent (the synthesiser timed out) isn't cached, so the
                // next launch tries again
                if words.allSatisfy({ $0.count > 1 }) { Self.store(words, to: file) }
                finish(words, gen: gen, done: done)
                return
            }
            let u = AVSpeechUtterance(string: CueWord(rawValue: words.count)!.text)
            u.voice = v
            u.rate = 0.56
            u.volume = 1
            let box = WordBox()
            let index = words.count
            // one word is done: the synthesiser's empty last buffer, or 4 s at the latest
            let complete = {
                guard let w = box.take() else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { if words.count == index { words.append(w); next() } } }
            }
            s.write(u) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 { complete(); return }
                let n = Int(pcm.frameLength)
                if let f = pcm.floatChannelData {
                    box.append(UnsafeBufferPointer(start: f[0], count: n).map { $0 }, rate: pcm.format.sampleRate)
                } else if let i = pcm.int16ChannelData {
                    box.append(UnsafeBufferPointer(start: i[0], count: n).map { Float($0) / 32768 }, rate: pcm.format.sampleRate)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { complete() }
        }
        next()
    }

    private func finish(_ words: [[Float]], gen: Int, done: @MainActor (SampleBank) -> Void) {
        guard gen == generation else { return }
        lengths = words.map { Double($0.count) / Spec.sampleRate }
        isReady = true
        problem = nil
        synth = nil
        done(SampleBank(name: "cues", samples: words))
    }

    /// 44.1 kHz, silence trimmed (the word starts on its beat), peak at -3 dBFS, short fades.
    nonisolated static func condition(_ x: [Float], rate: Double) -> [Float] {
        guard !x.isEmpty else { return [0] }
        var y = x
        if abs(rate - Spec.sampleRate) > 1 {
            let r = StreamingResampler(inputRate: rate, outputRate: Spec.sampleRate, channels: 1)
            let pad = x + [Float](repeating: 0, count: Int(rate * 0.05))
            y = pad.withUnsafeBufferPointer { r.process([$0.baseAddress!], count: pad.count)[0] }
        }
        let peak = y.map { abs($0) }.max() ?? 0
        guard peak > 1e-5 else { return [0] }
        let th = peak * 0.02
        let a = max(0, (y.firstIndex { abs($0) > th } ?? 0) - Int(0.002 * Spec.sampleRate))
        let b = min(y.count, (y.lastIndex { abs($0) > th } ?? y.count - 1) + Int(0.03 * Spec.sampleRate))
        var w = Array(y[a..<b])
        let g = 0.708 / peak
        let fi = min(w.count, Int(0.002 * Spec.sampleRate)), fo = min(w.count, Int(0.01 * Spec.sampleRate))
        for i in 0..<w.count {
            var v = w[i] * g
            if i < fi { v *= Float(i) / Float(fi) }
            if i >= w.count - fo { v *= Float(w.count - i) / Float(fo) }
            w[i] = v
        }
        return w
    }

    nonisolated static func fileName(_ id: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in id.utf8 { h ^= UInt64(b); h = h &* 0x100_0000_01b3 }
        return String(format: "%016llx-v1.f32", h)
    }

    /// File: word count, then for each word its sample count and samples (all little-endian).
    nonisolated static func store(_ words: [[Float]], to url: URL) {
        var d = Data()
        var n = UInt32(words.count)
        withUnsafeBytes(of: &n) { d.append(contentsOf: $0) }
        for w in words {
            var c = UInt32(w.count)
            withUnsafeBytes(of: &c) { d.append(contentsOf: $0) }
            w.withUnsafeBytes { d.append(contentsOf: $0) }
        }
        try? d.write(to: url, options: .atomic)
    }

    nonisolated static func load(_ url: URL) -> [[Float]]? {
        guard let d = try? Data(contentsOf: url), d.count >= 4, d.count < 64 << 20 else { return nil }
        return d.withUnsafeBytes { raw -> [[Float]]? in
            var p = 0
            func u32() -> Int? { guard p + 4 <= raw.count else { return nil }; let v = raw.loadUnaligned(fromByteOffset: p, as: UInt32.self); p += 4; return Int(v) }
            guard let n = u32(), n <= 64 else { return nil }
            var out: [[Float]] = []
            for _ in 0..<n {
                guard let c = u32(), c <= 10 * Int(Spec.sampleRate), p + c * 4 <= raw.count else { return nil }
                var w = [Float](repeating: 0, count: c)
                for i in 0..<c { w[i] = raw.loadUnaligned(fromByteOffset: p + 4 * i, as: Float.self) }
                p += c * 4
                out.append(w.map { $0.isFinite ? max(-1, min(1, $0)) : 0 })
            }
            return out
        }
    }
}

/// One word's samples as the synthesiser delivers them (from its own thread).
private final class WordBox: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    private var rate = 22_050.0
    private var taken = false
    func append(_ x: [Float], rate r: Double) { lock.lock(); samples += x; rate = r; lock.unlock() }
    /// The conditioned word, once (nil if already taken).
    func take() -> [Float]? {
        lock.lock(); defer { lock.unlock() }
        if taken { return nil }
        taken = true
        return CueVoice.condition(samples, rate: rate)
    }
}
