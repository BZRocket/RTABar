import AppKit
import AVFoundation
import Combine
import CoreAudio
import SwiftUI

/// State shared between the dropdown (popover) and the pop-out window.
@MainActor
final class AppModel: ObservableObject {
    enum Page { case main, sources, settings }

    @Published var page: Page = .main {
        didSet { updateSampling() }
    }
    @Published var isPoppedOut = false
    @Published private(set) var selection: SourceSelection
    @Published private(set) var status: CaptureStatus = .idle
    @Published private(set) var monitorPoint: MonitorPoint
    @Published private(set) var formatSummary = ""

    /// The EQ button: route the selected source through the app instead of only listening.
    /// Not saved between launches while passthrough is still being tested.
    @Published private(set) var passthroughWanted = false
    /// Set while passthrough is really running, e.g. "48 kHz · buffer 512 frames (10.7 ms)".
    @Published private(set) var passthroughSummary = ""
    /// Why passthrough isn't running even though it was asked for. Empty otherwise.
    @Published private(set) var passthroughNote = ""
    /// A one-line measurement shown a couple of seconds after passthrough starts (testing aid).
    @Published private(set) var passthroughDiagnostics = ""

    let devices = AudioDeviceList()
    let meters = LevelMeterStore()
    let rta = RTAStore()

    /// Wired up by AppDelegate; toggles between dropdown and standalone window.
    var onTogglePopOut: (() -> Void)?

    private static let monitorPointKey = "monitorPoint"
    private let engine = AudioCaptureEngine()
    private var lastDefaultOutput = HAL.unknownID

    init() {
        selection = SourceSelection.load()
        monitorPoint = MonitorPoint(
            rawValue: UserDefaults.standard.string(forKey: Self.monitorPointKey) ?? ""
        ) ?? .pre
        lastDefaultOutput = devices.defaultOutputID

        meters.gainProvider = { [weak self] in
            self?.currentOutputGain() ?? OutputGain()
        }
        rta.gainProvider = { [weak self] in
            self?.meters.gain ?? OutputGain()
        }

        devices.onChange = { [weak self] in
            self?.devicesChanged()
        }
        engine.onPassthroughTrip = { [weak self] in
            Task { @MainActor in self?.passthroughTripped() }
        }
        engine.onPassthroughDiagnostics = { [weak self] text in
            Task { @MainActor in self?.passthroughDiagnostics = text }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.engine.stop() }
        }

        // Release the audio devices while asleep and restart once the hardware is back.
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSleep() }
        }
        workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWake() }
        }

        startCapture()
    }

    // MARK: - Display helpers

    var sourceTitle: String {
        switch selection.kind {
        case .system:
            return "System Audio"
        case .outputDevice:
            return "Output: " + (currentDevice()?.name ?? selection.name ?? "Unknown")
        case .inputDevice:
            return "Input: " + (currentDevice()?.name ?? selection.name ?? "Unknown")
        }
    }

    var sourceIcon: String {
        switch selection.kind {
        case .system: return "speaker.wave.2.fill"
        case .outputDevice: return "hifispeaker.fill"
        case .inputDevice: return "mic.fill"
        }
    }

    // MARK: - Selection

    func selectSystem() {
        setSelection(SourceSelection(kind: .system, uid: nil, name: nil, channelPair: 0))
    }

    func select(_ device: AudioDeviceInfo, kind: SourceSelection.Kind) {
        if selection.kind == kind && selection.uid == device.uid { return }
        setSelection(SourceSelection(kind: kind, uid: device.uid, name: device.name, channelPair: 0))
    }

    func selectChannelPair(_ pair: Int) {
        var updated = selection
        updated.channelPair = pair
        setSelection(updated)
    }

    // MARK: - Visibility

    private var popoverVisible = false
    private var windowVisible = false

    func setPopoverVisible(_ visible: Bool) {
        popoverVisible = visible
        updateSampling()
    }

    func setWindowVisible(_ visible: Bool) {
        windowVisible = visible
        updateSampling()
    }

    /// The meters and RTA only run while the main page is actually on screen.
    private func updateSampling() {
        let active = (popoverVisible || windowVisible) && page == .main
        meters.setActive(active)
        rta.setActive(active)
    }

    /// Passthrough needs a specific output or input device, not "System Audio".
    var passthroughAvailable: Bool {
        selection.kind != .system
    }

    func setPassthrough(_ on: Bool) {
        guard on != passthroughWanted else { return }
        passthroughWanted = on
        passthroughNote = ""
        startCapture()
    }

    private func passthroughTripped() {
        guard passthroughWanted else { return }
        passthroughWanted = false
        startCapture()
        passthroughNote = "Passthrough was stopped because the level ran away (a feedback loop?). Your audio is back to normal."
    }

    func setMonitorPoint(_ point: MonitorPoint) {
        guard point != monitorPoint else { return }
        monitorPoint = point
        UserDefaults.standard.set(point.rawValue, forKey: Self.monitorPointKey)
        meters.refreshGain()
    }

    /// Gain of the output device's volume / mute controls, when measuring post-volume.
    private func currentOutputGain() -> OutputGain {
        guard monitorPoint == .post else { return OutputGain() }
        let deviceID: AudioObjectID?
        switch selection.kind {
        case .system:
            deviceID = volumeDevice(for: devices.defaultOutputID)
        case .outputDevice:
            deviceID = currentDevice().flatMap { volumeDevice(for: $0.id) }
        case .inputDevice:
            deviceID = nil
        }
        guard let deviceID else { return OutputGain() }
        return HAL.outputGain(for: deviceID)
    }

    /// Multi-Output / aggregate devices have no volume of their own, so use their main sub-device.
    private func volumeDevice(for id: AudioObjectID) -> AudioObjectID? {
        guard id != HAL.unknownID else { return nil }
        if let uid = HAL.clockDeviceUID(for: id), let device = devices.device(uid: uid) {
            return device.id
        }
        return id
    }

    private func setSelection(_ newValue: SourceSelection) {
        guard newValue != selection else { return }
        selection = newValue
        newValue.save()
        startCapture()
        meters.refreshGain()
    }

    private func currentDevice() -> AudioDeviceInfo? {
        guard let uid = selection.uid else { return nil }
        return devices.device(uid: uid)
    }

    // MARK: - Capture control

    func startCapture() {
        engine.stop()
        passthroughSummary = ""
        passthroughNote = ""
        passthroughDiagnostics = ""

        switch selection.kind {
        case .system:
            if passthroughWanted {
                passthroughNote = "Passthrough needs an output or input device selected, not System Audio."
            }
            let id = devices.defaultOutputID
            begin(.systemTap(clockDeviceID: id == HAL.unknownID ? nil : id))

        case .outputDevice:
            guard let device = currentDevice(), device.outputChannels > 0 else {
                status = .waiting("Waiting for \(selection.name ?? "the selected output")…")
                return
            }
            begin(.outputTap(deviceID: device.id), passthrough: passthroughOptions(for: device))

        case .inputDevice:
            guard let device = currentDevice(), device.inputChannels > 0 else {
                status = .waiting("Waiting for \(selection.name ?? "the selected input")…")
                return
            }
            let requested = selection
            requestMicrophone { [weak self] granted in
                guard let self, self.selection == requested else { return }
                if granted {
                    self.begin(.input(deviceID: device.id), passthrough: self.passthroughOptions(for: device))
                } else {
                    self.status = .failed(
                        "Microphone access is off. Allow RTABar in System Settings → Privacy & Security → Microphone."
                    )
                }
            }
        }
    }

    /// Checks that passthrough makes sense for this device and returns where the audio should go.
    /// Returns nil (with a note explaining why) when it can't or shouldn't run.
    private func passthroughOptions(for device: AudioDeviceInfo) -> PassthroughOptions? {
        guard passthroughWanted else { return nil }

        switch selection.kind {
        case .system:
            passthroughNote = "Passthrough needs an output or input device selected, not System Audio."
            return nil

        case .outputDevice:
            // The audio is played back straight to this device, so Multi-Output devices work
            // too (untested: tell me what happens).
            let method = PassthroughMethod(rawValue: UserDefaults.standard.integer(forKey: "passthroughMethod")) ?? .allAudio
            return PassthroughOptions(method: method, destinationDeviceID: device.id)

        case .inputDevice:
            // The processed audio plays on the system's default output (where FineTune,
            // if running, picks it up like any other app).
            let outputID = devices.defaultOutputID
            guard outputID != HAL.unknownID,
                  let output = devices.devices.first(where: { $0.id == outputID }),
                  output.outputChannels > 0 else {
                passthroughNote = "There's no default output device to play the processed audio on."
                return nil
            }
            if HAL.isAggregate(outputID) {
                passthroughNote = "The default output is a Multi-Output or aggregate device, which passthrough can't use yet. Set a real device as the default output."
                return nil
            }
            if output.uid == device.uid && output.transport == UInt32(kAudioDeviceTransportTypeVirtual) {
                passthroughNote = "\(device.name) is both the input and the default output, so the audio would loop back into itself."
                return nil
            }
            return PassthroughOptions(destinationDeviceID: outputID)
        }
    }

    private func begin(_ target: CaptureTarget, passthrough: PassthroughOptions? = nil) {
        do {
            try engine.start(
                target: target,
                channelPair: selection.channelPair,
                accumulator: meters.accumulator,
                ring: rta.ring,
                passthrough: passthrough
            )
            status = .running
            formatSummary = engine.formatSummary
            passthroughSummary = engine.passthroughSummary
            rta.reset(sampleRate: engine.sampleRate)
        } catch {
            engine.stop()
            formatSummary = ""
            passthroughSummary = ""
            if passthrough != nil {
                // Don't leave the user without meters: say what went wrong and listen instead.
                passthroughWanted = false
                passthroughNote = "Passthrough couldn't start: \(error.localizedDescription)"
                begin(target)
            } else {
                status = .failed(error.localizedDescription)
            }
        }
    }

    private func requestMicrophone(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in completion(granted) }
            }
        default:
            completion(false)
        }
    }

    private func handleSleep() {
        engine.stop()
        formatSummary = ""
        status = .waiting("Paused while the Mac sleeps…")
    }

    private func handleWake() {
        status = .waiting("Resuming after sleep…")
        Task { @MainActor [weak self] in
            // Give the audio hardware a moment to come back.
            try? await Task.sleep(for: .seconds(2))
            self?.devices.refresh()
            self?.startCapture()
        }
    }

    private func devicesChanged() {
        objectWillChange.send()   // let views re-read the device list

        let defaultOutput = devices.defaultOutputID
        let defaultChanged = defaultOutput != lastDefaultOutput
        lastDefaultOutput = defaultOutput

        switch status {
        case .running:
            switch selection.kind {
            case .system:
                if defaultChanged { startCapture() }
            case .outputDevice, .inputDevice:
                if currentDevice() == nil {
                    engine.stop()
                    passthroughSummary = ""
                    status = .waiting("\(selection.name ?? "Device") disconnected. Waiting for it to return…")
                } else if defaultChanged && passthroughWanted && selection.kind == .inputDevice {
                    startCapture()   // the passthrough destination is the default output
                }
            }
        case .waiting:
            startCapture()
        case .failed:
            if selection.kind == .system && defaultChanged { startCapture() }
        case .idle:
            break
        }
    }
}
