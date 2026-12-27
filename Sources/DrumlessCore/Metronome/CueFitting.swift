import Foundation

/// Pitch-kept time scaling of speech (WSOLA: waveform-similarity overlap-add). Frames of 20 ms
/// are taken from the input at a stretched hop and joined where the waveforms line up best, so
/// a spoken "seven" can be made shorter without sounding higher.
public enum TimeStretch {
    /// `x` scaled to about `ratio` times its length (0.4 to 1; 1 returns it unchanged).
    public static func wsola(_ x: [Float], ratio: Double, sampleRate: Double = Spec.sampleRate) -> [Float] {
        guard ratio < 0.999, x.count > 0 else { return x }
        let r = max(0.4, ratio)
        let N = max(64, Int(0.02 * sampleRate))            // frame
        let Hs = N / 2                                      // synthesis hop
        let Ha = Double(Hs) / r                             // analysis hop
        let search = Int(0.005 * sampleRate)                // ± 5 ms to find the best join
        guard x.count > N + 2 * search else {
            // too short to scale by frames: drop samples evenly
            let n = max(1, Int(Double(x.count) * r))
            return (0..<n).map { x[min(x.count - 1, Int(Double($0) / r))] }
        }
        let outCount = Int(Double(x.count) * r) + N
        var y = [Float](repeating: 0, count: outCount)
        var wsum = [Float](repeating: 0, count: outCount)
        let win = (0..<N).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(N))) }
        func sample(_ i: Int) -> Float { i >= 0 && i < x.count ? x[i] : 0 }
        var prev = 0        // input position of the previous frame
        var k = 0
        while true {
            let out = k * Hs
            if out >= outCount - N { break }
            let ideal = Int((Double(k) * Ha).rounded())
            if ideal >= x.count { break }
            var pos = ideal
            if k > 0 {
                // the natural continuation of the previous frame, and the candidate most like it
                let natural = prev + Hs
                var best = -Float.infinity
                for d in -search...search {
                    let c = ideal + d
                    if c < 0 || c + N > x.count { continue }
                    var s: Float = 0
                    var i = 0
                    while i < N { s += sample(natural + i) * x[c + i]; i += 4 }   // every 4th sample is plenty
                    if s > best { best = s; pos = c }
                }
            }
            for i in 0..<N where out + i < outCount {
                y[out + i] += sample(pos + i) * win[i]
                wsum[out + i] += win[i]
            }
            prev = pos
            k += 1
        }
        let n = min(outCount, Int(Double(x.count) * r))
        return (0..<n).map { wsum[$0] > 1e-3 ? y[$0] / wsum[$0] : y[$0] }
    }
}

/// Spoken cue words fitted to a tempo, so every word is heard exactly on its beat:
/// - a word is heard where its vowel starts (its "perceptual centre"), not where its first
///   consonant does, so each word is placed that much early (`leads`);
/// - a word longer than its beat is made shorter (pitch kept), so counts never run into the
///   next beat and a count-in stays even.
public enum CueFitting {
    /// Where a word is heard, in samples from its start: the first 5 ms window whose level
    /// reaches 30 % of the word's loudest window.
    public static func onset(_ w: [Float], sampleRate: Double = Spec.sampleRate) -> Int {
        let win = max(1, Int(0.005 * sampleRate))
        guard w.count > win else { return 0 }
        var levels: [Float] = []
        var i = 0
        while i + win <= w.count {
            var s: Float = 0
            for j in i..<(i + win) { s += w[j] * w[j] }
            levels.append((s / Float(win)).squareRoot())
            i += win
        }
        guard let peak = levels.max(), peak > 0 else { return 0 }
        let k = levels.firstIndex { $0 >= 0.3 * peak } ?? 0
        return min(k * win, Int(maxLead * sampleRate))
    }

    /// The most a word starts before its beat (seconds).
    public static let maxLead = 0.15

    /// The beat length the words are fitted to: a fast part of the click (the 20th percentile
    /// of its beat lengths), nil with too few beats.
    public static func typicalBeat(_ beats: [Double]) -> Double? {
        guard beats.count >= 2 else { return nil }
        let d = zip(beats.dropFirst(), beats).map { $0 - $1 }.filter { $0 > 0.12 && $0 < 3 }.sorted()
        guard !d.isEmpty else { return nil }
        return d[min(d.count - 1, d.count / 5)]
    }

    public struct Fitted: Sendable {
        public var words: [[Float]]
        /// Seconds from each word's start to where it is heard.
        public var leads: [Double]
        /// Seconds each word lasts after it is heard.
        public var lengths: [Double]
        /// The timings, for `CueBuilder`.
        public var timing: CueBuilder.Timing { CueBuilder.Timing(lengths: lengths, leads: leads) }
    }

    /// Fits words (index = `CueWord.rawValue`) to beats of `beat` seconds. A count must end
    /// before the next word's sample starts (that word starts early by its lead), with a little
    /// gap; a name has its two beats (`CueBuilder.nameBeats`) the same way. A longer word is
    /// shortened, down to 55 % of its length (shorter sounds rushed). At a tempo where even that
    /// doesn't fit, `CueBuilder` leaves out the count the word would run into.
    public static func fit(_ words: [[Float]], beat: Double, sampleRate: Double = Spec.sampleRate) -> Fitted {
        var out = Fitted(words: [], leads: [], lengths: [])
        let onsets = words.map { onset($0, sampleRate: sampleRate) }
        // the next word may start this much before its beat
        let nextLead = Double(onsets.max() ?? 0) / sampleRate
        let gap = 0.015
        for (i, w) in words.enumerated() {
            let isCount = i <= CueWord.twelve.rawValue
            let span = isCount ? beat : Double(CueBuilder.nameBeats) * beat
            let room = max(0.3 * span, 0.94 * span - nextLead - gap)
            let on = onsets[i]
            let heard = Double(w.count - on) / sampleRate
            var x = w
            var ratio = 1.0
            if beat > 0, heard > room { ratio = max(0.55, room / heard); x = TimeStretch.wsola(w, ratio: ratio, sampleRate: sampleRate) }
            let on2 = ratio < 1 ? onset(x, sampleRate: sampleRate) : on
            out.words.append(x)
            out.leads.append(Double(on2) / sampleRate)
            out.lengths.append(Double(x.count - on2) / sampleRate)
        }
        return out
    }
}
