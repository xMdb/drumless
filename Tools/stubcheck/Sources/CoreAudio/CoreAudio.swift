import Foundation
public typealias CFDictionary = NSDictionary
public typealias CFString = NSString
public typealias OSStatus = Int32
public var noErr: OSStatus { 0 }
public typealias AudioObjectID = UInt32
public typealias AudioDeviceID = AudioObjectID
public typealias AUAudioObjectID = AudioObjectID
public typealias AudioObjectPropertySelector = UInt32
public typealias AudioObjectPropertyScope = UInt32
public typealias AudioObjectPropertyElement = UInt32
public typealias AudioFormatID = UInt32
public typealias AudioFormatFlags = UInt32
public struct AudioObjectPropertyAddress {
    public var mSelector: AudioObjectPropertySelector; public var mScope: AudioObjectPropertyScope; public var mElement: AudioObjectPropertyElement
    public init() { mSelector = 0; mScope = 0; mElement = 0 }
    public init(mSelector: AudioObjectPropertySelector, mScope: AudioObjectPropertyScope, mElement: AudioObjectPropertyElement) { self.mSelector = mSelector; self.mScope = mScope; self.mElement = mElement }
}
public var kAudioObjectSystemObject: Int { 1 }
public var kAudioObjectUnknown: AudioObjectID { 0 }
public var kAudioObjectPropertyScopeGlobal: AudioObjectPropertyScope { 0 }
public var kAudioObjectPropertyElementMain: AudioObjectPropertyElement { 0 }
public var kAudioHardwarePropertyTranslatePIDToProcessObject: AudioObjectPropertySelector { 0 }
public var kAudioHardwarePropertyProcessObjectList: AudioObjectPropertySelector { 0 }
public var kAudioProcessPropertyBundleID: AudioObjectPropertySelector { 0 }
public var kAudioHardwarePropertyDefaultSystemOutputDevice: AudioObjectPropertySelector { 0 }
public var kAudioDevicePropertyDeviceUID: AudioObjectPropertySelector { 0 }
public var kAudioTapPropertyFormat: AudioObjectPropertySelector { 0 }
public var kAudioFormatFlagIsFloat: AudioFormatFlags { 1 }
public var kAudioFormatFlagIsNonInterleaved: AudioFormatFlags { 32 }
public func AudioObjectGetPropertyDataSize(_ inObjectID: AudioObjectID, _ inAddress: UnsafePointer<AudioObjectPropertyAddress>, _ inQualifierDataSize: UInt32, _ inQualifierData: UnsafeRawPointer?, _ outDataSize: UnsafeMutablePointer<UInt32>) -> OSStatus { 0 }
public func AudioObjectGetPropertyData(_ inObjectID: AudioObjectID, _ inAddress: UnsafePointer<AudioObjectPropertyAddress>, _ inQualifierDataSize: UInt32, _ inQualifierData: UnsafeRawPointer?, _ ioDataSize: UnsafeMutablePointer<UInt32>, _ outData: UnsafeMutableRawPointer) -> OSStatus { 0 }
public struct AudioStreamBasicDescription {
    public var mSampleRate: Double = 0; public var mFormatID: AudioFormatID = 0; public var mFormatFlags: AudioFormatFlags = 0
    public var mBytesPerPacket: UInt32 = 0; public var mFramesPerPacket: UInt32 = 0; public var mBytesPerFrame: UInt32 = 0
    public var mChannelsPerFrame: UInt32 = 0; public var mBitsPerChannel: UInt32 = 0; public var mReserved: UInt32 = 0
    public init() {}
}
public struct AudioBuffer { public var mNumberChannels: UInt32 = 0; public var mDataByteSize: UInt32 = 0; public var mData: UnsafeMutableRawPointer? = nil; public init() {} }
public struct AudioBufferList { public var mNumberBuffers: UInt32 = 0; public var mBuffers: AudioBuffer = AudioBuffer(); public init() {} }
public struct UnsafeMutableAudioBufferListPointer: RandomAccessCollection, MutableCollection {
    public init(_ p: UnsafeMutablePointer<AudioBufferList>) {}
    public var startIndex: Int { 0 }; public var endIndex: Int { 0 }
    public subscript(i: Int) -> AudioBuffer { get { AudioBuffer() } nonmutating set {} }
}
public struct AudioTimeStampFlags: OptionSet { public let rawValue: UInt32; public init(rawValue: UInt32) { self.rawValue = rawValue }; public static let hostTimeValid = AudioTimeStampFlags(rawValue: 2) }
public struct AudioTimeStamp { public var mSampleTime: Double = 0; public var mHostTime: UInt64 = 0; public var mFlags: AudioTimeStampFlags = []; public init() {} }
public struct mach_timebase_info_data_t { public var numer: UInt32 = 1; public var denom: UInt32 = 1; public init() {} }
@discardableResult public func mach_timebase_info(_ p: UnsafeMutablePointer<mach_timebase_info_data_t>) -> Int32 { 0 }
public func mach_absolute_time() -> UInt64 { 0 }
public var kAudioHardwarePropertyDevices: AudioObjectPropertySelector { 0 }
public var kAudioDevicePropertyStreamConfiguration: AudioObjectPropertySelector { 0 }
public var kAudioDevicePropertyScopeOutput: AudioObjectPropertyScope { 0 }
public var kAudioObjectPropertyName: AudioObjectPropertySelector { 0 }

public enum CATapMuteBehavior: Int { case unmuted, muted, mutedWhenTapped }
open class CATapDescription: NSObject {
    public convenience init(stereoMixdownOfProcesses: [AudioObjectID]) { self.init() }
    public convenience init(stereoGlobalTapButExcludeProcesses: [AudioObjectID]) { self.init() }
    open var uuid: UUID = UUID(); open var name: String = ""; open var isPrivate = false; open var muteBehavior: CATapMuteBehavior = .unmuted
}
public func AudioHardwareCreateProcessTap(_ inDescription: CATapDescription?, _ outTapID: UnsafeMutablePointer<AudioObjectID>?) -> OSStatus { 0 }
public func AudioHardwareDestroyProcessTap(_ inTapID: AudioObjectID) -> OSStatus { 0 }
public func AudioHardwareCreateAggregateDevice(_ inDescription: CFDictionary, _ outDeviceID: UnsafeMutablePointer<AudioObjectID>) -> OSStatus { 0 }
public func AudioHardwareDestroyAggregateDevice(_ inDeviceID: AudioObjectID) -> OSStatus { 0 }
public typealias AudioDeviceIOProcID = OpaquePointer
public typealias AudioDeviceIOBlock = (UnsafePointer<AudioTimeStamp>, UnsafePointer<AudioBufferList>, UnsafePointer<AudioTimeStamp>, UnsafeMutablePointer<AudioBufferList>, UnsafePointer<AudioTimeStamp>) -> Void
public func AudioDeviceCreateIOProcIDWithBlock(_ outIOProcID: UnsafeMutablePointer<AudioDeviceIOProcID?>, _ inDevice: AudioObjectID, _ inDispatchQueue: DispatchQueue?, _ inIOBlock: @escaping AudioDeviceIOBlock) -> OSStatus { 0 }
public func AudioDeviceStart(_ inDevice: AudioObjectID, _ inProcID: AudioDeviceIOProcID?) -> OSStatus { 0 }
public func AudioDeviceStop(_ inDevice: AudioObjectID, _ inProcID: AudioDeviceIOProcID?) -> OSStatus { 0 }
public func AudioDeviceDestroyIOProcID(_ inDevice: AudioObjectID, _ inIOProcID: AudioDeviceIOProcID) -> OSStatus { 0 }
public var kAudioAggregateDeviceNameKey: String { "name" }
public var kAudioAggregateDeviceUIDKey: String { "uid" }
public var kAudioAggregateDeviceMainSubDeviceKey: String { "master" }
public var kAudioAggregateDeviceIsPrivateKey: String { "private" }
public var kAudioAggregateDeviceIsStackedKey: String { "stacked" }
public var kAudioAggregateDeviceTapAutoStartKey: String { "tapautostart" }
public var kAudioAggregateDeviceSubDeviceListKey: String { "subdevices" }
public var kAudioAggregateDeviceTapListKey: String { "taps" }
public var kAudioSubDeviceUIDKey: String { "uid" }
public var kAudioSubTapDriftCompensationKey: String { "drift" }
public var kAudioSubTapUIDKey: String { "uid" }

public typealias AudioUnit = OpaquePointer
public typealias AudioUnitPropertyID = UInt32
public typealias AudioUnitScope = UInt32
public typealias AudioUnitElement = UInt32
public var kAudioUnitScope_Global: AudioUnitScope { 0 }
public var kAudioOutputUnitProperty_CurrentDevice: AudioUnitPropertyID { 2000 }
public var kAudioOutputUnitProperty_ChannelMap: AudioUnitPropertyID { 2002 }
public func AudioUnitSetProperty(_ inUnit: AudioUnit, _ inID: AudioUnitPropertyID, _ inScope: AudioUnitScope, _ inElement: AudioUnitElement, _ inData: UnsafeRawPointer?, _ inDataSize: UInt32) -> OSStatus { 0 }
