@_exported import Foundation
@_exported import CoreAudio
public typealias AVAudioFrameCount = UInt32
public typealias AVAudioFramePosition = Int64
public typealias AVAudioChannelCount = UInt32
open class AVAudioFormat: NSObject {
    public init?(standardFormatWithSampleRate: Double, channels: AVAudioChannelCount) { super.init() }
    open var sampleRate: Double { 44100 }
    open var channelCount: AVAudioChannelCount { 2 }
}
open class AVAudioNode: NSObject { open func outputFormat(forBus bus: Int) -> AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)! } }
public typealias AVAudioSourceNodeRenderBlock = (UnsafeMutablePointer<ObjCBool>, UnsafePointer<AudioTimeStamp>, AVAudioFrameCount, UnsafeMutablePointer<AudioBufferList>) -> OSStatus
open class AVAudioSourceNode: AVAudioNode { public init(format: AVAudioFormat, renderBlock: @escaping AVAudioSourceNodeRenderBlock) {} }
open class AVAudioMixerNode: AVAudioNode {}
open class AUAudioUnit: NSObject { open var latency: TimeInterval { 0 } }
open class AVAudioUnit: AVAudioNode { open var auAudioUnit: AUAudioUnit { AUAudioUnit() } }
open class AVAudioUnitEffect: AVAudioUnit { open var bypass: Bool = false }
open class AVAudioUnitTimePitch: AVAudioUnitEffect { open var rate: Float = 1; open var pitch: Float = 0; open var overlap: Float = 8 }
open class AVAudioEngine: NSObject {
    open func attach(_ node: AVAudioNode) {}
    open func connect(_ node1: AVAudioNode, to node2: AVAudioNode, format: AVAudioFormat?) {}
    open var mainMixerNode: AVAudioMixerNode { AVAudioMixerNode() }
    open func prepare() {}
    open func start() throws {}
    open func stop() {}
    open var isRunning: Bool { false }
    open var outputNode: AVAudioOutputNode { AVAudioOutputNode() }
    open func disconnectNodeOutput(_ node: AVAudioNode) {}
}
open class AVAudioIONode: AVAudioNode {
    open var presentationLatency: TimeInterval { 0 }
    open var audioUnit: AudioUnit? { nil }
    open var auAudioUnit: AUAudioUnit { AUAudioUnit() }
}
open class AVAudioOutputNode: AVAudioIONode {}
extension Notification.Name { public static let AVAudioEngineConfigurationChange = Notification.Name("x") }
open class AVAudioBuffer: NSObject {
    open var format: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1)! }
}
open class AVAudioPCMBuffer: AVAudioBuffer {
    public init?(pcmFormat: AVAudioFormat, frameCapacity: AVAudioFrameCount) { super.init() }
    open var frameLength: AVAudioFrameCount = 0
    open var floatChannelData: UnsafePointer<UnsafeMutablePointer<Float>>? { nil }
    open var int16ChannelData: UnsafePointer<UnsafeMutablePointer<Int16>>? { nil }
}
open class AVSpeechSynthesisVoice: NSObject {
    public init?(identifier: String) { super.init() }
    public init?(language: String?) { super.init() }
    open class func speechVoices() -> [AVSpeechSynthesisVoice] { [] }
    open var identifier: String { "" }
    open var name: String { "" }
    open var language: String { "" }
    open var quality: AVSpeechSynthesisVoiceQuality { .default }
    public struct Traits: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }
        public static let isNoveltyVoice = Traits(rawValue: 1), isPersonalVoice = Traits(rawValue: 2)
    }
    open var voiceTraits: Traits { [] }
}
public enum AVSpeechSynthesisVoiceQuality: Int, Sendable { case `default` = 1, enhanced, premium }
open class AVSpeechUtterance: NSObject {
    public init(string: String) { super.init() }
    open var voice: AVSpeechSynthesisVoice?
    open var rate: Float = 0.5
    open var volume: Float = 1
}
open class AVSpeechSynthesizer: NSObject {
    public override init() { super.init() }
    public typealias BufferCallback = (AVAudioBuffer) -> Void
    open func write(_ utterance: AVSpeechUtterance, toBufferCallback bufferCallback: @escaping BufferCallback) {}
}
open class AVAudioFile: NSObject {
    public init(forReading: URL) throws { super.init() }
    open var processingFormat: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: 1, channels: 2)! }
    open var length: AVAudioFramePosition { 0 }
    open var framePosition: AVAudioFramePosition = 0
    open func read(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws {}
}
open class AVAsset: NSObject {
    public func load<T>(_ property: AVAsyncProperty<AVAsset, T>) async throws -> T { fatalError() }
}
public struct AVAsyncProperty<Root, Value> {}
extension AVAsyncProperty where Root == AVAsset, Value == Bool { public static var hasProtectedContent: AVAsyncProperty<AVAsset, Bool> { .init() } }
open class AVURLAsset: AVAsset { public init(url: URL, options: [String: Any]? = nil) {} }
