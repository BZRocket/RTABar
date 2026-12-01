import SwiftUI

/// Shared geometry so the static grid and the live spectrum line up.
private enum RTALayout {
    static func plot(in size: CGSize) -> CGRect {
        CGRect(
            x: 32, y: 6,
            width: max(0, size.width - 32 - 12),
            height: max(0, size.height - 6 - 18)
        )
    }
}

/// Real-time analyzer: log-frequency axis, dB scale, bars / line / filled styles.
/// The grid (with its text labels) is its own view so it is not redrawn on every frame.
struct RTAView: View {
    @ObservedObject var store: RTAStore
    @AppStorage(SettingsKey.rtaMinDB) private var minDB = SettingsDefault.rtaMinDB
    @AppStorage(SettingsKey.rtaMaxDB) private var maxDB = SettingsDefault.rtaMaxDB
    @AppStorage(SettingsKey.rtaStyle) private var style = SettingsDefault.rtaStyle
    @AppStorage(SettingsKey.rtaHex) private var colorHex = SettingsDefault.rtaHex

    var body: some View {
        let spectrum = store.spectrum

        ZStack {
            RTAGrid(minDB: minDB, maxDB: maxDB)
                .equatable()
            RTASpectrumLayer(
                spectrum: spectrum,
                minDB: minDB,
                maxDB: maxDB,
                style: style,
                color: Color(hex: colorHex)
            )
            .drawingGroup()   // render the spectrum on the GPU instead of Core Graphics
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.black.opacity(0.35))
        )
        .overlay(alignment: .topTrailing) {
            if let label = store.peakText {
                Text(label)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.6))
                    .padding(.top, 10)
                    .padding(.trailing, 18)
            }
        }
    }

}

// MARK: - Grid (static)

private struct RTAGrid: View, Equatable {
    let minDB: Double
    let maxDB: Double

    private static let gridFrequencies: [Double] = [20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000]

    var body: some View {
        Canvas { context, size in
            let plot = RTALayout.plot(in: size)
            let gridColor = Color.white.opacity(0.08)
            let labelColor = Color.white.opacity(0.4)

            for f in Self.gridFrequencies {
                let x = plot.minX + plot.width * CGFloat(log10(f / 20) / 3)
                var line = Path()
                line.move(to: CGPoint(x: x, y: plot.minY))
                line.addLine(to: CGPoint(x: x, y: plot.maxY))
                context.stroke(line, with: .color(gridColor), lineWidth: 1)

                let label = f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))"
                context.draw(
                    Text(label).font(.system(size: 9)).foregroundStyle(labelColor),
                    at: CGPoint(x: x, y: plot.maxY + 4),
                    anchor: .top
                )
            }

            let span = maxDB - minDB
            guard span > 0 else { return }
            var db = (maxDB / 10).rounded(.down) * 10
            while db >= minDB {
                let y = plot.minY + plot.height * CGFloat((maxDB - db) / span)
                var line = Path()
                line.move(to: CGPoint(x: plot.minX, y: y))
                line.addLine(to: CGPoint(x: plot.maxX, y: y))
                context.stroke(line, with: .color(gridColor), lineWidth: 1)

                context.draw(
                    Text("\(Int(db))").font(.system(size: 9)).foregroundStyle(labelColor),
                    at: CGPoint(x: plot.minX - 5, y: y),
                    anchor: .trailing
                )
                db -= 10
            }
        }
    }
}

// MARK: - Spectrum (redrawn every frame)

private struct RTASpectrumLayer: View {
    let spectrum: Spectrum
    let minDB: Double
    let maxDB: Double
    let style: String
    let color: Color

    var body: some View {
        Canvas { context, size in
            draw(&context, plot: RTALayout.plot(in: size))
        }
    }

    private func draw(_ context: inout GraphicsContext, plot: CGRect) {
        guard spectrum.levels.count > 1, spectrum.freqs.count == spectrum.levels.count,
              maxDB > minDB, plot.width > 0 else { return }
        guard (spectrum.levels.max() ?? -200) > Float(minDB) else { return }   // nothing to draw

        func xFor(_ f: Float) -> CGFloat {
            plot.minX + plot.width * CGFloat(log10(Double(f) / 20) / 3)
        }
        func yFor(_ db: Float) -> CGFloat {
            let clamped = min(max(Double(db), minDB), maxDB)
            return plot.minY + plot.height * CGFloat((maxDB - clamped) / (maxDB - minDB))
        }

        var xs = spectrum.freqs.map(xFor)
        var ys = spectrum.levels.map(yFor)
        let showPeaks = spectrum.peaks.count == spectrum.levels.count
        var peakYs: [CGFloat] = showPeaks ? spectrum.peaks.map(yFor) : []

        // More points than pixels (raw mode): keep one per pixel column, the loudest bin in it.
        // This caps the work per frame no matter how fine the resolution is.
        if xs.count > Int(plot.width) {
            var dx: [CGFloat] = []
            var dy: [CGFloat] = []
            var dp: [CGFloat] = []
            var lastColumn = Int.min
            for i in 0..<xs.count {
                let column = Int(xs[i].rounded(.down))
                if column == lastColumn, let last = dx.indices.last {
                    dy[last] = min(dy[last], ys[i])
                    if showPeaks { dp[last] = min(dp[last], peakYs[i]) }
                } else {
                    dx.append(xs[i])
                    dy.append(ys[i])
                    if showPeaks { dp.append(peakYs[i]) }
                    lastColumn = column
                }
            }
            xs = dx
            ys = dy
            peakYs = dp
        }

        let count = xs.count
        guard count > 1 else { return }

        if style == "bars" {
            var bars = Path()
            var marks = Path()
            for i in 0..<count {
                let left = i == 0 ? xs[0] - (xs[1] - xs[0]) / 2 : (xs[i - 1] + xs[i]) / 2
                let right = i == count - 1 ? xs[i] + (xs[i] - xs[i - 1]) / 2 : (xs[i] + xs[i + 1]) / 2
                let top = ys[i]
                if top < plot.maxY {
                    bars.addRect(CGRect(x: left + 0.5, y: top, width: max(1, right - left - 1), height: plot.maxY - top))
                }
                if showPeaks && peakYs[i] < plot.maxY {
                    marks.move(to: CGPoint(x: left + 0.5, y: peakYs[i]))
                    marks.addLine(to: CGPoint(x: right - 0.5, y: peakYs[i]))
                }
            }
            context.fill(bars, with: .color(color.opacity(0.85)))
            if showPeaks {
                context.stroke(marks, with: .color(Color.white.opacity(0.7)), lineWidth: 1.5)
            }
            return
        }

        var line = Path()
        line.move(to: CGPoint(x: xs[0], y: ys[0]))
        for i in 1..<count {
            line.addLine(to: CGPoint(x: xs[i], y: ys[i]))
        }

        if style == "filled" {
            var area = line
            area.addLine(to: CGPoint(x: xs[count - 1], y: plot.maxY))
            area.addLine(to: CGPoint(x: xs[0], y: plot.maxY))
            area.closeSubpath()
            context.fill(
                area,
                with: .linearGradient(
                    Gradient(colors: [color.opacity(0.65), color.opacity(0.08)]),
                    startPoint: CGPoint(x: 0, y: plot.minY),
                    endPoint: CGPoint(x: 0, y: plot.maxY)
                )
            )
        }
        context.stroke(line, with: .color(color), lineWidth: 1.5)

        if showPeaks {
            var peakLine = Path()
            peakLine.move(to: CGPoint(x: xs[0], y: peakYs[0]))
            for i in 1..<count {
                peakLine.addLine(to: CGPoint(x: xs[i], y: peakYs[i]))
            }
            context.stroke(peakLine, with: .color(Color.white.opacity(0.55)), lineWidth: 1)
        }
    }
}
