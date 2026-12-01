import Combine
import Foundation

/// Drives the spectrum display while a panel is visible. The timer only runs
/// while something is on screen.
@MainActor
final class RTAStore: ObservableObject {
    @Published private(set) var spectrum = Spectrum()
    /// Loudest band, e.g. "1.00 kHz  -6.0 dB". Refreshed a few times a second so the text doesn't flicker.
    @Published private(set) var peakText: String?

    /// Mono (L+R)/2 samples written by the audio thread.
    let ring = SampleRing()

    /// Supplies the output-volume gain to apply (unity when measuring pre-volume).
    var gainProvider: (() -> OutputGain)?

    private let analyzer = SpectrumAnalyzer()
    private var sampleRate = 48000.0
    private var timer: Timer?
    private var tickCount = 0
    private var peakClock = 0.0
    private var interval = Refresh.interval()

    func reset(sampleRate: Double) {
        self.sampleRate = sampleRate > 0 ? sampleRate : 48000
        ring.clear()
        analyzer.reset()
    }

    /// Starts or stops the display timer.
    func setActive(_ active: Bool) {
        if active {
            guard timer == nil else { return }
            tickCount = 0
            analyzer.reset()
            startTimer()
        } else {
            guard timer != nil else { return }
            timer?.invalidate()
            timer = nil
            spectrum = Spectrum()
            peakText = nil
        }
    }

    private func startTimer() {
        timer?.invalidate()
        interval = Refresh.interval()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        guard timer != nil else { return }
        tickCount += 1
        // Pick up a changed refresh rate about once a second.
        if tickCount % 20 == 0, Refresh.interval() != interval {
            startTimer()
        }

        let g = gainProvider?() ?? OutputGain()
        let linear = max(0.5 * (g.left + g.right), 0)
        let gainDB: Float = linear > 0 ? 20 * log10(linear) : -120
        guard let result = analyzer.process(
            ring: ring,
            sampleRate: sampleRate,
            dt: interval,
            config: RTAConfig.load(),
            gainDB: gainDB
        ) else {
            // Long silence: nothing changes, so don't redraw.
            if peakText != nil { peakText = nil }
            return
        }
        spectrum = result

        peakClock += interval
        if peakClock >= 0.2 {
            peakClock = 0
            let text = Self.peakLabel(for: result)
            if text != peakText { peakText = text }
        }
    }

    private static func peakLabel(for spectrum: Spectrum) -> String? {
        let d = UserDefaults.standard
        let minDB = d.object(forKey: SettingsKey.rtaMinDB) != nil
            ? d.double(forKey: SettingsKey.rtaMinDB)
            : SettingsDefault.rtaMinDB
        guard let top = spectrum.levels.max(),
              top > Float(minDB),
              let index = spectrum.levels.firstIndex(of: top),
              index < spectrum.freqs.count else { return nil }
        let f = spectrum.freqs[index]
        let freqText = f >= 1000 ? String(format: "%.2f kHz", f / 1000) : String(format: "%.0f Hz", f)
        return freqText + String(format: "  %.1f dB", top)
    }
}
