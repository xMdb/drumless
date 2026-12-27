import Foundation

/// Spoken counts and section cues, like the guide track bands run from Ableton Live or the
/// Playback app: a voice names the next section on beat 1 of the bar before it, then counts
/// that bar's last beats with the click ("Chorus · three, four"), and counts you in ("one, two,
/// three, four").
public struct CueSettings: Codable, Equatable, Sendable {
    /// Cues on or off.
    public var enabled = false
    /// Count the count-in bar out loud.
    public var countIn = true
    /// Name each section in the bar before it starts.
    public var sections = true
    /// After the section name, count the end of that bar ("Chorus · three, four").
    public var countAfterName = true
    /// How many bars before a section its name is spoken (1 or 2).
    public var leadBars = 1
    /// Speak "tempo change" in the bar before the tempo changes.
    public var tempoChanges = true
    /// System voice identifier (nil: the default voice).
    public var voiceID: String? = nil
    public init() {}

    enum CodingKeys: String, CodingKey { case enabled, countIn, sections, countAfterName, leadBars, tempoChanges, voiceID }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        countIn = try c.decodeIfPresent(Bool.self, forKey: .countIn) ?? true
        sections = try c.decodeIfPresent(Bool.self, forKey: .sections) ?? true
        countAfterName = try c.decodeIfPresent(Bool.self, forKey: .countAfterName) ?? true
        leadBars = min(2, max(1, try c.decodeIfPresent(Int.self, forKey: .leadBars) ?? 1))
        tempoChanges = try c.decodeIfPresent(Bool.self, forKey: .tempoChanges) ?? true
        voiceID = try c.decodeIfPresent(String.self, forKey: .voiceID)
    }
}

/// The words the cue voice says. The raw value is the text spoken.
public enum CueWord: Int, CaseIterable, Sendable {
    case one = 0, two, three, four, five, six, seven, eight, nine, ten, eleven, twelve
    case intro, verse, preChorus, chorus, bridge, solo, instrumental, breakdown, interlude, outro, ending, part, tempoChange

    public var text: String {
        switch self {
        case .one: return "One"
        case .two: return "Two"
        case .three: return "Three"
        case .four: return "Four"
        case .five: return "Five"
        case .six: return "Six"
        case .seven: return "Seven"
        case .eight: return "Eight"
        case .nine: return "Nine"
        case .ten: return "Ten"
        case .eleven: return "Eleven"
        case .twelve: return "Twelve"
        case .intro: return "Intro"
        case .verse: return "Verse"
        case .preChorus: return "Pre-chorus"
        case .chorus: return "Chorus"
        case .bridge: return "Bridge"
        case .solo: return "Solo"
        case .instrumental: return "Instrumental"
        case .breakdown: return "Breakdown"
        case .interlude: return "Interlude"
        case .outro: return "Outro"
        case .ending: return "Ending"
        case .part: return "Next part"
        case .tempoChange: return "Tempo change"
        }
    }

    /// The count word for beat `n` (1-based) of a bar.
    public static func count(_ n: Int) -> CueWord? { n >= 1 && n <= 12 ? CueWord(rawValue: n - 1) : nil }

    /// The word a recording's file name stands for: "3.wav", "three.aif", "03 Three.m4a",
    /// "Pre-chorus.wav", "pre_chorus.wav", "tempo change.wav" and so on (case and separators
    /// don't matter, a leading track number is ignored when a word follows it).
    public static func match(fileName: String) -> CueWord? {
        var base = (fileName as NSString).deletingPathExtension.lowercased()
        base = String(base.map { $0.isLetter || $0.isNumber ? $0 : " " })
        var parts = base.split(separator: " ").map(String.init)
        guard !parts.isEmpty else { return nil }
        if parts.count > 1, Int(parts[0]) != nil { parts.removeFirst() }   // "03 three"
        let key = parts.joined()
        if let n = Int(key) { return count(n) }
        let aliases: [String: CueWord] = ["prechorus": .preChorus, "pre": .preChorus, "nextpart": .part, "part": .part,
                                          "tempochange": .tempoChange, "tempo": .tempoChange, "change": .tempoChange,
                                          "inst": .instrumental, "break": .breakdown, "end": .ending]
        if let w = aliases[key] { return w }
        return allCases.first { $0.text.lowercased().filter { $0.isLetter } == key }
    }
}
