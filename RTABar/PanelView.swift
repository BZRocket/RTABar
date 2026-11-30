import SwiftUI

enum PanelMetrics {
    static let width: CGFloat = 440
    static let height: CGFloat = 430
    static let minWidth: CGFloat = 380
    static let minHeight: CGFloat = 380
}

/// Root view shown both in the dropdown and in the pop-out window.
struct PanelView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            switch model.page {
            case .main: MainPanel()
            case .sources: SourcePickerView()
            case .settings: SettingsView()
            }
        }
        .frame(
            minWidth: PanelMetrics.minWidth, maxWidth: .infinity,
            minHeight: PanelMetrics.minHeight, maxHeight: .infinity
        )
    }
}

private struct MainPanel: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage(SettingsKey.accentHex) private var accentHex = SettingsDefault.accentHex

    private var accent: Color { Color(hex: accentHex) }

    var body: some View {
        VStack(spacing: 12) {
            header

            RTAView(store: model.rta)
                .frame(maxHeight: .infinity)

            MetersSection(meters: model.meters, accent: accent)

            Divider()
            footer
        }
        .padding(16)
        .onAppear {
            model.meters.attach()
            model.rta.attach()
        }
        .onDisappear {
            model.meters.detach()
            model.rta.detach()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button {
                model.page = .sources
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: model.sourceIcon)
                    Text(model.sourceTitle)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .help("Choose audio source")

            if model.selection.kind != .inputDevice {
                Button {
                    model.setMonitorPoint(model.monitorPoint == .pre ? .post : .pre)
                } label: {
                    Text(model.monitorPoint == .pre ? "Pre-vol" : "Post-vol")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(model.monitorPoint == .post ? Color.black : Color.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(model.monitorPoint == .post ? accent : Color.white.opacity(0.1))
                        )
                }
                .buttonStyle(.plain)
                .help("Measure before or after the output device's volume control. Click to switch.")
            }

            Spacer()

            IconButton(
                systemName: model.isPoppedOut ? "arrow.down.right.and.arrow.up.left" : "arrow.up.forward.app",
                help: model.isPoppedOut ? "Return to menu bar dropdown" : "Pop out into a window"
            ) {
                model.onTogglePopOut?()
            }
            IconButton(systemName: "gearshape.fill", help: "Settings") {
                model.page = .settings
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            StatusLine(
                status: model.status,
                kind: model.selection.kind,
                point: model.monitorPoint,
                format: model.formatSummary,
                meters: model.meters,
                onRetry: { model.startCapture() }
            )
            Spacer(minLength: 0)
            Button {
                NSApp.terminate(nil)
            } label: {
                Text("Quit ⌘Q")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.1)))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("q", modifiers: .command)
        }
    }
}

private struct MetersSection: View {
    @ObservedObject var meters: LevelMeterStore
    let accent: Color

    var body: some View {
        VStack(spacing: 8) {
            LevelMeterView(label: "L", channel: meters.left, accent: accent)
            LevelMeterView(label: "R", channel: meters.right, accent: accent)
        }
    }
}

private struct StatusLine: View {
    let status: CaptureStatus
    let kind: SourceSelection.Kind
    let point: MonitorPoint
    let format: String
    @ObservedObject var meters: LevelMeterStore
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(color)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                if case .failed = status {
                    pill("Retry") { onRetry() }
                }
                if let url = settingsURL {
                    pill("Open Settings") { NSWorkspace.shared.open(url) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Where to fix a permission problem, when the status points at one.
    private var settingsURL: URL? {
        switch status {
        case .failed(let text) where text.contains("Microphone"):
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .running where meters.isSilent && kind != .inputDevice:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        default:
            return nil
        }
    }

    private func pill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }

    private var message: String {
        switch status {
        case .idle:
            return "Not capturing"
        case .running:
            if meters.isSilent {
                return kind == .inputDevice
                    ? "No signal on this input."
                    : "No signal. If audio is playing, check System Settings → Privacy & Security → Screen & System Audio Recording."
            }
            var parts = ["Listening"]
            if !format.isEmpty { parts.append(format) }
            if kind != .inputDevice { parts.append(levelPointText) }
            return parts.joined(separator: " · ")
        case .waiting(let text), .failed(let text):
            return text
        }
    }

    private var levelPointText: String {
        guard point == .post else { return "pre-volume" }
        let g = meters.gain
        if !g.hasControl { return "post-volume (no volume control on this device)" }
        let linear = max(g.left, g.right)
        if linear <= 0 { return "post-volume (muted)" }
        return String(format: "post-volume %.1f dB", 20 * log10(Double(linear)))
    }

    private var color: Color {
        switch status {
        case .failed: return .red
        case .running where !meters.isSilent: return Color.secondary.opacity(0.7)
        default: return .orange
        }
    }
}

/// Small borderless icon button with a hover highlight.
struct IconButton: View {
    let systemName: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Color.white.opacity(hovering ? 0.12 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(help)
        .onHover { hovering = $0 }
    }
}
