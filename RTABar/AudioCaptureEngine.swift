import AudioToolbox
import CoreAudio
import Foundation
import os
import Synchronization

private let passthroughLog = Logger(subsystem: "com.bodhi.RTABar", category: "passthrough")

enum CaptureTarget {
    /// Everything playing on the Mac (global stereo tap).
    case systemTap(clockDeviceID: AudioObjectID?)
    /// Audio being sent to one particular output device.
    case outputTap(deviceID: AudioObjectID)
    /// An input device (BlackHole, microphone, audio interface...).
    case input(deviceID: AudioObjectID)
}

/// Asks the engine to pass the audio through the app instead of only listening.
enum PassthroughMethod: Int {
    /// Tap everything playing on the Mac except RTABar, play it on the destination device.
    case allAudio = 0
    /// Tap only what is being sent to the destination device.
    case deviceOnly = 1
}

struct PassthroughOptions {
    var method: PassthroughMethod = .allAudio
    /// The output device the audio is written to. For an output tap this is the tapped
    /// device itself; for an input source it is the device the processed audio plays on.
    var destinationDeviceID: AudioObjectID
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

/// Runs one Core Audio IOProc. In listen-only mode it feeds peak / energy values to a
/// MeterAccumulator and mono samples to the RTA ring. In passthrough mode the same IOProc
/// also writes the audio to an output device (this is where the EQ will sit).
/// Taps are wrapped in a private aggregate device so the same IOProc path works
/// for taps and for plain input devices.
final class AudioCaptureEngine {
    private var tapID = HAL.unknownID
    private var aggregateID = HAL.unknownID
    private var ioDeviceID = HAL.unknownID
    private var procID: AudioDeviceIOProcID?
    private var playbackDeviceID = HAL.unknownID
    private var playbackProcID: AudioDeviceIOProcID?
    private var passState: PassState?
    private var passRing: PassRing?
    private let queue = DispatchQueue(label: "RTABar.audio-io", qos: .userInteractive)

    /// Short description of the stream being read, e.g. "48 kHz". Empty when unknown.
    private(set) var formatSummary = ""

    /// Sample rate of the audio being read (Hz).
    private(set) var sampleRate = 48000.0

    /// True while audio is actually being passed through the app.
    private(set) var passthroughActive = false

    /// Sample rate and IO buffer size of the passthrough, e.g. "48 kHz · buffer 512 frames (10.7 ms)".
    private(set) var passthroughSummary = ""

    /// Called on the main queue if the runaway-level safety stopped the passthrough.
    var onPassthroughTrip: (() -> Void)?

    /// Called on the main queue a couple of seconds after output passthrough starts, with a
    /// one-line measurement of what the tap received (used while passthrough is being tested).
    var onPassthroughDiagnostics: ((String) -> Void)?
    private var generation = 0

    func start(
        target: CaptureTarget,
        channelPair: Int,
        accumulator: MeterAccumulator,
        ring: SampleRing,
        passthrough: PassthroughOptions? = nil
    ) throws {
        stop()
        do {
            try startUnchecked(
                target: target, channelPair: channelPair,
                accumulator: accumulator, ring: ring, passthrough: passthrough
            )
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        generation += 1
        formatSummary = ""
        passthroughSummary = ""
        passthroughActive = false

        // Fade the passthrough out before tearing it down, so stopping doesn't click.
        if let state = passState, procID != nil || playbackProcID != nil {
            state.wantsAudio.store(false, ordering: .releasing)
            let deadline = Date().addingTimeInterval(0.06)
            while !state.fadedOut.load(ordering: .acquiring), Date() < deadline {
                usleep(2000)
            }
        }
        if let ring = passRing {
            passthroughLog.info("passthrough stopped: underruns \(ring.underruns.load(ordering: .relaxed)), overruns \(ring.overruns.load(ordering: .relaxed))")
        }

        // Playback side first (output-device passthrough), then the capture side.
        if let proc = playbackProcID, playbackDeviceID != HAL.unknownID {
            _ = AudioDeviceStop(playbackDeviceID, proc)
            _ = AudioDeviceDestroyIOProcID(playbackDeviceID, proc)
        }
        playbackProcID = nil
        playbackDeviceID = HAL.unknownID

        if let proc = procID, ioDeviceID != HAL.unknownID {
            _ = AudioDeviceStop(ioDeviceID, proc)
            _ = AudioDeviceDestroyIOProcID(ioDeviceID, proc)
        }
        procID = nil
        ioDeviceID = HAL.unknownID
        passState = nil
        passRing = nil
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

    private func startUnchecked(
        target: CaptureTarget,
        channelPair: Int,
        accumulator: MeterAccumulator,
        ring: SampleRing,
        passthrough: PassthroughOptions?
    ) throws {
        let device: AudioObjectID
        var offset = 0      // first channel of the audio we care about within the input buffers
        var available = 0   // number of channels in that audio
        var passingThrough = false

        switch target {
        case .input(let id):
            if let passthrough {
                // Input device -> app -> output device, all inside one aggregate so both
                // share a clock (the input is drift-corrected to the output).
                let result = try createInputPassthroughAggregate(
                    inputID: id, outputID: passthrough.destinationDeviceID
                )
                device = result.device
                offset = result.offset
                available = result.channels
                passingThrough = true
            } else {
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
            }

        case .systemTap(let clockID):
            let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
            let result = try createTapAggregate(
                tapDescription: tapDescription, clockDeviceID: clockID, passthrough: false
            )
            device = result.device
            offset = result.offset
            available = result.channels

        case .outputTap(let id):
            if passthrough != nil {
                // Different shape from everything else: capture and playback are separate.
                try startOutputPassthrough(
                    deviceID: id, method: passthrough?.method ?? .allAudio,
                    channelPair: channelPair, accumulator: accumulator, ring: ring
                )
                return
            }
            guard let uid = HAL.string(id, kAudioDevicePropertyDeviceUID) else {
                throw CaptureError("Couldn't read the output device's ID")
            }
            let tapDescription = CATapDescription(excludingProcesses: [], deviceUID: uid, stream: 0)
            let result = try createTapAggregate(
                tapDescription: tapDescription, clockDeviceID: id, passthrough: false
            )
            device = result.device
            offset = result.offset
            available = result.channels
        }

        guard available > 0 else { throw CaptureError("This source has no audio channels") }

        let pair = min(max(0, channelPair), (available - 1) / 2)
        let leftChannel = pair * 2
        let rightChannel = (leftChannel + 1 < available) ? leftChannel + 1 : leftChannel
        let left = offset + leftChannel
        let right = offset + rightChannel

        if let rate: Float64 = HAL.get(device, kAudioDevicePropertyNominalSampleRate, default: Float64(0)), rate > 0 {
            sampleRate = rate
            formatSummary = String(format: "%g kHz", rate / 1000)
        }

        var newProc: AudioDeviceIOProcID?
        let createStatus: OSStatus

        if passingThrough {
            // Input device -> app -> output device, in one IOProc on the aggregate.
            let outputChannels = HAL.channelCount(device, scope: kAudioObjectPropertyScopeOutput)
            guard outputChannels > 0 else {
                throw CaptureError("The output device has no output channels")
            }
            try requireFloatOutput(device)

            let state = PassState(sampleRate: sampleRate)
            // The selected channel pair is sent to the output's first two channels.
            state.addMapping(source: left, destination: 0)
            if outputChannels > 1 {
                state.addMapping(source: right, destination: 1)   // same channel twice for a mono source
            }
            state.meterLeft = 0
            state.meterRight = (right != left && outputChannels > 1) ? 1 : 0
            state.onTrip = { [weak self] in
                self?.onPassthroughTrip?()
            }
            passState = state

            let scratch = Scratch()
            // No dispatch queue here: the block runs directly on Core Audio's real-time
            // thread, which keeps the passthrough timing as tight as possible.
            createStatus = AudioDeviceCreateIOProcIDWithBlock(&newProc, device, nil) { _, input, _, output, _ in
                let inBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
                AudioCaptureEngine.renderOutput(output: output, state: state, accumulator: accumulator) { out, frames, ramp in
                    for m in 0..<state.mappingCount {
                        guard let s = AudioCaptureEngine.channelSamples(inBuffers, channel: state.source[m]),
                              let d = AudioCaptureEngine.channelSamples(out, channel: state.destination[m]) else { continue }
                        let n = min(s.frames, d.frames, frames)
                        for i in 0..<n {
                            d.base[i * d.stride] = s.base[i * s.stride] * ramp.at(i)
                        }
                    }
                }
                // The RTA sees the signal before processing.
                AudioCaptureEngine.feedRing(inBuffers, left: left, right: right, ring: ring, scratch: scratch)
            }
        } else {
            let scratch = Scratch()
            createStatus = AudioDeviceCreateIOProcIDWithBlock(&newProc, device, queue) { _, input, _, _, _ in
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
                AudioCaptureEngine.meter(buffers, left: left, right: right, into: accumulator)
                AudioCaptureEngine.feedRing(buffers, left: left, right: right, ring: ring, scratch: scratch)
            }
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

        if passingThrough {
            passthroughActive = true
            let frames = HAL.get(device, kAudioDevicePropertyBufferFrameSize, default: UInt32(0)) ?? 0
            var summary = String(format: "%g kHz", sampleRate / 1000)
            if frames > 0 {
                summary += String(format: " · buffer %d frames (%.1f ms)", Int(frames), Double(frames) / sampleRate * 1000)
            }
            passthroughSummary = summary
        }
    }

    private func requireFloatOutput(_ device: AudioObjectID) throws {
        if let f = HAL.streamFormat(device, scope: kAudioObjectPropertyScopeOutput), f.mSampleRate > 0 {
            let isFloat = (f.mFormatFlags & UInt32(kAudioFormatFlagIsFloat)) != 0
            guard f.mFormatID == kAudioFormatLinearPCM, isFloat, f.mBitsPerChannel == 32 else {
                throw CaptureError("The output device doesn't take 32-bit float audio, so passthrough can't write to it yet.")
            }
        }
    }

    /// Output-device passthrough. Capture and playback are two separate Core Audio clients:
    ///
    /// - a tap on the output device, excluding this app and muting everything else while we
    ///   read it, read by an IOProc on a private aggregate;
    /// - a plain IOProc directly on the output device that plays the captured audio back.
    ///
    /// Playing through a normal connection to the device (rather than through the capture
    /// aggregate) keeps our own output clearly attributed to this process, so the tap's
    /// exclusion applies to it. Both run on the output device's clock; a small ring buffer
    /// carries the audio between them.
    private func startOutputPassthrough(
        deviceID: AudioObjectID,
        method: PassthroughMethod,
        channelPair: Int,
        accumulator: MeterAccumulator,
        ring: SampleRing
    ) throws {
        guard let uid = HAL.string(deviceID, kAudioDevicePropertyDeviceUID) else {
            throw CaptureError("Couldn't read the output device's ID")
        }
        let outputChannels = HAL.channelCount(deviceID, scope: kAudioObjectPropertyScopeOutput)
        guard outputChannels > 0 else {
            throw CaptureError("The output device has no output channels")
        }
        try requireFloatOutput(deviceID)

        // 1. The tap: everything except RTABar itself, either system-wide or only what is
        //    going to this device.
        let tapDescription: CATapDescription
        switch method {
        case .allAudio:
            tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        case .deviceOnly:
            tapDescription = CATapDescription(excludingProcesses: [], deviceUID: uid, stream: 0)
        }
        let own = try excludeOwnProcess(from: tapDescription)
        let excludedReadback = (tapDescription.value(forKey: "processes") as? [NSNumber])?.map { $0.intValue } ?? []
        let result = try createTapAggregate(
            tapDescription: tapDescription, clockDeviceID: deviceID, passthrough: true
        )

        let captured = min(result.channels, 64)
        guard captured > 0 else { throw CaptureError("The tap has no audio channels") }
        let pair = min(max(0, channelPair), (captured - 1) / 2)
        let leftChannel = pair * 2
        let rightChannel = (leftChannel + 1 < captured) ? leftChannel + 1 : leftChannel

        if let rate: Float64 = HAL.get(result.device, kAudioDevicePropertyNominalSampleRate, default: Float64(0)), rate > 0 {
            sampleRate = rate
            formatSummary = String(format: "%g kHz", rate / 1000)
        }

        // 2. Playback state: every captured channel goes back to the same channel number.
        let state = PassState(sampleRate: sampleRate)
        for channel in 0..<min(captured, outputChannels) {
            state.addMapping(source: channel, destination: channel)
        }
        if captured == 1 && outputChannels > 1 {
            state.addMapping(source: 0, destination: 1)
        }
        state.meterLeft = min(leftChannel, outputChannels - 1)
        state.meterRight = (rightChannel != leftChannel) ? min(rightChannel, outputChannels - 1) : state.meterLeft
        state.onTrip = { [weak self] in
            self?.onPassthroughTrip?()
        }
        passState = state

        let carrier = PassRing(channels: captured)
        passRing = carrier

        // 3. Capture IOProc on the tap aggregate (no dispatch queue: real-time thread).
        let firstChannel = result.offset
        let rtaLeft = result.offset + leftChannel
        let rtaRight = result.offset + rightChannel
        let scratch = Scratch()
        var captureProc: AudioDeviceIOProcID?
        let captureStatus = AudioDeviceCreateIOProcIDWithBlock(&captureProc, result.device, nil) { _, input, _, _, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            _ = carrier.captureCallbacks.wrappingAdd(1, ordering: .relaxed)
            AudioCaptureEngine.feedRing(buffers, left: rtaLeft, right: rtaRight, ring: ring, scratch: scratch)
            AudioCaptureEngine.capture(buffers, firstChannel: firstChannel, into: carrier)
        }
        guard captureStatus == noErr, let capProc = captureProc else {
            throw CaptureError("Couldn't create the capture callback", status: captureStatus)
        }
        procID = capProc
        ioDeviceID = result.device

        // 4. Playback IOProc directly on the output device.
        var playProc: AudioDeviceIOProcID?
        let playStatus = AudioDeviceCreateIOProcIDWithBlock(&playProc, deviceID, nil) { _, _, _, output, _ in
            _ = carrier.playbackCallbacks.wrappingAdd(1, ordering: .relaxed)
            AudioCaptureEngine.renderOutput(output: output, state: state, accumulator: accumulator) { out, frames, ramp in
                AudioCaptureEngine.fillFromRing(out, frames: frames, ramp: ramp, state: state, ring: carrier)
            }
        }
        guard playStatus == noErr, let pbProc = playProc else {
            throw CaptureError("Couldn't create the playback callback", status: playStatus)
        }
        playbackProcID = pbProc
        playbackDeviceID = deviceID

        // For the first moments the output is held silent so the level of the tap can be
        // measured on its own, then compared with the level once we are playing.
        state.holdSilent.store(true, ordering: .releasing)
        let token = generation
        var processesWhileSilent: [String] = []
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
            guard let self, self.generation == token else { return }
            processesWhileSilent = HAL.outputtingProcesses()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.generation == token, let carrier = self.passRing, let state = self.passState else { return }
            carrier.phase.store(1, ordering: .releasing)
            state.holdSilent.store(false, ordering: .releasing)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            guard let self, self.generation == token, let carrier = self.passRing else { return }
            let text = "test: \(method == .allAudio ? "all-audio tap" : "device tap"), tap level silent \(carrier.level0.rmsText) dB rms / \(carrier.level0.peakText) pk, playing \(carrier.level1.rmsText) dB rms / \(carrier.level1.peakText) pk; callbacks capture \(carrier.captureCallbacks.load(ordering: .relaxed)), playback \(carrier.playbackCallbacks.load(ordering: .relaxed)); underruns \(carrier.underruns.load(ordering: .relaxed)), overruns \(carrier.overruns.load(ordering: .relaxed)); excluded \(excludedReadback); processes playing audio: while silent \(processesWhileSilent), while playing \(HAL.outputtingProcesses())"
            passthroughLog.info("\(text)")
            self.onPassthroughDiagnostics?(text)
        }

        // Start playback first (it outputs silence until captured audio arrives), then capture.
        let playStart = AudioDeviceStart(deviceID, pbProc)
        guard playStart == noErr else {
            throw CaptureError("Couldn't start playback to the output device", status: playStart)
        }
        let captureStart = AudioDeviceStart(result.device, capProc)
        guard captureStart == noErr else {
            throw CaptureError("Couldn't start audio capture", status: captureStart)
        }

        passthroughActive = true
        let frames = HAL.get(deviceID, kAudioDevicePropertyBufferFrameSize, default: UInt32(0)) ?? 0
        var summary = String(format: "%g kHz", sampleRate / 1000)
        if frames > 0 {
            summary += String(format: " · buffer %d frames (%.1f ms)", Int(frames), Double(frames) / sampleRate * 1000)
        }
        summary += method == .allAudio ? " · all-audio tap" : " · device tap"
        summary += " · self excluded (#\(own))"
        passthroughSummary = summary
        passthroughLog.info("output passthrough started: \(summary), tap channels \(captured), output channels \(outputChannels)")
    }

    /// Adds this app's own process to the tap's exclusion list and returns its object ID.
    @discardableResult
    private func excludeOwnProcess(from description: CATapDescription) throws -> AudioObjectID {
        let own = try ownProcessObject()
        // Set through key-value coding so this doesn't depend on how the SDK types the array.
        guard description.responds(to: NSSelectorFromString("setProcesses:")) else {
            throw CaptureError("This macOS version can't exclude RTABar's own audio from the tap, so passthrough was not started.")
        }
        description.setValue([NSNumber(value: own)], forKey: "processes")
        return own
    }

    /// The Core Audio object for this app's own process. Needed so a tap can exclude
    /// the app's own output.
    private func ownProcessObject() throws -> AudioObjectID {
        let pid = ProcessInfo.processInfo.processIdentifier
        for attempt in 0..<4 {
            if let object = HAL.processObject(forPID: pid) { return object }
            if attempt < 3 { usleep(50_000) }
        }
        throw CaptureError(
            "Couldn't find RTABar's own audio process, so passthrough could feed back into itself. It was not started."
        )
    }

    private func createTapAggregate(
        tapDescription: CATapDescription,
        clockDeviceID: AudioObjectID?,
        passthrough: Bool
    ) throws -> (device: AudioObjectID, offset: Int, channels: Int) {
        tapDescription.uuid = UUID()
        tapDescription.name = "RTABar Tap"
        // Listening never alters what you hear. For passthrough, the tapped audio is muted
        // only while we are actually reading it, so if the app quits or crashes the
        // original audio comes straight back.
        tapDescription.muteBehavior = passthrough ? .mutedWhenTapped : .unmuted

        var newTap = HAL.unknownID
        let tapStatus = AudioHardwareCreateProcessTap(tapDescription, &newTap)
        guard tapStatus == noErr else {
            throw CaptureError("Couldn't create the audio tap", status: tapStatus)
        }
        tapID = newTap

        // Try with a clock device first; fall back to a tap-only aggregate (listening only).
        var attempts: [String?] = []
        if let id = clockDeviceID, let uid = HAL.clockDeviceUID(for: id) {
            attempts.append(uid)
        }
        if passthrough {
            guard !attempts.isEmpty else {
                throw CaptureError("Couldn't read the output device's ID")
            }
        } else {
            attempts.append(nil)
        }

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

    /// Aggregate for "input device -> app -> output device". The output device is the
    /// clock; the input device is drift-corrected to it.
    private func createInputPassthroughAggregate(
        inputID: AudioObjectID,
        outputID: AudioObjectID
    ) throws -> (device: AudioObjectID, offset: Int, channels: Int) {
        guard let inputUID = HAL.string(inputID, kAudioDevicePropertyDeviceUID),
              let outputUID = HAL.string(outputID, kAudioDevicePropertyDeviceUID) else {
            throw CaptureError("Couldn't read the device IDs")
        }
        let sameDevice = (inputUID == outputUID)

        var subDevices: [[String: Any]] = [[kAudioSubDeviceUIDKey: outputUID]]
        if !sameDevice {
            subDevices.append([
                kAudioSubDeviceUIDKey: inputUID,
                kAudioSubDeviceDriftCompensationKey: true,
            ])
        }
        let dictionary: [String: Any] = [
            kAudioAggregateDeviceNameKey: "RTABar Passthrough",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceSubDeviceListKey: subDevices,
        ]

        var created = HAL.unknownID
        let status = AudioHardwareCreateAggregateDevice(dictionary as CFDictionary, &created)
        guard status == noErr else {
            throw CaptureError("Couldn't create the passthrough device", status: status)
        }
        aggregateID = created

        // A new aggregate can take a moment to publish its streams.
        for _ in 0..<10 {
            if HAL.channelCount(created, scope: kAudioObjectPropertyScopeOutput) > 0 { break }
            usleep(20_000)
        }

        let inputChannels = HAL.channelCount(inputID, scope: kAudioObjectPropertyScopeInput)
        let totalInputs = HAL.channelCount(created, scope: kAudioObjectPropertyScopeInput)
        // Sub-device inputs appear in list order: the output device's own inputs (if any)
        // come first, then the input device's.
        let offset = (!sameDevice && totalInputs >= inputChannels) ? totalInputs - inputChannels : 0
        return (created, offset, inputChannels)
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

    /// Shared output stage for passthrough: silences the output buffers, lets `fill` write the
    /// audio (this is where the EQ will go), then measures what is being sent out and runs the
    /// runaway-level safety.
    private static func renderOutput(
        output: UnsafeMutablePointer<AudioBufferList>,
        state: PassState,
        accumulator: MeterAccumulator,
        fill: (_ out: UnsafeMutableAudioBufferListPointer, _ frames: Int, _ ramp: GainRamp) -> Void
    ) {
        let outBuffers = UnsafeMutableAudioBufferListPointer(output)

        // Silence everything first; mapped channels are written on top.
        var frames = 0
        for buffer in outBuffers {
            let channels = Int(buffer.mNumberChannels)
            if let data = buffer.mData {
                memset(data, 0, Int(buffer.mDataByteSize))
            }
            if frames == 0 && channels > 0 {
                frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            }
        }

        // Fade in at start, fade out at stop or if the safety tripped.
        let wanted = state.wantsAudio.load(ordering: .relaxed)
            && !state.tripped.load(ordering: .relaxed)
            && !state.holdSilent.load(ordering: .relaxed)
        let ramp = GainRamp(start: state.gain, target: wanted ? 1 : 0, step: state.rampStep)
        if !(ramp.target == 0 && !ramp.ramping) {
            fill(outBuffers, frames, ramp)
        }
        state.gain = ramp.at(frames)
        if ramp.target == 0 && state.gain == 0 {
            state.fadedOut.store(true, ordering: .releasing)
        } else if ramp.target == 1 {
            state.fadedOut.store(false, ordering: .relaxed)   // so a later stop still fades out
        }

        // Levels show what is actually being sent out.
        let leftOut = channelSamples(outBuffers, channel: state.meterLeft)
        let sameChannel = (state.meterLeft == state.meterRight)
        let l = stats(leftOut)
        let r = sameChannel ? l : stats(channelSamples(outBuffers, channel: state.meterRight))
        accumulator.add(peakL: l.peak, sumSqL: l.sumSq, peakR: r.peak, sumSqR: r.sumSq, frames: l.frames)

        // Safety: a feedback loop grows without limit. Real audio never sits this far over
        // full scale for this long, so several loud blocks in a row means something is wrong.
        if max(l.peak, r.peak) > 1.5 {
            state.overCount += 1
            if state.overCount >= 8 {
                let (exchanged, _) = state.tripped.compareExchange(
                    expected: false, desired: true, ordering: .acquiringAndReleasing
                )
                if exchanged, let callback = state.onTrip {
                    DispatchQueue.main.async { callback() }
                }
            }
        } else {
            state.overCount = 0
        }
    }

    /// Capture side of output passthrough: copies the tapped channels into the ring.
    private static func capture(
        _ buffers: UnsafeMutableAudioBufferListPointer,
        firstChannel: Int,
        into carrier: PassRing
    ) {
        let start = carrier.writePos.load(ordering: .relaxed)   // only this thread writes it
        var frames = 0
        var sumSq = 0.0
        var peak: Float = 0
        for c in 0..<carrier.channels {
            guard let s = channelSamples(buffers, channel: firstChannel + c) else { continue }
            if frames == 0 { frames = s.frames }
            let n = min(frames, s.frames)
            var position = start
            for i in 0..<n {
                let v = s.base[i * s.stride]
                carrier.data[(position & carrier.mask) * carrier.channels + c] = v
                if c == 0 {
                    sumSq += Double(v * v)
                    peak = max(peak, abs(v))
                }
                position += 1
            }
        }
        if carrier.phase.load(ordering: .relaxed) == 0 {
            carrier.level0.sumSq += sumSq; carrier.level0.frames += frames; carrier.level0.peak = max(carrier.level0.peak, peak)
        } else {
            carrier.level1.sumSq += sumSq; carrier.level1.frames += frames; carrier.level1.peak = max(carrier.level1.peak, peak)
        }
        carrier.writePos.store(start + frames, ordering: .releasing)
    }

    /// Playback side of output passthrough: reads the captured audio back out of the ring.
    /// Both sides run on the same device clock, so the ring just absorbs scheduling jitter.
    private static func fillFromRing(
        _ out: UnsafeMutableAudioBufferListPointer,
        frames: Int,
        ramp: GainRamp,
        state: PassState,
        ring carrier: PassRing
    ) {
        if carrier.targetFill == 0 { carrier.targetFill = max(frames, 256) }
        let written = carrier.writePos.load(ordering: .acquiring)
        var available = written - carrier.readPos

        // Wait until a little audio has built up before playing, so jitter doesn't cause gaps.
        if !carrier.primed {
            if available >= carrier.targetFill { carrier.primed = true } else { return }
        }
        // Far behind (e.g. after a stall): skip ahead rather than play old audio.
        if available > carrier.capacity / 2 {
            carrier.readPos = written - carrier.targetFill
            available = carrier.targetFill
            _ = carrier.overruns.wrappingAdd(1, ordering: .relaxed)
        }
        // Ran dry: play silence, and wait for a slightly bigger cushion next time.
        if available < frames {
            carrier.primed = false
            _ = carrier.underruns.wrappingAdd(1, ordering: .relaxed)
            carrier.targetFill = min(carrier.targetFill + max(1, frames / 2), 4 * max(frames, 256))
            return
        }

        let r = carrier.readPos
        for m in 0..<state.mappingCount {
            guard let d = channelSamples(out, channel: state.destination[m]) else { continue }
            let c = state.source[m]
            let n = min(d.frames, frames)
            for i in 0..<n {
                d.base[i * d.stride] = carrier.data[((r + i) & carrier.mask) * carrier.channels + c] * ramp.at(i)
            }
        }
        carrier.readPos = r + frames
    }

    private static func meter(
        _ buffers: UnsafeMutableAudioBufferListPointer,
        left: Int,
        right: Int,
        into accumulator: MeterAccumulator
    ) {
        let leftSamples = channelSamples(buffers, channel: left)
        let l = stats(leftSamples)
        let r = (left == right) ? l : stats(channelSamples(buffers, channel: right))
        accumulator.add(peakL: l.peak, sumSqL: l.sumSq, peakR: r.peak, sumSqR: r.sumSq, frames: l.frames)
    }

    /// Mono (L+R)/2 feed for the RTA.
    private static func feedRing(
        _ buffers: UnsafeMutableAudioBufferListPointer,
        left: Int,
        right: Int,
        ring: SampleRing,
        scratch: Scratch
    ) {
        guard let ls = channelSamples(buffers, channel: left) else { return }
        let rs: ChannelSamples? = (left == right) ? nil : channelSamples(buffers, channel: right)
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
                let base = data.assumingMemoryBound(to: Float.self) + (channel - offset)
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

/// Linear gain ramp across one audio block (used for fade in / fade out).
private struct GainRamp {
    let start: Float
    let target: Float
    let step: Float   // change per frame

    var ramping: Bool { start != target }

    func at(_ frame: Int) -> Float {
        if start == target { return target }
        let delta = step * Float(frame)
        return start < target ? min(target, start + delta) : max(target, start - delta)
    }
}

/// Single-writer, single-reader ring of interleaved frames, carrying audio from the capture
/// callback to the playback callback.
private final class PassRing: @unchecked Sendable {
    let channels: Int
    let capacity: Int   // frames, a power of two
    let mask: Int
    let data: UnsafeMutablePointer<Float>

    /// Total frames written. Written by the capture thread only.
    let writePos = Atomic<Int>(0)

    // Playback thread only.
    var readPos = 0
    var primed = false
    var targetFill = 0

    let underruns = Atomic<Int>(0)
    let overruns = Atomic<Int>(0)
    let captureCallbacks = Atomic<Int>(0)
    let playbackCallbacks = Atomic<Int>(0)

    /// 0 while the output is held silent at start-up, then 1. Level of the first captured
    /// channel in each phase (written by the capture thread, read once after a few seconds).
    let phase = Atomic<Int>(0)
    var level0 = CapturedLevel()
    var level1 = CapturedLevel()

    init(channels: Int, capacity: Int = 16384) {
        self.channels = channels
        self.capacity = capacity
        self.mask = capacity - 1
        let count = capacity * channels
        let buffer = UnsafeMutablePointer<Float>.allocate(capacity: count)
        buffer.initialize(repeating: 0, count: count)
        data = buffer
    }

    deinit {
        data.deallocate()
    }
}

private struct CapturedLevel {
    var sumSq: Double = 0
    var frames = 0
    var peak: Float = 0

    var rmsText: String {
        frames > 0 ? String(format: "%.1f", 10 * log10(max(sumSq / Double(frames), 1e-12))) : "-"
    }
    var peakText: String {
        String(format: "%.1f", 20 * log10(max(peak, 1e-6)))
    }
}

private struct ChannelSamples {
    let base: UnsafeMutablePointer<Float>
    let stride: Int
    let frames: Int
}

/// State shared between the main thread and the passthrough IOProc. The channel map and
/// meter positions are set before the IOProc starts and only read afterwards.
private final class PassState: @unchecked Sendable {
    static let maxMappings = 128

    let source: UnsafeMutablePointer<Int>
    let destination: UnsafeMutablePointer<Int>
    private(set) var mappingCount = 0

    var meterLeft = 0
    var meterRight = 0
    var onTrip: (() -> Void)?

    /// Cleared by the main thread to fade the audio out.
    let wantsAudio = Atomic<Bool>(true)
    /// Set by the audio thread once the fade-out has finished.
    let fadedOut = Atomic<Bool>(false)
    /// Set by the audio thread if the runaway-level safety tripped.
    let tripped = Atomic<Bool>(false)
    /// While set, the output stays silent (used for the start-up measurement).
    let holdSilent = Atomic<Bool>(false)

    // Audio thread only.
    var gain: Float = 0
    var overCount = 0
    let rampStep: Float   // gain change per frame (about a 20 ms fade)

    init(sampleRate: Double) {
        let sourceMap = UnsafeMutablePointer<Int>.allocate(capacity: PassState.maxMappings)
        sourceMap.initialize(repeating: 0, count: PassState.maxMappings)
        let destinationMap = UnsafeMutablePointer<Int>.allocate(capacity: PassState.maxMappings)
        destinationMap.initialize(repeating: 0, count: PassState.maxMappings)
        source = sourceMap
        destination = destinationMap
        rampStep = Float(1.0 / max(1.0, sampleRate * 0.02))
    }

    deinit {
        source.deallocate()
        destination.deallocate()
    }

    func addMapping(source s: Int, destination d: Int) {
        guard mappingCount < PassState.maxMappings else { return }
        source[mappingCount] = s
        destination[mappingCount] = d
        mappingCount += 1
    }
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
