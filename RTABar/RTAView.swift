import SwiftUI

/// Real-time analyzer: log-frequency axis, dB scale, bars / line / filled styles.
struct RTAView: View {
    @ObservedObject var store: RTAStore
    @AppStorage(SettingsKey.rtaMinDB) private var minDB = SettingsDefault.rtaMinDB
    @AppStorage(SettingsKey.rtaMaxDB) private var maxDB = SettingsDefault.rtaMaxDB
    @AppStorage(SettingsKey.rtaStyle) private var style = SettingsDefault.rtaStyle
    @AppStorage(SettingsKey.rtaHex) private var colorHex = SettingsDefault.rtaHex

    private let gridFrequencies: [Double] = [20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000]

    var body: some View {
        let spectrum = store.spectrum
        let color = Color(hex: colorHex)

        Canvas { context, size in
            let plot = CGRect(
                x: 32, y: 6,
                width: max(0, size.width - 32 - 12),
                height: max(0, size.height - 6 - 18)
            )
            drawGrid(&context, plot: plot)
            drawSpectrum(&context, plot: plot, spectrum: spectrum, color: color)
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.black.opacity(0.35))
        )
        .overlay(alignment: .topTrailing) {
            if let label = peakLabel(spectrum) {
                Text(label)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.6))
                    .padding(.top, 10)
                    .padding(.trailing, 18)
            }
        }
    }

    /// Frequency and level of the loudest band, e.g. "1.00 kHz  -6.0 dB".
    private func peakLabel(_ spectrum: Spectrum) -> String? {
        guard let top = spectrum.levels.max(),
              top > Float(minDB),
              let index = spectrum.levels.firstIndex(of: top),
              index < spectrum.freqs.count else { return nil }
        let f = spectrum.freqs[index]
        let freqText = f >= 1000 ? String(format: "%.2f kHz", f / 1000) : String(format: "%.0f Hz", f)
        return freqText + String(format: "  %.1f dB", top)
    }

    // MARK: - Grid

    private func drawGrid(_ context: inout GraphicsContext, plot: CGRect) {
        let gridColor = Color.white.opacity(0.08)
        let labelColor = Color.white.opacity(0.4)

        for f in gridFrequencies {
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

    // MARK: - Spectrum

    private func drawSpectrum(_ context: inout GraphicsContext, plot: CGRect, spectrum: Spectrum, color: Color) {
        let count = spectrum.levels.count
        guard count > 1, spectrum.freqs.count == count, maxDB > minDB, plot.width > 0 else { return }
        guard (spectrum.levels.max() ?? -200) > Float(minDB) else { return }   // nothing to draw

        func xFor(_ f: Float) -> CGFloat {
            plot.minX + plot.width * CGFloat(log10(Double(f) / 20) / 3)
        }
        func yFor(_ db: Float) -> CGFloat {
            let clamped = min(max(Double(db), minDB), maxDB)
            return plot.minY + plot.height * CGFloat((maxDB - clamped) / (maxDB - minDB))
        }

        let xs = spectrum.freqs.map(xFor)
        let ys = spectrum.levels.map(yFor)
        let showPeaks = spectrum.peaks.count == count
        let peakYs = showPeaks ? spectrum.peaks.map(yFor) : []

        if style == "bars" {
            // With more points than pixels (raw mode), keep one bar per pixel column:
            // the loudest bin in that column. At low frequencies the bars stay one per bin.
            var bx = xs
            var by = ys
            var bp = peakYs
            if Double(count) > Double(plot.width) {
                bx = []
                by = []
                bp = []
                var lastColumn = Int.min
                for i in 0..<count {
                    let column = Int(xs[i].rounded(.down))
                    if column == lastColumn, let last = bx.indices.last {
                        by[last] = min(by[last], ys[i])
                        if showPeaks { bp[last] = min(bp[last], peakYs[i]) }
                    } else {
                        bx.append(xs[i])
                        by.append(ys[i])
                        if showPeaks { bp.append(peakYs[i]) }
                        lastColumn = column
                    }
                }
            }

            let n = bx.count
            guard n > 1 else { return }
            var bars = Path()
            var marks = Path()
            for i in 0..<n {
                let left = i == 0 ? bx[0] - (bx[1] - bx[0]) / 2 : (bx[i - 1] + bx[i]) / 2
                let right = i == n - 1 ? bx[i] + (bx[i] - bx[i - 1]) / 2 : (bx[i] + bx[i + 1]) / 2
                let top = by[i]
                if top < plot.maxY {
                    bars.addRect(CGRect(x: left + 0.5, y: top, width: max(1, right - left - 1), height: plot.maxY - top))
                }
                if showPeaks && bp[i] < plot.maxY {
                    marks.move(to: CGPoint(x: left + 0.5, y: bp[i]))
                    marks.addLine(to: CGPoint(x: right - 0.5, y: bp[i]))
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
