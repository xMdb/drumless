import Combine
import CoreMIDI
import DrumlessCore
import Foundation

/// MIDI control: listens to every MIDI source (foot switches, pads, keyboards, e-kits) and turns
/// bound messages into actions. The CoreMIDI callback runs on its own thread; actions and
/// learning go to the main thread with the message's own timestamp (so tap tempo stays exact).
@MainActor
final class MIDIInput: ObservableObject {
    @Published private(set) var sources: [String] = []
    @Published private(set) var bindings: [MIDIAction: MIDIBinding] = [:]
    @Published private(set) var learning: MIDIAction?
    @Published private(set) var lastMessage: String?
    @Published var enabled = false { didSet { if enabled != oldValue { enabled ? start() : stop(); UserDefaults.standard.set(enabled, forKey: "midiEnabled") } } }
    /// Called on the main thread: the action and the message time (seconds of system uptime).
    var onAction: ((MIDIAction, Double) -> Void)?

    private let control: MIDIControl
    private let store = JSONFileStore<[String: MIDIBinding]>(url: AppPaths.support().appendingPathComponent("midi.json"), empty: [:])
    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private var running = false

    init() {
        control = MIDIControl(bindings: MIDIControl.decode(store.read { $0 }))
        bindings = control.bindings
        enabled = UserDefaults.standard.bool(forKey: "midiEnabled")
        if enabled { start() }
    }

    func learn(_ a: MIDIAction?) { control.learn(a); learning = a }
    func clear(_ a: MIDIAction) { control.clear(a); saveBindings() }

    private func saveBindings() {
        bindings = control.bindings
        let enc = control.encodedBindings
        store.update { $0 = enc }
    }

    private func start() {
        guard !running else { return }
        let notify: MIDINotifyBlock = { [weak self] n in
            if n.pointee.messageID == .msgSetupChanged {
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.connectSources() } }
            }
        }
        guard MIDIClientCreateWithBlock("Drumless" as CFString, &client, notify) == noErr else { lastMessage = "MIDI isn't available."; return }
        let receive: MIDIReceiveBlock = { [weak self] list, _ in
            var got: [(MIDIMessage, Double)] = []
            for packet in list.unsafeSequence() {
                let n = Int(packet.pointee.wordCount)
                let ts = packet.pointee.timeStamp
                let t = ts == 0 ? HostClock.now : HostClock.seconds(ts)
                withUnsafeBytes(of: packet.pointee.words) { raw in
                    let words = raw.bindMemory(to: UInt32.self)
                    for i in 0..<min(n, words.count) { if let m = MIDIMessage.parse(ump: words[i]) { got.append((m, t)) } }
                }
            }
            guard !got.isEmpty else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { for (m, t) in got { self?.received(m, at: t) } } }
        }
        guard MIDIInputPortCreateWithProtocol(client, "Drumless input" as CFString, ._1_0, &port, receive) == noErr else {
            lastMessage = "MIDI input couldn't start."; MIDIClientDispose(client); return
        }
        running = true
        connectSources()
    }

    private func stop() {
        guard running else { return }
        MIDIPortDispose(port)
        MIDIClientDispose(client)
        running = false
        sources = []
    }

    private func connectSources() {
        guard running else { return }
        var names: [String] = []
        for i in 0..<MIDIGetNumberOfSources() {
            let src = MIDIGetSource(i)
            _ = MIDIPortConnectSource(port, src, nil)   // connecting twice is harmless
            var name: Unmanaged<CFString>?
            if MIDIObjectGetStringProperty(src, kMIDIPropertyDisplayName, &name) == noErr, let n = name?.takeRetainedValue() {
                names.append(n as String)
            }
        }
        sources = names
    }

    private func received(_ m: MIDIMessage, at t: Double) {
        switch control.handle(m) {
        case .learned(let a, let b):
            learning = nil
            lastMessage = "\(a.name): \(b.label)"
            saveBindings()
        case .action(let a):
            onAction?(a, t)
        case .none:
            lastMessage = MIDIBinding(m).label
        }
    }
}
