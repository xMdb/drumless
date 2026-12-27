import AudioToolbox
import CoreAudio
import Foundation

// MARK: - Core Audio property helpers

extension AudioObjectID {
    static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    func readProperty<T>(_ selector: AudioObjectPropertySelector, default value: T, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                         qualifier: UnsafeRawPointer? = nil, qualifierSize: UInt32 = 0) throws -> T {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        var err = AudioObjectGetPropertyDataSize(self, &address, qualifierSize, qualifier, &size)
        guard err == noErr else { throw TapError.coreAudio("Reading property size", err) }
        var v = value
        err = withUnsafeMutablePointer(to: &v) { ptr in
            AudioObjectGetPropertyData(self, &address, qualifierSize, qualifier, &size, ptr)
        }
        guard err == noErr else { throw TapError.coreAudio("Reading property", err) }
        return v
    }

    func readString(_ selector: AudioObjectPropertySelector) throws -> String {
        let s: CFString = try readProperty(selector, default: "" as CFString)
        return s as String
    }

    static func processObject(for pid: pid_t) -> AudioObjectID? {
        var p = pid
        let obj: AudioObjectID? = withUnsafePointer(to: &p) { ptr in
            try? AudioObjectID.systemObject.readProperty(kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                         default: AudioObjectID(kAudioObjectUnknown),
                                                         qualifier: UnsafeRawPointer(ptr),
                                                         qualifierSize: UInt32(MemoryLayout<pid_t>.size))
        }
        guard let o = obj, o != kAudioObjectUnknown else { return nil }
        return o
    }

    static func processObjects() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(systemObject, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    var processBundleID: String? { try? readString(kAudioProcessPropertyBundleID) }

    static func defaultOutputDevice() throws -> AudioDeviceID {
        try systemObject.readProperty(kAudioHardwarePropertyDefaultSystemOutputDevice, default: AudioDeviceID(kAudioObjectUnknown))
    }

    /// Output channels of a device (0 for input-only devices).
    func outputChannelCount() -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

/// An audio output device the click can be sent to.
struct AudioOutputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let channels: Int

    /// Every device with at least one output channel (our own capture aggregates excluded).
    static func all() -> [AudioOutputDevice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(.systemObject, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(.systemObject, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            let ch = id.outputChannelCount()
            guard ch > 0, let uid = try? id.readString(kAudioDevicePropertyDeviceUID),
                  (try? id.readString(kAudioObjectPropertyName)) != "Drumless Live" else { return nil }
            let name = (try? id.readString(kAudioObjectPropertyName)) ?? uid
            return AudioOutputDevice(id: id, uid: uid, name: name, channels: ch)
        }
    }

    static func find(uid: String) -> AudioOutputDevice? { all().first { $0.uid == uid } }
}

/// Host time (the clock Core Audio stamps every buffer with) in seconds.
enum HostClock {
    private static let secondsPerTick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e9
    }()

    static func seconds(_ ticks: UInt64) -> Double { Double(ticks) * secondsPerTick }
    static var now: Double { seconds(mach_absolute_time()) }

    /// The buffer's host time from a render timestamp (now, if the stamp has none).
    static func seconds(_ ts: UnsafePointer<AudioTimeStamp>) -> Double {
        ts.pointee.mFlags.contains(.hostTimeValid) ? seconds(ts.pointee.mHostTime) : now
    }
}
