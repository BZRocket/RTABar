import SwiftUI

/// Settings page with General, Level Meter, RTA and About tabs.
/// Everything is stored with @AppStorage, so the meters and the RTA pick changes up immediately.
struct SettingsView: View {
    private enum Tab: String, CaseIterable, Identifiable {
        case general, levelMeter, rta, about

        var id: String { rawValue }

        var title: String {
            switch self {
            case .general: return "General"
            case .levelMeter: return "Level Meter"
            case .rta: return "RTA"
            case .about: return "About"
            }
        }

        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .levelMeter: return "chart.bar.fill"
            case .rta: return "waveform"
            case .about: return "info.circle"
            }
        }
    }

    @EnvironmentObject private var model: AppModel
    @State private var tab: Tab = .general

    // General
    @AppStorage(SettingsKey.popOutOnTop) private var popOutOnTop = SettingsDefault.popOutOnTop
    @AppStorage(SettingsKey.refreshRate) private var refreshRate = SettingsDefault.refreshRate
    @AppStorage("passthroughMethod") private var passthroughMethod = 0
    @State private var launchAtLogin = LoginItem.isEnabled
    @State private var loginMessage: String?

    // Level meter
    @AppStorage(SettingsKey.accentHex) private var accentHex = SettingsDefault.accentHex
    @AppStorage(SettingsKey.meterMinDB) private var meterMinDB = SettingsDefault.meterMinDB
    @AppStorage(SettingsKey.meterHold) private var meterHold = SettingsDefault.meterHold
    @AppStorage(SettingsKey.meterResponse) private var meterResponse = SettingsDefault.meterResponse

    // RTA
    @AppStorage(SettingsKey.rtaHex) private var rtaHex = SettingsDefault.rtaHex
    @AppStorage(SettingsKey.rtaStyle) private var style = SettingsDefault.rtaStyle
    @AppStorage(SettingsKey.rtaBands) private var bands = SettingsDefault.rtaBands
    @AppStorage(SettingsKey.rtaResponse) private var response = SettingsDefault.rtaResponse
    @AppStorage(SettingsKey.rtaSlope) private var slope = SettingsDefault.rtaSlope
    @AppStorage(SettingsKey.rtaPeakHold) private var peakHold = SettingsDefault.rtaPeakHold
    @AppStorage(SettingsKey.rtaMinDB) private var minDB = SettingsDefault.rtaMinDB
    @AppStorage(SettingsKey.rtaMaxDB) private var maxDB = SettingsDefault.rtaMaxDB
    @AppStorage(SettingsKey.rtaOffsetDB) private var offsetDB = SettingsDefault.rtaOffsetDB

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                IconButton(systemName: "chevron.left", help: "Back") {
                    model.page = .main
                }
                Text("Settings")
                    .font(.headline)
                Spacer()
            }

            tabBar

            if tab == .about {
                AboutView()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        switch tab {
                        case .general: generalTab
                        case .levelMeter: levelMeterTab
                        case .rta: rtaTab
                        case .about: EmptyView()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(16)
        .onAppear { launchAtLogin = LoginItem.isEnabled }
    }

    // MARK: - Tab bar

    private var tabBar: some View {
        HStack(spacing: 6) {
            ForEach(Tab.allCases) { item in
                Button {
                    tab = item
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.icon)
                            .font(.system(size: 15))
                        Text(item.title)
                            .font(.system(size: 10, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .foregroundStyle(tab == item ? Color(hex: accentHex) : Color.secondary)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(tab == item ? Color.white.opacity(0.1) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Tabs

    @ViewBuilder
    private var generalTab: some View {
        section("Startup") {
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
        }

        section("Performance") {
            pickerRow("Refresh rate", selection: $refreshRate, options: [
                ("10 fps", 10), ("15 fps", 15), ("20 fps", 20), ("30 fps", 30),
            ])
            Text("Lower rates use less CPU. The meters and RTA only update while they are on screen.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        section("Passthrough (testing)") {
            pickerRow("Capture method", selection: $passthroughMethod, options: [
                ("All audio", 0), ("This device only", 1),
            ])
            Text("Applies the next time you turn EQ on. \"All audio\" captures everything playing on the Mac except RTABar and plays it on the selected output.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        section("Pop-out window") {
            Toggle("Keep on top of other windows", isOn: $popOutOnTop)
                .font(.system(size: 13))
        }

        Button("Reset all settings to defaults") {
            resetAll()
        }
    }

    @ViewBuilder
    private var levelMeterTab: some View {
        section("Color") {
            SwatchRow(hex: $accentHex)
            Text("Also used for highlights elsewhere in the app.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }

        section("Display") {
            pickerRow("Range below full scale", selection: $meterMinDB, options: [
                ("40 dB", -40.0), ("60 dB", -60.0), ("80 dB", -80.0), ("100 dB", -100.0),
            ])
            pickerRow("Peak hold", selection: $meterHold, options: [
                ("Off", 0.0), ("1.5 s", 1.5), ("3 s", 3.0), ("5 s", 5.0),
            ])
            pickerRow("RMS response", selection: $meterResponse, options: [
                ("Fast", 0.1), ("Medium", 0.3), ("Slow", 1.0),
            ])
        }
    }

    @ViewBuilder
    private var rtaTab: some View {
        section("Color") {
            SwatchRow(hex: $rtaHex)
        }

        section("Appearance") {
            pickerRow("Style", selection: $style, options: [
                ("Bars", "bars"), ("Line", "line"), ("Filled", "filled"),
            ])
            Toggle("Peak hold", isOn: $peakHold)
                .font(.system(size: 13))
        }

        section("Analysis") {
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

        section("Scale") {
            sliderRow("Range top", value: $maxDB, range: -20...12)
            sliderRow("Range bottom", value: $minDB, range: -120 ... -30)
            sliderRow("dB offset", value: $offsetDB, range: -24...24)
        }
    }

    // MARK: - Actions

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

    private func resetAll() {
        popOutOnTop = SettingsDefault.popOutOnTop
        refreshRate = SettingsDefault.refreshRate

        accentHex = SettingsDefault.accentHex
        meterMinDB = SettingsDefault.meterMinDB
        meterHold = SettingsDefault.meterHold
        meterResponse = SettingsDefault.meterResponse

        rtaHex = SettingsDefault.rtaHex
        style = SettingsDefault.rtaStyle
        bands = SettingsDefault.rtaBands
        response = SettingsDefault.rtaResponse
        slope = SettingsDefault.rtaSlope
        peakHold = SettingsDefault.rtaPeakHold
        minDB = SettingsDefault.rtaMinDB
        maxDB = SettingsDefault.rtaMaxDB
        offsetDB = SettingsDefault.rtaOffsetDB
    }

    // MARK: - Building blocks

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
        // Room for the selection ring, which sits outside the swatch and would otherwise be clipped.
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
    }
}
