import DrumlessCore
import Foundation

/// Cue words you recorded yourself (your own voice, or a guide-track pack), used instead of the
/// Mac's speech. Import a folder of audio files named after the words ("1.wav" … "12.wav" or
/// "one.wav", "chorus.wav", "pre-chorus.wav", "tempo change.wav"); each is trimmed, levelled
/// and kept in Application Support/Drumless, so the folder isn't needed afterwards.
enum CueRecordings {
    private static var file: URL { AppPaths.support().appendingPathComponent("Cue recordings-v1.f32") }
    /// Longest recording taken for one word.
    static let maxSeconds = 3.0

    /// The recorded words (index = `CueWord.rawValue`; a missing word is `[0]`), or [] if none.
    static func load() -> [[Float]] {
        guard let w = CueVoice.load(file), w.count == CueWord.allCases.count else { return [] }
        return w
    }

    /// Which words have a recording.
    static func recordedWords() -> [CueWord] {
        let w = load()
        return CueWord.allCases.filter { $0.rawValue < w.count && w[$0.rawValue].count > 1 }
    }

    struct Result {
        var matched: [CueWord] = []
        /// Audio files whose names match no word.
        var unmatched: [String] = []
        /// Files that couldn't be read.
        var failed: [String] = []
    }

    /// Reads a folder's audio files into recordings (adding to, or replacing, those you have).
    static func importFolder(_ folder: URL) -> Result {
        var result = Result()
        var words = load()
        if words.count != CueWord.allCases.count { words = Array(repeating: [0], count: CueWord.allCases.count) }
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        for name in names where FolderLibrary.audioExtensions.contains((name as NSString).pathExtension.lowercased()) {
            guard let w = CueWord.match(fileName: name) else { result.unmatched.append(name); continue }
            let url = folder.appendingPathComponent(name)
            // a word is short: anything over 20 MB isn't one
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            guard size > 0, size < 20 << 20, let pcm = try? TrackLoader.decode(url) else { result.failed.append(name); continue }
            let n = min(pcm.count, Int(maxSeconds * Spec.sampleRate))
            let mono = (0..<n).map { 0.5 * (pcm.left[$0] + pcm.right[$0]) }
            let c = CueVoice.condition(mono, rate: Spec.sampleRate)
            guard c.count > 1 else { result.failed.append(name); continue }
            words[w.rawValue] = c
            if !result.matched.contains(w) { result.matched.append(w) }
        }
        if !result.matched.isEmpty { CueVoice.store(words, to: file) }
        return result
    }

    /// Removes your recordings (the Mac's voice speaks every word again).
    static func clear() { try? FileManager.default.removeItem(at: file) }
}
