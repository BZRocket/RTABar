import CoreAudio
import Foundation

/// Linear gain applied by an output device's volume / mute controls.
struct OutputGain: Equatable {
    var left: Float = 1
    var right: Float = 1
    /// False when the device has no volume control (pre- and post-volume are identical).
    var hasControl = false
}

/// Small helpers around the Core Audio HAL property API.
enum HAL {
    static let unknownID = AudioObjectID(kAudioObjectUnknown)
    static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    /// Reads a fixed-size property. Returns nil if the property is missing or the read fails.
    static func get<T>(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        default defaultValue: T
    ) -> T? {
        var addr = address(selector, scope: scope, element: element)
        var size = UInt32(MemoryLayout<T>.size)
        var value = defaultValue
        let status = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    /// Reads an array-valued property.
    static func getArray<T>(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        default defaultValue: T
    ) -> [T] {
        var addr = address(selector, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<T>.stride
        guard count > 0 else { return [] }
        var result = [T](repeating: defaultValue, count: count)
        let status = result.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, buffer.baseAddress!)
        }
        return status == noErr ? result : []
    }

    /// Reads a CFString-valued property.
    static func string(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> String? {
        var addr = address(selector, scope: scope)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        let status = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value)
        guard status == noErr, let cf = value else { return nil }
        return cf.takeRetainedValue() as String
    }

    /// Total channel count of a device's streams in the given scope (input or output).
    static func channelCount(_ object: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        var total = 0
        for buffer in list {
            total += Int(buffer.mNumberChannels)
        }
        return total
    }

    /// Format of the first stream of a device in the given scope (what an IOProc receives).
    static func streamFormat(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> AudioStreamBasicDescription? {
        let streams: [AudioObjectID] = getArray(
            device, kAudioDevicePropertyStreams, scope: scope, default: AudioObjectID(0)
        )
        guard let first = streams.first else { return nil }
        return get(first, kAudioStreamPropertyVirtualFormat, default: AudioStreamBasicDescription())
    }

    /// Linear gain currently applied by an output device's volume and mute controls.
    static func outputGain(for device: AudioObjectID) -> OutputGain {
        let scope = kAudioObjectPropertyScopeOutput

        func volume(_ element: AudioObjectPropertyElement) -> Float? {
            if let db: Float32 = get(
                device, kAudioDevicePropertyVolumeDecibels, scope: scope, element: element, default: Float32(0)
            ) {
                return powf(10, db / 20)
            }
            if let scalar: Float32 = get(
                device, kAudioDevicePropertyVolumeScalar, scope: scope, element: element, default: Float32(0)
            ) {
                return scalar   // no dB control: treat the scalar as a linear gain (approximation)
            }
            return nil
        }

        func muted(_ element: AudioObjectPropertyElement) -> Bool? {
            guard let value: UInt32 = get(
                device, kAudioDevicePropertyMute, scope: scope, element: element, default: UInt32(0)
            ) else { return nil }
            return value != 0
        }

        var result = OutputGain()
        if let masterGain = volume(kAudioObjectPropertyElementMain) {
            result.left = masterGain
            result.right = masterGain
            result.hasControl = true
        } else {
            let l = volume(1)
            let r = volume(2)
            if l != nil || r != nil {
                result.left = l ?? r ?? 1
                result.right = r ?? l ?? 1
                result.hasControl = true
            }
        }

        let masterMuted = muted(kAudioObjectPropertyElementMain) ?? false
        if masterMuted || muted(1) == true { result.left = 0 }
        if masterMuted || muted(2) == true { result.right = 0 }
        return result
    }

    /// The UID of the device that should provide the clock for a tap aggregate.
    /// For aggregate / Multi-Output devices this is their main sub-device, because
    /// aggregates generally can't be nested inside another aggregate.
    static func clockDeviceUID(for device: AudioObjectID) -> String? {
        let transport: UInt32 = get(device, kAudioDevicePropertyTransportType, default: UInt32(0)) ?? 0
        if transport == UInt32(kAudioDeviceTransportTypeAggregate),
           let main = string(device, kAudioAggregateDevicePropertyMainSubDevice),
           !main.isEmpty {
            return main
        }
        return string(device, kAudioDevicePropertyDeviceUID)
    }

    /// The Core Audio process object for a Unix process ID, or nil if the process
    /// hasn't registered with the audio system (yet).
    static func processObject(forPID pid: pid_t) -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pidValue = pid
        var object = unknownID
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            systemObject, &addr, UInt32(MemoryLayout<pid_t>.size), &pidValue, &size, &object
        )
        return (status == noErr && object != unknownID) ? object : nil
    }

    /// Bundle IDs (or PIDs) of every process that is playing audio right now.
    static func outputtingProcesses() -> [String] {
        let objects: [AudioObjectID] = getArray(
            systemObject, kAudioHardwarePropertyProcessObjectList, default: AudioObjectID(0)
        )
        var names: [String] = []
        for object in objects {
            let running: UInt32 = get(object, kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) ?? 0
            guard running != 0 else { continue }
            let bundle = string(object, kAudioProcessPropertyBundleID) ?? ""
            let pid: Int32 = get(object, kAudioProcessPropertyPID, default: Int32(0)) ?? 0
            names.append(bundle.isEmpty ? "pid \(pid)" : bundle)
        }
        return names.sorted()
    }

    /// True for aggregate and Multi-Output devices (these can't be nested in another aggregate).
    static func isAggregate(_ device: AudioObjectID) -> Bool {
        let transport: UInt32 = get(device, kAudioDevicePropertyTransportType, default: UInt32(0)) ?? 0
        return transport == UInt32(kAudioDeviceTransportTypeAggregate)
    }

    /// Human-readable form of an OSStatus (four-character code when it is one).
    static func describe(_ status: OSStatus) -> String {
        let n = UInt32(bitPattern: status)
        let bytes = [
            UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF),
            UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF),
        ]
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
            return "error '\(String(decoding: bytes, as: UTF8.self))'"
        }
        return "error \(status)"
    }
}
