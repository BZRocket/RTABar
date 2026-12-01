import Accelerate
import Foundation

/// RTA settings read from UserDefaults (written by the settings page via @AppStorage).
struct RTAConfig: Equatable {
    var bandsPerOctave = SettingsDefault.rtaBands      // 0 = raw FFT bins
    var responseSeconds = SettingsDefault.rtaResponse  // power-averaging time constant
    var slopeDBPerOctave = SettingsDefault.rtaSlope    // tilt around 1 kHz
    var peakHold = SettingsDefault.rtaPeakHold
    var offsetDB = SettingsDefault.rtaOffsetDB

    static func load() -> RTAConfig {
        let d = UserDefaults.standard
        var c = RTAConfig()
        if d.object(forKey: SettingsKey.rtaBands) != nil { c.bandsPerOctave = d.integer(forKey: SettingsKey.rtaBands) }
        if d.object(forKey: SettingsKey.rtaResponse) != nil { c.responseSeconds = d.double(forKey: SettingsKey.rtaResponse) }
        if d.object(forKey: SettingsKey.rtaSlope) != nil { c.slopeDBPerOctave = d.double(forKey: SettingsKey.rtaSlope) }
        if d.object(forKey: SettingsKey.rtaPeakHold) != nil { c.peakHold = d.bool(forKey: SettingsKey.rtaPeakHold) }
        if d.object(forKey: SettingsKey.rtaOffsetDB) != nil { c.offsetDB = d.double(forKey: SettingsKey.rtaOffsetDB) }
        return c
    }
}

/// One frame of display data. `freqs`, `levels` and `peaks` line up index for index.
struct Spectrum {
    var freqs: [Float] = []
    var levels: [Float] = []   // dBFS (full-scale sine = 0 dB)
    var peaks: [Float] = []    // empty when peak hold is off
}

/// Windowed FFT analyzer. Levels are calibrated so a full-scale sine reads 0 dB:
/// bands sum the power of the bins they cover; raw mode shows individual bin amplitudes.
final class SpectrumAnalyzer {
    static let fftSize = 8192
    private static let log2n: vDSP_Length = 13   // 2^13 = 8192

    private let n = SpectrumAnalyzer.fftSize
    private let setup: FFTSetup
    private let window: [Float]
    private let s1: Float   // sum of window
    private let s2: Float   // sum of squared window

    private var input: [Float]
    private var windowed: [Float]
    private var real: [Float]
    private var imag: [Float]
    private var mags: [Float]
    private var avgMags: [Float]
    private var diff: [Float]
    private var next: [Float]
    private var hasAverage = false
    private var silentSeconds = 0.0

    private var currentRate = 0.0
    private var currentBands = -1
    private var freqs: [Float] = []
    private var bands: [Band] = []
    private var holdDB: [Float] = []
    private var holdAge: [Float] = []

    /// How one display point is computed from the FFT bins.
    private struct Band {
        /// Bands narrower than 3 bins are interpolated between bins instead of summed,
        /// so neighbouring bands don't end up sharing identical bins (which looks like steps).
        var narrow = false
        var position = 0.0           // center in bin units (narrow bands)
        var start = 0                // first bin summed (wide bands); the bin itself in raw mode
        var end = 0                  // last bin summed
        var startWeight: Float = 1   // fraction of the first / last bin inside the band
        var endWeight: Float = 1
    }

    init() {
        let size = SpectrumAnalyzer.fftSize
        guard let fftSetup = vDSP_create_fftsetup(SpectrumAnalyzer.log2n, FFTRadix(kFFTRadix2)) else {
            fatalError("Couldn't create the FFT setup")
        }
        setup = fftSetup

        let twoPi = 2 * Float.pi
        let w: [Float] = (0..<size).map { i in 0.5 - 0.5 * cos(twoPi * Float(i) / Float(size)) }
        window = w
        s1 = w.reduce(0, +)
        s2 = w.reduce(0) { $0 + $1 * $1 }

        input = [Float](repeating: 0, count: size)
        windowed = [Float](repeating: 0, count: size)
        real = [Float](repeating: 0, count: size / 2)
        imag = [Float](repeating: 0, count: size / 2)
        mags = [Float](repeating: 0, count: size / 2)
        avgMags = [Float](repeating: 0, count: size / 2)
        diff = [Float](repeating: 0, count: size / 2)
        next = [Float](repeating: 0, count: size / 2)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
    }

    func reset() {
        silentSeconds = 0
        hasAverage = false
        for k in 0..<avgMags.count { avgMags[k] = 0 }
        for i in 0..<holdDB.count {
            holdDB[i] = -200
            holdAge[i] = 0
        }
    }

    /// Returns nil when there is nothing new to show (long digital silence), so the caller can skip redrawing.
    func process(ring: SampleRing, sampleRate: Double, dt: Double, config: RTAConfig, gainDB: Float) -> Spectrum? {
        if sampleRate != currentRate || config.bandsPerOctave != currentBands {
            rebuildBands(sampleRate: sampleRate, bandsPerOctave: config.bandsPerOctave)
        }
        let count = freqs.count
        guard count > 0 else { return Spectrum() }

        input.withUnsafeMutableBufferPointer { buffer in
            ring.readLatest(into: buffer.baseAddress!, count: buffer.count)
        }

        // After digital silence has fully decayed (levels and peak holds), stop doing any work.
        var loudest: Float = 0
        input.withUnsafeBufferPointer { buffer in
            vDSP_maxmgv(buffer.baseAddress!, 1, &loudest, vDSP_Length(buffer.count))
        }
        if loudest == 0 {
            silentSeconds += dt
            if silentSeconds > 12.5 { return nil }
        } else {
            silentSeconds = 0
        }

        computeMagnitudes()

        // Average the power over time (the "response" setting).
        if hasAverage {
            let tau = max(0.005, config.responseSeconds)
            var alpha = Float(1 - exp(-dt / tau))
            let half = vDSP_Length(avgMags.count)
            // avg += (mags - avg) * alpha
            vDSP_vsub(avgMags, 1, mags, 1, &diff, 1, half)
            vDSP_vsma(diff, 1, &alpha, avgMags, 1, &next, 1, half)
            swap(&avgMags, &next)
        } else {
            avgMags = mags
            hasAverage = true
        }

        let norm = 1 / (2 * Float(n) * s2)       // vDSP squared magnitudes -> mean-square power per bin
        let rawOffset = 20 * log10(s1)           // makes an on-bin full-scale sine read 0 dB
        let slope = Float(config.slopeDBPerOctave)
        let extra = Float(config.offsetDB) + gainDB
        let rawMode = config.bandsPerOctave == 0
        let step = Float(dt)

        var levels = [Float](repeating: -120, count: count)
        for i in 0..<count {
            var value: Float
            let band = bands[i]
            if rawMode {
                value = 10 * log10(max(avgMags[band.start], 1e-12)) - rawOffset
            } else if band.narrow {
                value = interpolatedLevel(at: band.position, norm: norm)
            } else {
                var sum = band.startWeight * avgMags[band.start]
                if band.end > band.start + 1 {
                    for k in (band.start + 1)..<band.end {
                        sum += avgMags[k]
                    }
                }
                sum += band.endWeight * avgMags[band.end]
                value = 10 * log10(max(2 * sum * norm, 1e-12))
            }
            if slope != 0 {
                value += slope * log2(freqs[i] / 1000)
            }
            value += extra
            levels[i] = value

            // Peak hold: sticks for 1.5 s, then falls at 12 dB/s.
            if value >= holdDB[i] {
                holdDB[i] = value
                holdAge[i] = 0
            } else {
                holdAge[i] += step
                if holdAge[i] > 1.5 {
                    holdDB[i] = max(value, holdDB[i] - 12 * step)
                }
            }
        }

        return Spectrum(freqs: freqs, levels: levels, peaks: config.peakHold ? holdDB : [])
    }

    // MARK: - FFT

    private func computeMagnitudes() {
        let half = n / 2
        vDSP_vmul(input, 1, window, 1, &windowed, 1, vDSP_Length(n))

        windowed.withUnsafeBufferPointer { windowedPointer in
            real.withUnsafeMutableBufferPointer { realPointer in
                imag.withUnsafeMutableBufferPointer { imagPointer in
                    mags.withUnsafeMutableBufferPointer { magsPointer in
                        var split = DSPSplitComplex(
                            realp: realPointer.baseAddress!,
                            imagp: imagPointer.baseAddress!
                        )
                        windowedPointer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { complexPointer in
                            vDSP_ctoz(complexPointer, 2, &split, 1, vDSP_Length(half))
                        }
                        vDSP_fft_zrip(setup, &split, 1, SpectrumAnalyzer.log2n, FFTDirection(kFFTDirection_Forward))
                        vDSP_zvmags(&split, 1, magsPointer.baseAddress!, 1, vDSP_Length(half))
                    }
                }
            }
        }
        mags[0] = 0   // slot 0 packs DC and Nyquist together; ignore it
    }

    // MARK: - Narrow-band interpolation

    /// Level of the 3 bins around `k` (about one window main lobe), in dB.
    private func lobeLevel(_ k: Int, norm: Float) -> Float {
        let lo = max(0, k - 1)
        let hi = min(avgMags.count - 1, k + 1)
        var sum: Float = 0
        if lo <= hi {
            for j in lo...hi {
                sum += avgMags[j]
            }
        }
        return 10 * log10(max(2 * sum * norm, 1e-12))
    }

    /// Smooth (Catmull-Rom) interpolation of the lobe level at a fractional bin position,
    /// kept between its two nearest neighbours so it never overshoots.
    private func interpolatedLevel(at position: Double, norm: Float) -> Float {
        let k = Int(position.rounded(.down))
        let t = Float(position - Double(k))
        let y0 = lobeLevel(k - 1, norm: norm)
        let y1 = lobeLevel(k, norm: norm)
        let y2 = lobeLevel(k + 1, norm: norm)
        let y3 = lobeLevel(k + 2, norm: norm)
        let curve = y1 + 0.5 * t * (y2 - y0 + t * (2 * y0 - 5 * y1 + 4 * y2 - y3 + t * (3 * (y1 - y2) + y3 - y0)))
        return min(max(curve, min(y1, y2)), max(y1, y2))
    }

    // MARK: - Bands

    private func rebuildBands(sampleRate: Double, bandsPerOctave: Int) {
        currentRate = sampleRate
        currentBands = bandsPerOctave

        let binWidth = sampleRate / Double(n)
        let lastBin = n / 2 - 1

        var newFreqs: [Float] = []
        var newBands: [Band] = []

        if bandsPerOctave == 0 {
            let first = max(1, Int(ceil(20 / binWidth)))
            let last = min(lastBin, Int(floor(20000 / binWidth)))
            if first <= last {
                for k in first...last {
                    newFreqs.append(Float(Double(k) * binWidth))
                    newBands.append(Band(start: k, end: k))
                }
            }
        } else {
            let b = Double(bandsPerOctave)
            let firstIndex = Int(ceil(b * log2(20.0 / 1000.0)))
            let lastIndex = Int(floor(b * log2(20000.0 / 1000.0)))
            for index in firstIndex...lastIndex {
                let center = 1000 * pow(2.0, Double(index) / b)
                if center >= sampleRate / 2 { break }
                // Band edges in bin units (bin k is centered on k and spans k-0.5 ... k+0.5).
                let lowBin = center * pow(2.0, -0.5 / b) / binWidth
                let highBin = center * pow(2.0, 0.5 / b) / binWidth

                if highBin - lowBin < 3 {
                    // Narrower than the window's main lobe: interpolate between bins.
                    let position = center / binWidth
                    if position < 1 || position > Double(lastBin) - 1 { continue }
                    newFreqs.append(Float(center))
                    newBands.append(Band(narrow: true, position: position))
                } else {
                    var start = Int((lowBin + 0.5).rounded(.down))
                    var end = Int((highBin + 0.5).rounded(.down))
                    var startWeight = Float(min(1, max(0, Double(start) + 0.5 - lowBin)))
                    var endWeight = Float(min(1, max(0, highBin - (Double(end) - 0.5))))
                    if start < 1 {
                        start = 1
                        startWeight = 1
                    }
                    if end > lastBin {
                        end = lastBin
                        endWeight = 1
                    }
                    if start >= end { continue }
                    newFreqs.append(Float(center))
                    newBands.append(Band(start: start, end: end, startWeight: startWeight, endWeight: endWeight))
                }
            }
        }

        freqs = newFreqs
        bands = newBands
        holdDB = [Float](repeating: -200, count: newFreqs.count)
        holdAge = [Float](repeating: 0, count: newFreqs.count)
    }
}
