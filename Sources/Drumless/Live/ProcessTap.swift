import AudioToolbox
import CoreAudio
import DrumlessCore
import Foundation

enum TapError: LocalizedError {
    case unsupportedOS
    case processNotFound
    case selfNotFound
    case coreAudio(String, OSStatus)
    var errorDescription: String? {
        switch self {
        case .unsupportedOS: return "Live mode needs macOS 14.4 or later."
        case .processNotFound: return "Couldn't find the Music app's audio. Start playing something in Music and try again."
        case .selfNotFound: return "Couldn't set up system-audio capture."
        case .coreAudio(let what, let err): return "\(what) failed (Core Audio error \(err))."
        }
    }
}

// MARK: - Core Audio property helpers

extension AudioObjectID {
    static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    func readProperty<T>(_ selector: AudioObjectPropertySelector, default value: T,
                         qualifier: UnsafeRawPointer? = nil, qualifierSize: UInt32 = 0) throws -> T {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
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
}

/// What a live capture listens to.
enum CaptureSource: Equatable {
    case musicApp               // only the Music app (muted while captured)
    case systemExceptSelf       // everything this Mac plays except Drumless (all muted while captured)
}

/// Captures (and mutes) another app's audio with a Core Audio process tap (macOS 14.4+).
/// Delivered audio is float stereo at `sampleRate`, on a high-priority queue.
final class ProcessTap {
    typealias Handler = (_ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>, _ frames: Int) -> Void

    private(set) var sampleRate: Double = 48_000
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "drumless.tap.io", qos: .userInteractive)
    private var scratchL = [Float](repeating: 0, count: 16_384)
    private var scratchR = [Float](repeating: 0, count: 16_384)
    let source: CaptureSource

    init(source: CaptureSource) { self.source = source }

    deinit { stop() }

    /// Music app process objects (the app may render audio from helper processes too).
    static func musicProcessObjects() -> [AudioObjectID] {
        var result: [AudioObjectID] = []
        for obj in AudioObjectID.processObjects() {
            if let b = obj.processBundleID?.lowercased(), b.hasPrefix("com.apple.music") { result.append(obj) }
        }
        return result
    }

    func start(handler: @escaping Handler) throws {
        let description: CATapDescription
        switch source {
        case .musicApp:
            let objs = Self.musicProcessObjects()
            if objs.isEmpty { throw TapError.processNotFound }
            description = CATapDescription(stereoMixdownOfProcesses: objs)
        case .systemExceptSelf:
            guard let me = AudioObjectID.processObject(for: ProcessInfo.processInfo.processIdentifier) else { throw TapError.selfNotFound }
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
        }
        description.uuid = UUID()
        description.name = "Drumless live tap"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped

        var tap = AudioObjectID(kAudioObjectUnknown)
        var err = AudioHardwareCreateProcessTap(description, &tap)
        guard err == noErr, tap != kAudioObjectUnknown else { throw TapError.coreAudio("Creating the audio tap", err) }
        tapID = tap

        let outputDevice = try AudioObjectID.defaultOutputDevice()
        let outputUID = try outputDevice.readString(kAudioDevicePropertyDeviceUID)
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Drumless Live",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        let format: AudioStreamBasicDescription = try tap.readProperty(kAudioTapPropertyFormat, default: AudioStreamBasicDescription())
        sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 48_000
        var agg = AudioObjectID(kAudioObjectUnknown)
        err = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg)
        guard err == noErr else { stop(); throw TapError.coreAudio("Creating the capture device", err) }
        aggregateID = agg

        let isFloat = (format.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let interleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        let tapChannels = max(1, Int(format.mChannelsPerFrame))
        // The aggregate device lists the output device's own input streams (an audio interface's
        // inputs, a headset microphone) before the tap's stream, so the tap is always the last buffer
        // (interleaved) or the last `tapChannels` buffers (non-interleaved).
        let tapBuffers = interleaved ? 1 : tapChannels

        let block: AudioDeviceIOBlock = { [weak self] _, inInputData, _, _, _ in
            guard let self = self, isFloat else { return }
            let all = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard all.count >= tapBuffers else { return }
            let first = all.count - tapBuffers
            if interleaved || tapBuffers == 1 {
                let buf = all[first]
                guard let data = buf.mData?.assumingMemoryBound(to: Float.self) else { return }
                let ch = max(1, Int(buf.mNumberChannels))
                let frames = Int(buf.mDataByteSize) / (MemoryLayout<Float>.size * ch)
                var done = 0
                while done < frames {
                    let n = min(frames - done, self.scratchL.count)
                    self.scratchL.withUnsafeMutableBufferPointer { l in
                        self.scratchR.withUnsafeMutableBufferPointer { r in
                            for i in 0..<n {
                                let base = (done + i) * ch
                                l[i] = data[base]
                                r[i] = ch > 1 ? data[base + 1] : data[base]
                            }
                            handler(l.baseAddress!, r.baseAddress!, n)
                        }
                    }
                    done += n
                }
            } else {
                guard let l = all[first].mData?.assumingMemoryBound(to: Float.self) else { return }
                let r = (tapBuffers > 1 ? all[first + 1].mData?.assumingMemoryBound(to: Float.self) : nil) ?? l
                let frames = Int(all[first].mDataByteSize) / MemoryLayout<Float>.size
                handler(l, r, frames)
            }
        }
        var proc: AudioDeviceIOProcID?
        err = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, queue, block)
        guard err == noErr, let p = proc else { stop(); throw TapError.coreAudio("Creating the capture callback", err) }
        procID = p
        err = AudioDeviceStart(agg, p)
        guard err == noErr else { stop(); throw TapError.coreAudio("Starting capture", err) }
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let p = procID {
                AudioDeviceStop(aggregateID, p)
                AudioDeviceDestroyIOProcID(aggregateID, p)
            }
            procID = nil
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }
}
