import SwiftUI

/// Settings page. Everything here is stored with @AppStorage, so the meters and
/// the RTA pick changes up immediately.
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel

    @AppStorage(SettingsKey.accentHex) private var accentHex = SettingsDefault.accentHex
    @AppStorage(SettingsKey.rtaHex) private var rtaHex = SettingsDefault.rtaHex
    @AppStorage(SettingsKey.rtaStyle) private var style = SettingsDefault.rtaStyle
    @AppStorage(SettingsKey.rtaBands) private var bands = SettingsDefault.rtaBands
    @AppStorage(SettingsKey.rtaResponse) private var response = SettingsDefault.rtaResponse
    @AppStorage(SettingsKey.rtaSlope) private var slope = SettingsDefault.rtaSlope
    @AppStorage(SettingsKey.rtaPeakHold) private var peakHold = SettingsDefault.rtaPeakHold
    @AppStorage(SettingsKey.rtaMinDB) private var minDB = SettingsDefault.rtaMinDB
    @AppStorage(SettingsKey.rtaMaxDB) private var maxDB = SettingsDefault.rtaMaxDB
    @AppStorage(SettingsKey.rtaOffsetDB) private var offsetDB = SettingsDefault.rtaOffsetDB
    @AppStorage(SettingsKey.popOutOnTop) private var popOutOnTop = SettingsDefault.popOutOnTop

    @State private var launchAtLogin = LoginItem.isEnabled
    @State private var loginMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                IconButton(systemName: "chevron.left", help: "Back") {
                    model.page = .main
                }
                Text("Settings")
                    .font(.headline)
                Spacer()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    section("General") {
                        Toggle("Launch at login", isOn: Binding(
                            get: { launchAtLogin },
                            set: { setLaunchAtLogin($0) }
                        ))
                        .font(.system(size: 13))

                        if let loginMessage {
                            Text(loginMessage)
                                .font(.system(size: 11))
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                            Button("Open Login Items settings") {
                                LoginItem.openSystemSettings()
                            }
                        }

                        Toggle("Keep pop-out window on top", isOn: $popOutOnTop)
                            .font(.system(size: 13))
                    }

                    section("Colors") {
                        labeled("Meters") { SwatchRow(hex: $accentHex) }
                        labeled("RTA") { SwatchRow(hex: $rtaHex) }
                    }

                    section("RTA appearance") {
                        pickerRow("Style", selection: $style, options: [
                            ("Bars", "bars"), ("Line", "line"), ("Filled", "filled"),
                        ])
                        Toggle("Peak hold", isOn: $peakHold)
                            .font(.system(size: 13))
                    }

                    section("RTA analysis") {
                        pickerRow("Resolution (bands per octave)", selection: $bands, options: [
                            ("Raw", 0), ("1/24", 24), ("1/12", 12), ("1/6", 6), ("1/3", 3), ("1 oct", 1),
                        ])
                        pickerRow("Response", selection: $response, options: [
                            ("Fast", 0.12), ("Medium", 0.35), ("Slow", 1.0),
                        ])
                        pickerRow("Slope compensation", selection: $slope, options: [
                            ("Off", 0.0), ("+3 dB/oct", 3.0), ("+4.5 dB/oct", 4.5),
                        ])
                    }

                    section("RTA scale") {
                        sliderRow("Range top", value: $maxDB, range: -20...12)
                        sliderRow("Range bottom", value: $minDB, range: -120 ... -30)
                        sliderRow("dB offset", value: $offsetDB, range: -24...24)
                    }

                    Button("Reset to defaults") {
                        accentHex = SettingsDefault.accentHex
                        rtaHex = SettingsDefault.rtaHex
                        style = SettingsDefault.rtaStyle
                        bands = SettingsDefault.rtaBands
                        response = SettingsDefault.rtaResponse
                        slope = SettingsDefault.rtaSlope
                        peakHold = SettingsDefault.rtaPeakHold
                        minDB = SettingsDefault.rtaMinDB
                        maxDB = SettingsDefault.rtaMaxDB
                        offsetDB = SettingsDefault.rtaOffsetDB
                        popOutOnTop = SettingsDefault.popOutOnTop
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .onAppear { launchAtLogin = LoginItem.isEnabled }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        loginMessage = nil
        do {
            try LoginItem.setEnabled(enabled)
        } catch {
            loginMessage = "Couldn't change this setting: \(error.localizedDescription)"
        }
        launchAtLogin = LoginItem.isEnabled
        if enabled && LoginItem.status == .requiresApproval {
            loginMessage = "macOS needs your approval: turn on RTABar in System Settings → General → Login Items."
        }
    }

    private func section<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func labeled<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 13))
                .frame(width: 60, alignment: .leading)
            content()
        }
    }

    private func pickerRow<T: Hashable>(
        _ title: String,
        selection: Binding<T>,
        options: [(String, T)]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13))
            Picker(title, selection: selection) {
                ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                    Text(option.0).tag(option.1)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13))
                .frame(width: 100, alignment: .leading)
            Slider(value: value, in: range, step: 1)
            Text("\(Int(value.wrappedValue)) dB")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 60, alignment: .trailing)
        }
    }
}

private struct SwatchRow: View {
    @Binding var hex: String

    var body: some View {
        HStack(spacing: 12) {
            ForEach(Theme.accentPresets) { preset in
                Circle()
                    .fill(Color(hex: preset.hex))
                    .frame(width: 22, height: 22)
                    .overlay(
                        Circle()
                            .stroke(Color.white, lineWidth: hex == preset.hex ? 2 : 0)
                            .padding(-4)
                    )
                    .contentShape(Circle())
                    .onTapGesture { hex = preset.hex }
                    .help(preset.name)
            }
        }
        .padding(.vertical, 4)
    }
}
