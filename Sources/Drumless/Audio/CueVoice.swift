import AVFoundation
import Combine
import DrumlessCore
import Foundation

/// The spoken cue words. They are rendered once per voice on this Mac (nothing leaves it),
/// trimmed, levelled and kept in Caches/Drumless/Cues so later launches load them at once.
/// Words you recorded yourself replace the spoken ones.
///
/// Two kinds of voice:
/// - Siri, through the system voice. macOS doesn't let apps pick a Siri voice by name, so
///   Drumless renders with `/usr/bin/say`, which speaks with the voice chosen under System
///   Settings › Accessibility › Read & Speak: any Siri voice there, older Siri voices and the
///   Apple Intelligence ones included.
/// - The named English voices (Australia, UK, US and the rest, such as Lee, Karen, Daniel or
///   Samantha), through `AVSpeechSynthesizer`. Novelty and Eloquence voices are left out.
///
/// The words are then fitted to the click's tempo (`fit`): each starts a little before its beat
/// so it is heard on the beat, and words longer than their room are made shorter.
@MainActor
final class CueVoice: ObservableObject {
    /// The fitted words' timings (lengths and leads).
    private(set) var timing = CueBuilder.Timing()
    private(set) var isReady = false
    /// Why the cues can't speak, or use another voice than the one chosen.
    @Published private(set) var problem: String?
    /// The words as rendered (or recorded), before fitting.
    private var raw: [[Float]] = []
    /// The tempo the current words are fitted to, and the one asked for last.
    private var fittedBPM: Double?
    private var wantedBPM = 120.0
    private var fitting = false
    private var onBank: (@MainActor (SampleBank) -> Void)?
    private var synth: AVSpeechSynthesizer?
    private var generation = 0

    // MARK: - voices

    /// A voice for the cues: nil means Siri (the system voice).
    struct Option: Identifiable, Hashable {
        let id: String?
        let name: String
    }

    /// Siri first, then the English voices, best quality first within each region.
    static func options() -> [Option] {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter(isUsable)
        let named = voices.sorted { a, b in
            let ra = regionOrder(a.language), rb = regionOrder(b.language)
            if ra != rb { return ra < rb }
            if isSiri(a) != isSiri(b) { return isSiri(a) }
            if a.quality.rawValue != b.quality.rawValue { return a.quality.rawValue > b.quality.rawValue }
            return a.name < b.name
        }
        return [Option(id: nil, name: "Siri (your system voice)")] + named.map { Option(id: $0.identifier, name: label($0)) }
    }

    /// English, not a novelty or Eloquence voice, not a Personal Voice (those need permission).
    nonisolated static func isUsable(_ v: AVSpeechSynthesisVoice) -> Bool {
        guard v.language.lowercased().hasPrefix("en") else { return false }
        if v.voiceTraits.contains(.isNoveltyVoice) || v.voiceTraits.contains(.isPersonalVoice) { return false }
        let id = v.identifier.lowercased()
        if id.contains("eloquence") || id.contains("novelty") { return false }
        let base = v.name.components(separatedBy: " (").first ?? v.name
        return !excludedNames.contains(base)
    }

    /// Novelty, Eloquence and early MacinTalk voices, by name, for systems that don't mark them.
    nonisolated static let excludedNames: Set<String> = [
        "Albert", "Bad News", "Bahh", "Bells", "Boing", "Bubbles", "Cellos", "Good News", "Jester", "Organ",
        "Superstar", "Trinoids", "Whisper", "Wobble", "Zarvox", "Deranged", "Hysterical", "Pipe Organ", "Princess",
        "Fred", "Junior", "Kathy", "Ralph",
        "Eddy", "Flo", "Grandma", "Grandpa", "Reed", "Rocko", "Sandy", "Shelley",
    ]

    nonisolated static func isSiri(_ v: AVSpeechSynthesisVoice) -> Bool { v.identifier.lowercased().contains("siri") }

    private static func regionOrder(_ lang: String) -> Int {
        switch lang.replacingOccurrences(of: "_", with: "-").lowercased() {
        case "en-au": return 0
        case "en-gb": return 1
        case "en-us": return 2
        default: return 3
        }
    }

    private static func region(_ lang: String) -> String {
        switch lang.replacingOccurrences(of: "_", with: "-").lowercased() {
        case "en-au": return "Australia"
        case "en-gb": return "UK"
        case "en-us": return "US"
        case "en-ie": return "Ireland"
        case "en-in": return "India"
        case "en-za": return "South Africa"
        case "en-nz": return "New Zealand"
        case "en-scotland", "en-gb-scotland": return "Scotland"
        default: return lang
        }
    }

    private static func label(_ v: AVSpeechSynthesisVoice) -> String {
        var quality = ""
        switch v.quality {
        case .premium: quality = ", Premium"
        case .enhanced: quality = ", Enhanced"
        default: break
        }
        return (isSiri(v) ? "Siri " : "") + "\(v.name) (\(region(v.language))\(quality))"
    }

    /// The named voice for an ID, if it is one Drumless offers. Nil: use Siri.
    private static func namedVoice(_ id: String?) -> AVSpeechSynthesisVoice? {
        guard let id, let v = AVSpeechSynthesisVoice(identifier: id), isUsable(v) else { return nil }
        return v
    }

    /// The best named English voice, for when the system voice can't be used.
    private static func bestNamedVoice() -> AVSpeechSynthesisVoice? {
        let en = AVSpeechSynthesisVoice.speechVoices().filter(isUsable)
        return en.max { a, b in
            a.quality.rawValue != b.quality.rawValue ? a.quality.rawValue < b.quality.rawValue : regionOrder(a.language) > regionOrder(b.language)
        } ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    /// Whether the chosen voice is a default-quality named voice (worth suggesting a download).
    static func isBasic(_ id: String?) -> Bool {
        guard let v = namedVoice(id) else { return false }
        return v.quality.rawValue <= AVSpeechSynthesisVoiceQuality.default.rawValue && !isSiri(v)
    }

    // MARK: - rendering

    /// Renders (or loads) the words for a voice; `done` gets each new sample bank.
    /// `again`: render even if a cached copy exists (after changing the system voice).
    func prepare(voiceID: String?, again: Bool = false, done: @escaping @MainActor (SampleBank) -> Void) {
        generation += 1
        let gen = generation
        onBank = done
        synth = nil
        if let v = Self.namedVoice(voiceID) {
            let file = Self.cacheFile("voice:" + v.identifier)
            if !again, let words = Self.load(file), words.count == CueWord.allCases.count {
                finish(words, gen: gen)
                return
            }
            renderNamed(v, gen: gen) { [weak self] words in
                guard let self, gen == self.generation else { return }
                if words.allSatisfy({ $0.count > 1 }) { Self.store(words, to: file) }
                self.finish(words, gen: gen)
            }
            return
        }
        // Siri: the system voice. Its cache follows the system voice settings.
        let signature = SystemVoice.signature()
        let file = Self.cacheFile("system:" + signature)
        if !again, !signature.isEmpty, let words = Self.load(file), words.count == CueWord.allCases.count {
            finish(words, gen: gen)
            return
        }
        let texts = CueWord.allCases.map(\.text)
        Task {
            let words = await Task.detached(priority: .userInitiated) { SystemVoice.render(texts) }.value
            guard gen == self.generation else { return }
            if words.contains(where: { $0.count > 1 }) {
                if words.allSatisfy({ $0.count > 1 }) { Self.store(words, to: file) }
                self.finish(words, gen: gen)
                return
            }
            // `say` gave nothing: speak with the best named voice instead
            guard let v = Self.bestNamedVoice() else {
                self.problem = "No English voice is installed. Add one in System Settings › Accessibility › Read & Speak."
                return
            }
            self.renderNamed(v, gen: gen) { [weak self] w in
                guard let self, gen == self.generation else { return }
                self.finish(w, gen: gen)
                self.problem = "Drumless couldn't speak with the system voice, so it uses \(v.name). Choose a Siri voice in System Settings › Accessibility › Read & Speak, then press Update words."
            }
        }
    }

    /// Each word with a named voice through `AVSpeechSynthesizer`; a word that comes back silent
    /// is tried once more with `say -v`.
    private func renderNamed(_ v: AVSpeechSynthesisVoice, gen: Int, done: @escaping @MainActor ([[Float]]) -> Void) {
        let s = AVSpeechSynthesizer()
        synth = s
        var words: [[Float]] = []
        let texts = CueWord.allCases.map(\.text)
        func next() {
            guard gen == generation else { return }
            guard words.count < texts.count else {
                synth = nil
                let missing = words.indices.filter { words[$0].count <= 1 }
                guard !missing.isEmpty else { done(words); return }
                let name = v.name
                let rendered = words
                Task {
                    let fixed = await Task.detached(priority: .userInitiated) { () -> [[Float]] in
                        var w = rendered
                        for i in missing { if let r = SystemVoice.render(texts[i], voice: name) { w[i] = r } }
                        return w
                    }.value
                    done(fixed)
                }
                return
            }
            let u = AVSpeechUtterance(string: texts[words.count])
            u.voice = v
            u.rate = 0.52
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

    private func finish(_ words: [[Float]], gen: Int) {
        guard gen == generation else { return }
        // your own recordings replace the spoken words
        let own = CueRecordings.load()
        raw = words.enumerated().map { i, w in i < own.count && own[i].count > 1 ? own[i] : w }
        isReady = true
        problem = raw.allSatisfy({ $0.count <= 1 }) ? "The voice gave no sound. Choose another voice, or press Update words." : nil
        fittedBPM = nil
        refit()
    }

    /// Your recordings changed: use them (or the voice again) from now on.
    func reloadRecordings(voiceID: String?) {
        if let done = onBank { prepare(voiceID: voiceID, done: done) }
    }

    // MARK: - fitting

    /// Fits the words to `bpm` (in the background) unless they already fit a tempo within 3 %.
    /// `done` gets the new sample bank, after `timing` has changed.
    func fit(bpm: Double, done: @escaping @MainActor (SampleBank) -> Void) {
        guard bpm.isFinite, bpm >= 30, bpm <= 320 else { return }
        onBank = done
        wantedBPM = bpm
        if let f = fittedBPM, abs(f - bpm) / bpm < 0.03 { return }
        refit()
    }

    private func refit() {
        guard isReady, !raw.isEmpty, !fitting else { return }
        fitting = true
        let bpm = wantedBPM, words = raw, gen = generation
        Task {
            let f = await Task.detached(priority: .userInitiated) { CueFitting.fit(words, beat: 60 / bpm) }.value
            self.fitting = false
            // new words arrived while fitting: fit those instead
            guard gen == self.generation else { self.refit(); return }
            self.fittedBPM = bpm
            self.timing = f.timing
            self.onBank?(SampleBank(name: "cues", samples: f.words))
            // the tempo moved on while fitting
            if abs(self.wantedBPM - bpm) / bpm >= 0.03 { self.refit() }
        }
    }

    // MARK: - samples and cache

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

    private static func cacheFile(_ key: String) -> URL {
        AppPaths.caches("Cues").appendingPathComponent(fileName(key))
    }

    nonisolated static func fileName(_ key: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in key.utf8 { h ^= UInt64(b); h = h &* 0x100_0000_01b3 }
        return String(format: "%016llx-v3.f32", h)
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

/// The system voice through `/usr/bin/say`, the one way to speak with a Siri voice.
enum SystemVoice {
    /// What the system voice is set to, from its settings, for the cache: changes when you pick
    /// another voice. Empty if the settings can't be read (then the words are rendered again on
    /// every launch).
    nonisolated static func signature() -> String {
        let reads: [(String, String)] = [
            ("com.apple.Accessibility", "SpokenContentDefaultVoiceSelectionsByLanguage"),
            ("com.apple.speech.voice.prefs", "SelectedVoiceName"),
            ("com.apple.speech.voice.prefs", "SelectedVoiceID"),
            ("com.apple.speech.voice.prefs", "SystemTTSLanguage"),
        ]
        return reads.compactMap { domain, key in
            UserDefaults(suiteName: domain)?.object(forKey: key).map { "\(key)=\($0)" }
        }.joined(separator: ";")
    }

    /// Each text spoken by the system voice (several at once), conditioned; `[0]` where `say` failed.
    nonisolated static func render(_ texts: [String]) -> [[Float]] {
        let out = Words(count: texts.count)
        DispatchQueue.concurrentPerform(iterations: texts.count) { i in
            out.set(i, render(texts[i], voice: nil) ?? [0])
        }
        return out.all
    }

    /// Results written from several threads.
    private final class Words: @unchecked Sendable {
        private let lock = NSLock()
        private var words: [[Float]]
        init(count: Int) { words = Array(repeating: [0], count: count) }
        func set(_ i: Int, _ w: [Float]) { lock.lock(); words[i] = w; lock.unlock() }
        var all: [[Float]] { lock.lock(); defer { lock.unlock() }; return words }
    }

    /// One text spoken with `say` (the system voice when `voice` is nil), at 44.1 kHz mono and
    /// conditioned. Nil if `say` failed or took more than 15 s.
    nonisolated static func render(_ text: String, voice: String?) -> [Float]? {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("DrumlessSay-" + UUID().uuidString, isDirectory: true)
        guard (try? fm.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return nil }
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("word.aiff")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = (voice.map { ["-v", $0] } ?? []) + ["-o", file.path, text]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in finished.signal() }
        do { try p.run() } catch { return nil }
        if finished.wait(timeout: .now() + 15) == .timedOut { p.terminate(); return nil }
        guard p.terminationStatus == 0, let pcm = try? AudioFileLoader.load(file, maxSeconds: 4) else { return nil }
        let mono = (0..<pcm.count).map { 0.5 * (pcm.left[$0] + pcm.right[$0]) }
        let w = CueVoice.condition(mono, rate: Spec.sampleRate)
        return w.count > 1 ? w : nil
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
