import SwiftUI

/// About tab: icon, name, version, links and license.
struct AboutView: View {
    var body: some View {
        VStack(spacing: 10) {
            Spacer(minLength: 8)

            AboutIcon()
                .frame(width: 84, height: 84)

            Text("RTABar")
                .font(.system(size: 22, weight: .semibold))

            Text(AppInfo.versionString)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)

            Text("A real-time analyzer and level meter for the audio on your Mac.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)

            Spacer(minLength: 8)

            HStack(spacing: 10) {
                if let url = AppInfo.repositoryURL {
                    linkButton("Star on GitHub", icon: "star", url: url)
                }
                if let url = AppInfo.issuesURL {
                    linkButton("Report an Issue", icon: "exclamationmark.bubble", url: url)
                }
            }

            Text(AppInfo.licenseLine)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func linkButton(_ title: String, icon: String, url: URL) -> some View {
        Button {
            NSWorkspace.shared.open(url)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.white.opacity(0.1)))
        }
        .buttonStyle(.plain)
    }
}

/// Placeholder app icon drawn in SwiftUI (replace with a real icon in the asset catalog later).
private struct AboutIcon: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 19, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(hex: "1B1B2F"), Color(hex: "3A2A55")],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            RoundedRectangle(cornerRadius: 19, style: .continuous)
                .stroke(Color.white.opacity(0.15), lineWidth: 1)
            Image(systemName: "waveform")
                .font(.system(size: 38, weight: .semibold))
                .foregroundStyle(Color(hex: "C084FC"))
        }
    }
}
