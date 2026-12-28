import Foundation

/// What a MIDI message can do in Drumless.
public enum MIDIAction: String, Codable, CaseIterable, Sendable, Identifiable {
    case playPause, restart, previousSong, nextSong, skipBack, skipForward, tapTempo, clickOnOff, drumsOnOff, loopOnOff,
         skipIntro, nextSection, previousSection, beatOneHere, halfTime, doubleTime, cuesOnOff
    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .playPause: return "Play or pause"
        case .restart: return "Restart song"
        case .previousSong: return "Previous song"
        case .nextSong: return "Next song"
        case .skipBack: return "Back (Settings › Playback sets how far)"
        case .skipForward: return "Forward (Settings › Playback sets how far)"
        case .tapTempo: return "Tap tempo"
        case .clickOnOff: return "Click on or off"
        case .drumsOnOff: return "Original drums on or off"
        case .loopOnOff: return "Loop on or off"
        case .skipIntro: return "Skip intro"
        case .nextSection: return "Next section"
        case .previousSection: return "Previous section"
        case .beatOneHere: return "Beat 1 here"
        case .halfTime: return "Half time"
        case .doubleTime: return "Double time"
        case .cuesOnOff: return "Callouts on or off"
        }
    }
}

/// A MIDI 1.0 channel message.
public struct MIDIMessage: Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case note, controlChange, programChange }
    public var kind: Kind
    /// 0…15
    public var channel: Int
    /// Note, controller or program number.
    public var number: Int
    /// Velocity or controller value (0 for program change).
    public var value: Int
    public init(kind: Kind, channel: Int, number: Int, value: Int) { self.kind = kind; self.channel = channel; self.number = number; self.value = value }

    /// From MIDI bytes (status first). Note on with velocity 0 is a note off and is ignored, as are
    /// note offs, so a pad fires once per hit.
    public static func parse(_ b: [UInt8]) -> MIDIMessage? {
        guard let st = b.first, st & 0x80 != 0 else { return nil }
        let ch = Int(st & 0x0F)
        switch st & 0xF0 {
        case 0x90 where b.count >= 3 && b[2] > 0: return MIDIMessage(kind: .note, channel: ch, number: Int(b[1] & 0x7F), value: Int(b[2] & 0x7F))
        case 0xB0 where b.count >= 3: return MIDIMessage(kind: .controlChange, channel: ch, number: Int(b[1] & 0x7F), value: Int(b[2] & 0x7F))
        case 0xC0 where b.count >= 2: return MIDIMessage(kind: .programChange, channel: ch, number: Int(b[1] & 0x7F), value: 0)
        default: return nil
        }
    }

    /// From a 32-bit Universal MIDI Packet word of message type 2 (MIDI 1.0 channel voice).
    public static func parse(ump w: UInt32) -> MIDIMessage? {
        guard (w >> 28) == 0x2 else { return nil }
        return parse([UInt8((w >> 16) & 0xFF), UInt8((w >> 8) & 0x7F), UInt8(w & 0x7F)])
    }
}

/// Which message triggers an action. A control change triggers when its value crosses 64
/// upward (a foot switch pressed), so a pedal fires once per press.
public struct MIDIBinding: Codable, Equatable, Hashable, Sendable {
    public var kind: MIDIMessage.Kind
    public var channel: Int
    public var number: Int
    public init(kind: MIDIMessage.Kind, channel: Int, number: Int) { self.kind = kind; self.channel = channel; self.number = number }
    public init(_ m: MIDIMessage) { self.init(kind: m.kind, channel: m.channel, number: m.number) }
    public var label: String {
        switch kind {
        case .note: return "Note \(number), channel \(channel + 1)"
        case .controlChange: return "Controller \(number), channel \(channel + 1)"
        case .programChange: return "Program \(number + 1), channel \(channel + 1)"
        }
    }
}

/// Bindings, learning and matching. Not thread-safe: use it from one thread (the main thread).
public final class MIDIControl {
    public private(set) var bindings: [MIDIAction: MIDIBinding] = [:]
    /// The action waiting for its message ("Learn").
    public private(set) var learning: MIDIAction?
    private var lastCC: [MIDIBinding: Int] = [:]

    public init(bindings: [MIDIAction: MIDIBinding] = [:]) { self.bindings = bindings }

    public func learn(_ a: MIDIAction?) { learning = a }
    public func clear(_ a: MIDIAction) { bindings[a] = nil }
    public func set(_ a: MIDIAction, _ b: MIDIBinding) {
        for (k, v) in bindings where v == b { bindings[k] = nil }   // one message, one action
        bindings[a] = b
    }

    public enum Outcome: Equatable { case learned(MIDIAction, MIDIBinding), action(MIDIAction), none }

    public func handle(_ m: MIDIMessage) -> Outcome {
        let b = MIDIBinding(m)
        var pressed = true
        if m.kind == .controlChange {
            let prev = lastCC[b] ?? 0
            lastCC[b] = m.value
            pressed = m.value >= 64 && prev < 64
        }
        if let a = learning {
            guard pressed else { return .none }
            learning = nil
            set(a, b)
            return .learned(a, b)
        }
        guard pressed, let a = bindings.first(where: { $0.value == b })?.key else { return .none }
        return .action(a)
    }

    /// For saving.
    public var encodedBindings: [String: MIDIBinding] { Dictionary(uniqueKeysWithValues: bindings.map { ($0.key.rawValue, $0.value) }) }
    public static func decode(_ d: [String: MIDIBinding]) -> [MIDIAction: MIDIBinding] {
        var out: [MIDIAction: MIDIBinding] = [:]
        for (k, v) in d { if let a = MIDIAction(rawValue: k) { out[a] = v } }
        return out
    }
}
