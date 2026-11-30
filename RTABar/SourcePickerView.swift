import CoreAudio
import SwiftUI

/// Page for choosing what to analyze. Outputs (system audio and output devices)
/// and inputs are on separate tabs.
struct SourcePickerView: View {
    private enum Tab {
        case output, input
    }

    @EnvironmentObject private var model: AppModel
    @AppStorage(SettingsKey.accentHex) private var accentHex = SettingsDefault.accentHex
    @State private var tab: Tab = .output

    private var accent: Color { Color(hex: accentHex) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                IconButton(systemName: "chevron.left", help: "Back") {
                    model.page = .main
                }
                Text("Audio Source")
                    .font(.headline)
                Spacer()
            }

            tabBar

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if tab == .output {
                        outputContent
                    } else {
                        inputContent
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .onAppear {
            // Open on the tab that holds the current source.
            tab = model.selection.kind == .inputDevice ? .input : .output
        }
    }

    // MARK: - Tabs

    private var tabBar: some View {
        HStack(spacing: 4) {
            tabButton(.output, title: "Outputs", icon: "speaker.wave.2.fill")
            tabButton(.input, title: "Inputs", icon: "mic.fill")
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.07)))
    }

    private func tabButton(_ value: Tab, title: String, icon: String) -> some View {
        Button {
            tab = value
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.system(size: 12, weight: .semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .foregroundStyle(tab == value ? Color.primary : Color.secondary)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(tab == value ? Color.white.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Outputs tab

    @ViewBuilder
    private var outputContent: some View {
        section("Measure level") {
            Picker("Measure level", selection: Binding(
                get: { model.monitorPoint },
                set: { model.setMonitorPoint($0) }
            )) {
                Text("Pre-volume").tag(MonitorPoint.pre)
                Text("Post-volume").tag(MonitorPoint.post)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text("Pre-volume is the digital signal before the output device's volume control. Post-volume applies that volume (and mute), which is closer to what you hear.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        section("System") {
            SourceRow(
                icon: "speaker.wave.3.fill",
                title: "System Audio",
                detail: "Everything playing on this Mac",
                selected: model.selection.kind == .system,
                accent: accent
            ) {
                model.selectSystem()
            }
        }

        section("Output devices") {
            ForEach(model.devices.outputDevices) { device in
                deviceRow(device, kind: .outputDevice)
            }
        }
    }

    // MARK: - Inputs tab

    @ViewBuilder
    private var inputContent: some View {
        section("Input devices (BlackHole, mics, interfaces)") {
            if model.devices.inputDevices.isEmpty {
                Text("No input devices found.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            ForEach(model.devices.inputDevices) { device in
                deviceRow(device, kind: .inputDevice)
            }
        }
    }

    // MARK: - Rows

    @ViewBuilder
    private func deviceRow(_ device: AudioDeviceInfo, kind: SourceSelection.Kind) -> some View {
        let channels = kind == .inputDevice ? device.inputChannels : device.outputChannels
        let selected = model.selection.kind == kind && model.selection.uid == device.uid

        VStack(alignment: .leading, spacing: 8) {
            SourceRow(
                icon: Self.icon(for: device, kind: kind),
                title: device.name,
                detail: "\(channels) ch",
                selected: selected,
                accent: accent
            ) {
                model.select(device, kind: kind)
            }
            if selected && channels > 2 {
                ChannelPairPicker(
                    channelCount: channels,
                    selected: model.selection.channelPair,
                    accent: accent
                ) { pair in
                    model.selectChannelPair(pair)
                }
                .padding(.leading, 42)
            }
        }
    }

    private func section<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private static func icon(for device: AudioDeviceInfo, kind: SourceSelection.Kind) -> String {
        switch device.transport {
        case UInt32(kAudioDeviceTransportTypeBuiltIn):
            return kind == .inputDevice ? "mic.fill" : "laptopcomputer"
        case UInt32(kAudioDeviceTransportTypeBluetooth), UInt32(kAudioDeviceTransportTypeBluetoothLE):
            return "headphones"
        case UInt32(kAudioDeviceTransportTypeUSB):
            return "cable.connector"
        case UInt32(kAudioDeviceTransportTypeVirtual):
            return "waveform.circle"
        case UInt32(kAudioDeviceTransportTypeAggregate):
            return "square.stack.3d.up"
        default:
            return kind == .inputDevice ? "mic.fill" : "hifispeaker.fill"
        }
    }
}

private struct SourceRow: View {
    let icon: String
    let title: String
    let detail: String
    let selected: Bool
    let accent: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 14))
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.white.opacity(0.1)))

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(accent)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 9)
                    .fill(Color.white.opacity(selected ? 0.1 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Pills for choosing which stereo pair of a multi-channel device to analyze.
private struct ChannelPairPicker: View {
    let channelCount: Int
    let selected: Int
    let accent: Color
    let onSelect: (Int) -> Void

    var body: some View {
        let pairs = (channelCount + 1) / 2
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(0..<pairs, id: \.self) { index in
                Button {
                    onSelect(index)
                } label: {
                    Text(label(for: index))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(index == selected ? accent.opacity(0.9) : Color.white.opacity(0.1))
                        )
                        .foregroundStyle(index == selected ? Color.black : Color.secondary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func label(for index: Int) -> String {
        let first = index * 2 + 1
        let second = min(first + 1, channelCount)
        return first == second ? "\(first)" : "\(first)–\(second)"
    }
}
