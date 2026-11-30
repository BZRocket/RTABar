import SwiftUI

enum MeterScale {
    /// Headroom above 0 dBFS, so over-range levels stay visible instead of pinning the bar.
    static let maxDB = 12.0

    /// Maps dBFS to 0...1 across the visible meter range.
    static func fraction(_ db: Double, minDB: Double) -> CGFloat {
        CGFloat(min(1, max(0, (db - minDB) / (maxDB - minDB))))
    }
}

/// One horizontal meter bar: RMS (solid), peak (dim), and a peak-hold tick.
/// Values are absolute dBFS; nothing is normalized. The region above 0 dBFS is red.
struct LevelMeterView: View {
    let label: String
    let channel: MeterChannel
    let accent: Color

    @AppStorage(SettingsKey.meterMinDB) private var minDB = SettingsDefault.meterMinDB
    @AppStorage(SettingsKey.meterHold) private var holdSeconds = SettingsDefault.meterHold

    var body: some View {
        let useHold = holdSeconds > 0
        // With peak hold off, show the live peak instead of the held one.
        let peakValue = useHold ? channel.holdDB : channel.peakDB

        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 12)

            GeometryReader { geo in
                let width = geo.size.width
                let zeroX = width * MeterScale.fraction(0, minDB: minDB)
                let peakX = width * MeterScale.fraction(channel.peakDB, minDB: minDB)
                let rmsX = width * MeterScale.fraction(channel.rmsDB, minDB: minDB)
                let holdX = width * MeterScale.fraction(channel.holdDB, minDB: minDB)

                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.white.opacity(0.1))
                    // Over-range zone (above 0 dBFS)
                    Rectangle()
                        .fill(Color.red.opacity(0.14))
                        .frame(width: max(0, width - zeroX))
                        .offset(x: zeroX)
                    Rectangle()
                        .fill(accent.opacity(0.35))
                        .frame(width: peakX)
                    Rectangle()
                        .fill(accent)
                        .frame(width: rmsX)
                    if peakX > zeroX {
                        Rectangle()
                            .fill(Color.red.opacity(0.6))
                            .frame(width: peakX - zeroX)
                            .offset(x: zeroX)
                    }
                    if rmsX > zeroX {
                        Rectangle()
                            .fill(Color.red)
                            .frame(width: rmsX - zeroX)
                            .offset(x: zeroX)
                    }
                    // 0 dBFS marker
                    Rectangle()
                        .fill(Color.white.opacity(0.35))
                        .frame(width: 1)
                        .offset(x: zeroX)
                    if useHold && channel.holdDB > minDB {
                        Rectangle()
                            .fill(channel.holdDB >= -0.1 ? Color.red : Color.white.opacity(0.85))
                            .frame(width: 2)
                            .offset(x: max(0, holdX - 2))
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 8)

            VStack(alignment: .trailing, spacing: 0) {
                Text("pk  " + Self.format(peakValue))
                    .foregroundStyle(peakValue >= -0.1 ? Color.red : Color.secondary)
                Text("rms " + Self.format(channel.rmsDB))
                    .foregroundStyle(Color.secondary)
            }
            .font(.system(size: 9, design: .monospaced))
            .frame(width: 76, alignment: .trailing)
            .help("Sample peak (pk) and RMS in dBFS")
        }
    }

    private static func format(_ db: Double) -> String {
        db <= -90 ? "  -∞ dB" : String(format: "%5.1f dB", db)
    }
}
