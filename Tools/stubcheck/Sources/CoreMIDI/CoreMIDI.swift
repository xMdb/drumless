@_exported import Foundation
@_exported import CoreAudio
public typealias MIDIObjectRef = UInt32
public typealias MIDIClientRef = MIDIObjectRef
public typealias MIDIPortRef = MIDIObjectRef
public typealias MIDIEndpointRef = MIDIObjectRef
public typealias MIDITimeStamp = UInt64
public struct MIDINotificationMessageID: Equatable { public static let msgSetupChanged = MIDINotificationMessageID() }
public struct MIDINotification { public var messageID = MIDINotificationMessageID(); public var messageSize: UInt32 = 0 }
public typealias MIDINotifyBlock = (UnsafePointer<MIDINotification>) -> Void
public struct MIDIEventPacket { public var timeStamp: MIDITimeStamp = 0; public var wordCount: UInt32 = 0; public var words: (UInt32, UInt32, UInt32, UInt32) = (0, 0, 0, 0) }
public struct MIDIEventList { public var numPackets: UInt32 = 0 }
extension UnsafePointer where Pointee == MIDIEventList {
    public func unsafeSequence() -> [UnsafePointer<MIDIEventPacket>] { [] }
}
public typealias MIDIReceiveBlock = (UnsafePointer<MIDIEventList>, UnsafeMutableRawPointer?) -> Void
public enum MIDIProtocolID { case _1_0, _2_0 }
public func MIDIClientCreateWithBlock(_ name: CFString, _ outClient: UnsafeMutablePointer<MIDIClientRef>, _ notifyBlock: MIDINotifyBlock?) -> OSStatus { 0 }
public func MIDIInputPortCreateWithProtocol(_ client: MIDIClientRef, _ portName: CFString, _ protocol: MIDIProtocolID, _ outPort: UnsafeMutablePointer<MIDIPortRef>, _ receiveBlock: @escaping MIDIReceiveBlock) -> OSStatus { 0 }
@discardableResult public func MIDIPortDispose(_ port: MIDIPortRef) -> OSStatus { 0 }
@discardableResult public func MIDIClientDispose(_ client: MIDIClientRef) -> OSStatus { 0 }
public func MIDIGetNumberOfSources() -> Int { 0 }
public func MIDIGetSource(_ i: Int) -> MIDIEndpointRef { 0 }
public func MIDIPortConnectSource(_ port: MIDIPortRef, _ source: MIDIEndpointRef, _ connRefCon: UnsafeMutableRawPointer?) -> OSStatus { 0 }
public let kMIDIPropertyDisplayName: CFString = "displayName" as NSString
public func MIDIObjectGetStringProperty(_ obj: MIDIObjectRef, _ propertyID: CFString, _ str: UnsafeMutablePointer<Unmanaged<CFString>?>) -> OSStatus { 0 }
