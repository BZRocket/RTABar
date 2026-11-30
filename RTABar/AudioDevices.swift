import Combine
import CoreAudio
import Foundation

struct AudioDeviceInfo: Identifiable, Hashable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let inputChannels: Int
    let outputChannels: Int
    let transport: UInt32
}

/// Live list of every Core Audio device (including BlackHole and Multi-Output
/// devices), updated when devices appear, disappear, or the default output changes.
@MainActor
final class AudioDeviceList: ObservableObject {
    @Published private(set) var devices: [AudioDeviceInfo] = []
    @Published private(set) var defaultOutputID = HAL.unknownID

    /// Called after the device list or default output changed.
    var onChange: (() -> Void)?

    init() {
        refresh()
        installListeners()
    }

    var inputDevices: [AudioDeviceInfo] { devices.filter { $0.inputChannels > 0 } }
    var outputDevices: [AudioDeviceInfo] { devices.filter { $0.outputChannels > 0 } }

    func device(uid: String) -> AudioDeviceInfo? {
        devices.first { $0.uid == uid }
    }

    func refresh() {
        let ids: [AudioObjectID] = HAL.getArray(
            HAL.systemObject, kAudioHardwarePropertyDevices, default: AudioObjectID(0)
        )

        var found: [AudioDeviceInfo] = []
        for id in ids {
            if let hidden: UInt32 = HAL.get(id, kAudioDevicePropertyIsHidden, default: UInt32(0)),
               hidden != 0 {
                continue
            }
            guard let uid = HAL.string(id, kAudioDevicePropertyDeviceUID) else { continue }
            let name = HAL.string(id, kAudioObjectPropertyName) ?? uid
            // Skip the private devices this app creates for taps.
            if name.hasPrefix("RTABar") { continue }

            let inputs = HAL.channelCount(id, scope: kAudioObjectPropertyScopeInput)
            let outputs = HAL.channelCount(id, scope: kAudioObjectPropertyScopeOutput)
            if inputs == 0 && outputs == 0 { continue }

            let transport: UInt32 = HAL.get(
                id, kAudioDevicePropertyTransportType, default: UInt32(0)
            ) ?? 0
            found.append(AudioDeviceInfo(
                id: id, uid: uid, name: name,
                inputChannels: inputs, outputChannels: outputs, transport: transport
            ))
        }
        found.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        let defaultOutput: AudioObjectID = HAL.get(
            HAL.systemObject, kAudioHardwarePropertyDefaultOutputDevice, default: AudioObjectID(0)
        ) ?? HAL.unknownID

        var changed = false
        if found != devices { devices = found; changed = true }
        if defaultOutput != defaultOutputID { defaultOutputID = defaultOutput; changed = true }
        if changed { onChange?() }
    }

    private func installListeners() {
        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
        ]
        for selector in selectors {
            var addr = HAL.address(selector)
            _ = AudioObjectAddPropertyListenerBlock(HAL.systemObject, &addr, DispatchQueue.main) { [weak self] _, _ in
                Task { @MainActor in self?.refresh() }
            }
        }
    }
}
