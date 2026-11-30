import Combine
import Foundation

/// Drives the spectrum display at 30 fps while a panel is visible.
@MainActor
final class RTAStore: ObservableObject {
    @Published private(set) var spectrum = Spectrum()

    /// Mono (L+R)/2 samples written by the audio thread.
    let ring = SampleRing()

    /// Supplies the output-volume gain to apply (unity when measuring pre-volume).
    var gainProvider: (() -> OutputGain)?

    private let analyzer = SpectrumAnalyzer()
    private var sampleRate = 48000.0
    private var timer: Timer?
    private var viewers = 0
    private let interval = 1.0 / 30.0

    func reset(sampleRate: Double) {
        self.sampleRate = sampleRate > 0 ? sampleRate : 48000
        ring.clear()
        analyzer.reset()
    }

    func attach() {
        viewers += 1
        guard timer == nil else { return }
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func detach() {
        viewers = max(0, viewers - 1)
        guard viewers == 0 else { return }
        timer?.invalidate()
        timer = nil
        spectrum = Spectrum()
    }

    private func tick() {
        let g = gainProvider?() ?? OutputGain()
        let linear = max(0.5 * (g.left + g.right), 0)
        let gainDB: Float = linear > 0 ? 20 * log10(linear) : -120
        spectrum = analyzer.process(
            ring: ring,
            sampleRate: sampleRate,
            dt: interval,
            config: RTAConfig.load(),
            gainDB: gainDB
        )
    }
}
