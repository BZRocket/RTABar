import SwiftUI

enum MeterScale {
    /// Headroom above 0 dBFS, so over-range levels stay visible instead of pinning the bar.
    static let maxDB = 12.0

    /// Maps dBFS to 0...1 across the visible meter range.
    static func fraction(_ db: Double, minDB: Double) -> CGFloat {
        CGFloat(min(1, max(0, (db - minDB) / (maxDB - minDB))))
    }
}

/// One meter row: label, bar, numbers. Values are absolute dBFS; nothing is normalized.
/// The bar and the numbers observe separate data, so only the bar redraws every frame.
struct LevelMeterView: View {
    let label: String
    let isLeft: Bool
    let bars: MeterValues
    let readouts: MeterValues
    let accent: Color

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 12)

            MeterBar(values: bars, isLeft: isLeft, accent: accent)
                .frame(height: 8)

            MeterReadout(values: readouts, isLeft: isLeft)
        }
    }
}

/// The bar itself: RMS (solid), peak (dim) and a peak-hold tick, drawn in one pass.
/// The region above 0 dBFS is red.
private struct MeterBar: View {
    @ObservedObject var values: MeterValues
    let isLeft: Bool
    let accent: Color

    @AppStorage(SettingsKey.meterMinDB) private var minDB = SettingsDefault.meterMinDB
    @AppStorage(SettingsKey.meterHold) private var holdSeconds = SettingsDefault.meterHold

    var body: some View {
        let channel = isLeft ? values.pair.left : values.pair.right
        let useHold = holdSeconds > 0

        Canvas { context, size in
            let w = size.width
            let h = size.height
            context.clip(to: Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: h / 2))

            func block(_ x: CGFloat, _ width: CGFloat) -> Path {
                Path(CGRect(x: x, y: 0, width: max(0, width), height: h))
            }

            let zeroX = w * MeterScale.fraction(0, minDB: minDB)
            let peakX = w * MeterScale.fraction(channel.peakDB, minDB: minDB)
            let rmsX = w * MeterScale.fraction(channel.rmsDB, minDB: minDB)
            let holdX = w * MeterScale.fraction(channel.holdDB, minDB: minDB)

            context.fill(block(0, w), with: .color(Color.white.opacity(0.1)))
            // Over-range zone (above 0 dBFS)
            context.fill(block(zeroX, w - zeroX), with: .color(Color.red.opacity(0.14)))
            context.fill(block(0, peakX), with: .color(accent.opacity(0.35)))
            context.fill(block(0, rmsX), with: .color(accent))
            if peakX > zeroX {
                context.fill(block(zeroX, peakX - zeroX), with: .color(Color.red.opacity(0.6)))
            }
            if rmsX > zeroX {
                context.fill(block(zeroX, rmsX - zeroX), with: .color(Color.red))
            }
            // 0 dBFS marker
            context.fill(block(zeroX, 1), with: .color(Color.white.opacity(0.35)))
            if useHold && channel.holdDB > minDB {
                let color = channel.holdDB >= -0.1 ? Color.red : Color.white.opacity(0.85)
                context.fill(block(max(0, holdX - 2), 2), with: .color(color))
            }
        }
    }
}

/// The pk / rms numbers, refreshed about 5 times a second.
private struct MeterReadout: View {
    @ObservedObject var values: MeterValues
    let isLeft: Bool

    @AppStorage(SettingsKey.meterHold) private var holdSeconds = SettingsDefault.meterHold

    var body: some View {
        let channel = isLeft ? values.pair.left : values.pair.right
        // With peak hold off, show the live peak instead of the held one.
        let peakValue = holdSeconds > 0 ? channel.holdDB : channel.peakDB

        VStack(alignment: .trailing, spacing: 0) {
            Text("pk  " + Self.format(peakValue))
                .foregroundStyle(peakValue >= -0.1 ? Color.red : Color.secondary)
            Text("rms " + Self.format(channel.rmsDB))
                .foregroundStyle(Color.secondary)
        }
        .font(.system(size: 9, design: .monospaced))
        .frame(width: 76, alignment: .trailing)
        .help("Sample peak (pk, held) and RMS in dBFS")
    }

    private static func format(_ db: Double) -> String {
        db <= -90 ? "  -∞ dB" : String(format: "%5.1f dB", db)
    }
}
