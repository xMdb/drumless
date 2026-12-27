import AudioToolbox
import AVFoundation
import CoreAudio
import DrumlessCore
import Foundation

/// The click and spoken cues on their own output: a second audio engine on the chosen device,
/// playing on the chosen pair of channels (for example 3/4 of an audio interface, so the click goes
/// only to your headphone mix). It follows the music output's published timeline, so the two stay
/// in step even on separate devices.
final class ClickOutput {
    struct Target: Codable, Equatable, Hashable {
        /// Core Audio device UID; nil = the Mac's current output device.
        var deviceUID: String?
        /// First of the two channels, counted from 0 (0 = channels 1/2, 2 = channels 3/4).
        var firstChannel: Int
    }

    enum Failure: LocalizedError {
        case deviceGone, tooFewChannels(Int), coreAudio(OSStatus)
        var errorDescription: String? {
            switch self {
            case .deviceGone: return "The click's output device isn't connected."
            case .tooFewChannels(let n): return "That device has only \(n) output channels."
            case .coreAudio(let e): return "The click output couldn't start (Core Audio error \(e))."
            }
        }
    }

    private let engine = AVAudioEngine()
    private var node: AVAudioSourceNode!
    let renderer: FollowerClickRenderer
    private(set) var target: Target?
    /// Called on the main thread when the device went away and the output couldn't restart.
    var onLost: (() -> Void)?
    private var configObserver: NSObjectProtocol?

    init(shared: RenderShared) {
        renderer = FollowerClickRenderer(shared: shared)
        let fr = renderer
        let format = AVAudioFormat(standardFormatWithSampleRate: Spec.sampleRate, channels: 2)!
        node = AVAudioSourceNode(format: format) { isSilence, ts, frameCount, abl -> OSStatus in
            let (l, r) = PlaybackEngine.channels(abl)
            if let l = l { isSilence.pointee = ObjCBool(fr.render(l: l, r: r, frames: Int(frameCount), hostSeconds: HostClock.seconds(ts))) }
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        // the device changed (unplugged, new sample rate, channels changed): the engine has
        // stopped; start it again on the same target, or report the device as gone
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, let t = self.target else { return }
            do { try self.start(t) } catch { self.target = nil; self.onLost?() }
        }
    }

    deinit {
        if let o = configObserver { NotificationCenter.default.removeObserver(o) }
        engine.stop()
    }

    func start(_ t: Target) throws {
        engine.stop()
        let device: AudioOutputDevice
        if let uid = t.deviceUID {
            guard let d = AudioOutputDevice.find(uid: uid) else { throw Failure.deviceGone }
            device = d
        } else {
            let id = try AudioObjectID.defaultOutputDevice()
            guard let d = AudioOutputDevice.all().first(where: { $0.id == id }) else { throw Failure.deviceGone }
            device = d
        }
        guard let unit = engine.outputNode.audioUnit else { throw Failure.coreAudio(-1) }
        var id = device.id
        var err = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard err == noErr else { throw Failure.coreAudio(err) }
        // two channels into the output unit, at the device's rate (the mixer converts from 44.1 kHz)
        let hw = engine.outputNode.outputFormat(forBus: 0)
        let deviceChannels = max(Int(hw.channelCount), device.channels)
        guard deviceChannels >= t.firstChannel + 2 else { throw Failure.tooFewChannels(deviceChannels) }
        engine.disconnectNodeOutput(engine.mainMixerNode)
        if let f = AVAudioFormat(standardFormatWithSampleRate: hw.sampleRate > 0 ? hw.sampleRate : Spec.sampleRate, channels: 2) {
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: f)
        }
        // one entry per device channel: which of our two channels it plays (-1: nothing)
        var map = [Int32](repeating: -1, count: deviceChannels)
        map[t.firstChannel] = 0
        map[t.firstChannel + 1] = 1
        err = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Global, 0,
                                   &map, UInt32(map.count * MemoryLayout<Int32>.size))
        guard err == noErr else { throw Failure.coreAudio(err) }
        engine.prepare()
        try engine.start()
        renderer.ownLatency.store(engine.outputNode.presentationLatency)
        target = t
    }

    func stop() {
        engine.stop()
        target = nil
    }
}
