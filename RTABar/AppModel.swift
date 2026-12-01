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

        switch selection.kind {
        case .system:
            let id = devices.defaultOutputID
            begin(.systemTap(clockDeviceID: id == HAL.unknownID ? nil : id))

        case .outputDevice:
            guard let device = currentDevice(), device.outputChannels > 0 else {
                status = .waiting("Waiting for \(selection.name ?? "the selected output")…")
                return
            }
            begin(.outputTap(deviceID: device.id))

        case .inputDevice:
            guard let device = currentDevice(), device.inputChannels > 0 else {
                status = .waiting("Waiting for \(selection.name ?? "the selected input")…")
                return
            }
            let requested = selection
            requestMicrophone { [weak self] granted in
                guard let self, self.selection == requested else { return }
                if granted {
                    self.begin(.input(deviceID: device.id))
                } else {
                    self.status = .failed(
                        "Microphone access is off. Allow RTABar in System Settings → Privacy & Security → Microphone."
                    )
                }
            }
        }
    }

    private func begin(_ target: CaptureTarget) {
        do {
            try engine.start(
                target: target,
                channelPair: selection.channelPair,
                accumulator: meters.accumulator,
                ring: rta.ring
            )
            status = .running
            formatSummary = engine.formatSummary
            rta.reset(sampleRate: engine.sampleRate)
        } catch {
            engine.stop()
            formatSummary = ""
            status = .failed(error.localizedDescription)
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
                    status = .waiting("\(selection.name ?? "Device") disconnected. Waiting for it to return…")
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
