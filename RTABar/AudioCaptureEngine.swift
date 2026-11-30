import AudioToolbox
import CoreAudio
import Foundation

enum CaptureTarget {
    /// Everything playing on the Mac (global stereo tap).
    case systemTap(clockDeviceID: AudioObjectID?)
    /// Audio being sent to one particular output device.
    case outputTap(deviceID: AudioObjectID)
    /// An input device (BlackHole, microphone, audio interface...).
    case input(deviceID: AudioObjectID)
}

struct CaptureError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) {
        self.message = message
    }

    init(_ what: String, status: OSStatus) {
        self.message = "\(what) (\(HAL.describe(status)))"
    }
}

/// Runs one Core Audio IOProc and feeds peak / energy values to a MeterAccumulator.
/// Taps are wrapped in a private aggregate device so the same IOProc path works
/// for taps and for plain input devices.
final class AudioCaptureEngine {
    private var tapID = HAL.unknownID
    private var aggregateID = HAL.unknownID
    private var ioDeviceID = HAL.unknownID
    private var procID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "RTABar.audio-io", qos: .userInteractive)

    /// Short description of the stream being read, e.g. "48 kHz". Empty when unknown.
    private(set) var formatSummary = ""

    /// Sample rate of the audio being read (Hz).
    private(set) var sampleRate = 48000.0

    func start(target: CaptureTarget, channelPair: Int, accumulator: MeterAccumulator, ring: SampleRing) throws {
        stop()
        do {
            try startUnchecked(target: target, channelPair: channelPair, accumulator: accumulator, ring: ring)
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        formatSummary = ""
        if let proc = procID, ioDeviceID != HAL.unknownID {
            _ = AudioDeviceStop(ioDeviceID, proc)
            _ = AudioDeviceDestroyIOProcID(ioDeviceID, proc)
        }
        procID = nil
        ioDeviceID = HAL.unknownID
        if aggregateID != HAL.unknownID {
            _ = AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = HAL.unknownID
        }
        if tapID != HAL.unknownID {
            _ = AudioHardwareDestroyProcessTap(tapID)
            tapID = HAL.unknownID
        }
    }

    // MARK: - Setup

    private func startUnchecked(target: CaptureTarget, channelPair: Int, accumulator: MeterAccumulator, ring: SampleRing) throws {
        let device: AudioObjectID
        var offset = 0      // first channel of the audio we care about within the IO buffers
        var available = 0   // number of channels in that audio

        switch target {
        case .input(let id):
            device = id
            available = HAL.channelCount(id, scope: kAudioObjectPropertyScopeInput)

            // The meter math below assumes 32-bit float samples. Check instead of guessing.
            if let f = HAL.streamFormat(id, scope: kAudioObjectPropertyScopeInput), f.mSampleRate > 0 {
                let isFloat = (f.mFormatFlags & UInt32(kAudioFormatFlagIsFloat)) != 0
                guard f.mFormatID == kAudioFormatLinearPCM, isFloat, f.mBitsPerChannel == 32 else {
                    throw CaptureError(
                        "Unsupported sample format on this input (\(f.mBitsPerChannel)-bit \(isFloat ? "float" : "integer")), so it can't be metered yet."
                    )
                }
                formatSummary = String(format: "%g kHz", f.mSampleRate / 1000)
            }

        case .systemTap(let clockID):
            let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
            let result = try createTapAggregate(tapDescription: tapDescription, clockDeviceID: clockID)
            device = result.device
            offset = result.offset
            available = result.channels

        case .outputTap(let id):
            guard let uid = HAL.string(id, kAudioDevicePropertyDeviceUID) else {
                throw CaptureError("Couldn't read the output device's ID")
            }
            let tapDescription = CATapDescription(excludingProcesses: [], deviceUID: uid, stream: 0)
            let result = try createTapAggregate(tapDescription: tapDescription, clockDeviceID: id)
            device = result.device
            offset = result.offset
            available = result.channels
        }

        guard available > 0 else { throw CaptureError("This source has no audio channels") }

        let pair = min(max(0, channelPair), (available - 1) / 2)
        let left = offset + pair * 2
        let right = (pair * 2 + 1 < available) ? left + 1 : left

        if let rate: Float64 = HAL.get(device, kAudioDevicePropertyNominalSampleRate, default: Float64(0)), rate > 0 {
            sampleRate = rate
            formatSummary = String(format: "%g kHz", rate / 1000)
        }

        let scratch = Scratch()
        var newProc: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcIDWithBlock(&newProc, device, queue) { _, input, _, _, _ in
            AudioCaptureEngine.accumulate(
                input, left: left, right: right,
                into: accumulator, ring: ring, scratch: scratch
            )
        }
        guard createStatus == noErr, let proc = newProc else {
            throw CaptureError("Couldn't create the audio callback", status: createStatus)
        }
        procID = proc
        ioDeviceID = device

        let startStatus = AudioDeviceStart(device, proc)
        guard startStatus == noErr else {
            throw CaptureError("Couldn't start audio capture", status: startStatus)
        }
    }

    private func createTapAggregate(
        tapDescription: CATapDescription,
        clockDeviceID: AudioObjectID?
    ) throws -> (device: AudioObjectID, offset: Int, channels: Int) {
        tapDescription.uuid = UUID()
        tapDescription.name = "RTABar Tap"
        tapDescription.muteBehavior = .unmuted   // never alter what you hear

        var newTap = HAL.unknownID
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &newTap)
        guard tapStatus == noErr else {
            throw CaptureError("Couldn't create the audio tap", status: tapStatus)
        }
        tapID = newTap

        // Try with a clock device first; fall back to a tap-only aggregate.
        var attempts: [String?] = []
        if let id = clockDeviceID, let uid = HAL.clockDeviceUID(for: id) {
            attempts.append(uid)
        }
        attempts.append(nil)

        var created = HAL.unknownID
        var lastStatus: OSStatus = noErr
        for clockUID in attempts {
            let dictionary = Self.aggregateDictionary(
                tapUUID: tapDescription.uuid.uuidString, clockUID: clockUID
            )
            lastStatus = AudioHardwareCreateAggregateDevice(dictionary as CFDictionary, &created)
            if lastStatus == noErr { break }
            created = HAL.unknownID
        }
        guard lastStatus == noErr else {
            throw CaptureError("Couldn't create the capture device", status: lastStatus)
        }
        aggregateID = created

        // The aggregate's input buffers can include a sub-device's inputs too.
        // We assume the tap's channels come last and skip anything before them.
        let tapFormat: AudioStreamBasicDescription? = HAL.get(
            newTap, kAudioTapPropertyFormat, default: AudioStreamBasicDescription()
        )
        let tapChannels = Int(tapFormat?.mChannelsPerFrame ?? 0)
        if let rate = tapFormat?.mSampleRate, rate > 0 {
            formatSummary = String(format: "%g kHz", rate / 1000)
        }
        let totalInputs = HAL.channelCount(created, scope: kAudioObjectPropertyScopeInput)

        if tapChannels > 0 && totalInputs >= tapChannels {
            return (created, totalInputs - tapChannels, tapChannels)
        }
        return (created, 0, totalInputs)
    }

    private static func aggregateDictionary(tapUUID: String, clockUID: String?) -> [String: Any] {
        let tapEntry: [String: Any] = [
            kAudioSubTapUIDKey: tapUUID,
            kAudioSubTapDriftCompensationKey: true,
        ]
        var dictionary: [String: Any] = [
            kAudioAggregateDeviceNameKey: "RTABar Aggregate",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [tapEntry],
        ]
        if let clockUID {
            let subDevice: [String: Any] = [kAudioSubDeviceUIDKey: clockUID]
            dictionary[kAudioAggregateDeviceMainSubDeviceKey] = clockUID
            dictionary[kAudioAggregateDeviceSubDeviceListKey] = [subDevice]
        }
        return dictionary
    }

    // MARK: - Audio thread

    private static func accumulate(
        _ list: UnsafePointer<AudioBufferList>,
        left: Int,
        right: Int,
        into accumulator: MeterAccumulator,
        ring: SampleRing,
        scratch: Scratch
    ) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let leftSamples = channelSamples(buffers, channel: left)
        let rightSamples = (left == right) ? leftSamples : channelSamples(buffers, channel: right)

        let l = stats(leftSamples)
        let r = (left == right) ? l : stats(rightSamples)
        accumulator.add(peakL: l.peak, sumSqL: l.sumSq, peakR: r.peak, sumSqR: r.sumSq, frames: l.frames)

        // Mono (L+R)/2 feed for the RTA.
        guard let ls = leftSamples else { return }
        let rs: ChannelSamples? = (left == right) ? nil : rightSamples
        var frames = ls.frames
        if let rs { frames = min(frames, rs.frames) }

        var done = 0
        while done < frames {
            let count = min(Scratch.capacity, frames - done)
            let out = scratch.pointer
            for i in 0..<count {
                let a = ls.base[(done + i) * ls.stride]
                if let rs {
                    out[i] = 0.5 * (a + rs.base[(done + i) * rs.stride])
                } else {
                    out[i] = a
                }
            }
            ring.write(out, count: count)
            done += count
        }
    }

    /// Finds one channel in a buffer list (interleaved or not).
    /// Assumes 32-bit float samples, which is what Core Audio gives IOProcs by default.
    private static func channelSamples(
        _ buffers: UnsafeMutableAudioBufferListPointer,
        channel: Int
    ) -> ChannelSamples? {
        var offset = 0
        for buffer in buffers {
            let channels = Int(buffer.mNumberChannels)
            if channels == 0 { continue }
            if channel < offset + channels {
                guard let data = buffer.mData else { return nil }
                let frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
                let base = UnsafePointer(data.assumingMemoryBound(to: Float.self)) + (channel - offset)
                return ChannelSamples(base: base, stride: channels, frames: frames)
            }
            offset += channels
        }
        return nil
    }

    /// Peak and sum of squares for one channel.
    private static func stats(_ samples: ChannelSamples?) -> (peak: Float, sumSq: Double, frames: Int) {
        guard let samples else { return (0, 0, 0) }
        var peak: Float = 0
        var sumSq: Double = 0
        var index = 0
        for _ in 0..<samples.frames {
            let s = samples.base[index]
            let a = abs(s)
            if a > peak { peak = a }
            sumSq += Double(s * s)
            index += samples.stride
        }
        return (peak, sumSq, samples.frames)
    }
}

private struct ChannelSamples {
    let base: UnsafePointer<Float>
    let stride: Int
    let frames: Int
}

/// Scratch space for the mono mix. Owned by the IO block, freed when the block goes away.
private final class Scratch {
    static let capacity = 16384
    let pointer: UnsafeMutablePointer<Float>

    init() {
        pointer = UnsafeMutablePointer<Float>.allocate(capacity: Scratch.capacity)
        pointer.initialize(repeating: 0, count: Scratch.capacity)
    }

    deinit {
        pointer.deallocate()
    }
}
