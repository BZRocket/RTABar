import Combine
import Foundation
import os

/// Collects peak / energy values from the audio thread. The UI timer drains it.
final class MeterAccumulator: @unchecked Sendable {
    struct Snapshot: Sendable {
        var peakL: Float = 0
        var peakR: Float = 0
        var sumSqL: Double = 0
        var sumSqR: Double = 0
        var frames: Int = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: Snapshot())

    func add(peakL: Float, sumSqL: Double, peakR: Float, sumSqR: Double, frames: Int) {
        lock.withLock { (s: inout Snapshot) in
            s.peakL = max(s.peakL, peakL)
            s.peakR = max(s.peakR, peakR)
            s.sumSqL += sumSqL
            s.sumSqR += sumSqR
            s.frames += frames
        }
    }

    func drain() -> Snapshot {
        lock.withLock { (s: inout Snapshot) -> Snapshot in
            let out = s
            s = Snapshot()
            return out
        }
    }
}

/// Level meter settings read from UserDefaults (written by the settings page).
struct MeterConfig {
    var holdSeconds = SettingsDefault.meterHold
    var rmsSeconds = SettingsDefault.meterResponse

    static func load() -> MeterConfig {
        let d = UserDefaults.standard
        var c = MeterConfig()
        if d.object(forKey: SettingsKey.meterHold) != nil { c.holdSeconds = d.double(forKey: SettingsKey.meterHold) }
        if d.object(forKey: SettingsKey.meterResponse) != nil { c.rmsSeconds = d.double(forKey: SettingsKey.meterResponse) }
        return c
    }
}

/// Displayed state for one meter channel, in dBFS.
struct MeterChannel: Equatable {
    static let floorDB: Double = -120

    var rmsDB: Double = MeterChannel.floorDB
    var peakDB: Double = MeterChannel.floorDB
    var holdDB: Double = MeterChannel.floorDB
    var rmsPower: Double = 0
    var holdAge: Double = 0

    mutating func update(
        peak: Float, sumSq: Double, frames: Int, dt: Double,
        holdSeconds: Double = 1.5, rmsSeconds: Double = 0.3
    ) {
        let floor = MeterChannel.floorDB
        let instPeakDB = peak > 0 ? max(floor, 20 * log10(Double(peak))) : floor
        let meanSq = frames > 0 ? sumSq / Double(frames) : 0

        // RMS: smooth the power over time (the "RMS response" setting).
        let alpha = 1 - exp(-dt / max(0.01, rmsSeconds))
        rmsPower += (meanSq - rmsPower) * alpha
        if rmsPower < 1e-14 { rmsPower = 0 }
        rmsDB = rmsPower > 0 ? max(floor, 10 * log10(rmsPower)) : floor

        // Peak: instant attack, 30 dB/s release.
        peakDB = max(instPeakDB, peakDB - 30 * dt)

        // Peak hold: sticks for the hold time, then falls at 20 dB/s.
        if instPeakDB >= holdDB {
            holdDB = instPeakDB
            holdAge = 0
        } else {
            holdAge += dt
            if holdAge > holdSeconds {
                holdDB = max(instPeakDB, holdDB - 20 * dt)
            }
        }

        peakDB = max(peakDB, floor)
        holdDB = max(holdDB, floor)
    }
}

/// Drives the on-screen meters at 30 fps while a panel is visible.
@MainActor
final class LevelMeterStore: ObservableObject {
    @Published private(set) var left = MeterChannel()
    @Published private(set) var right = MeterChannel()
    @Published private(set) var isSilent = false
    /// Output-volume gain currently applied to the readings (unity when measuring pre-volume).
    @Published private(set) var gain = OutputGain()

    /// Supplies the gain to apply; polled a few times per second while visible.
    var gainProvider: (() -> OutputGain)?

    /// Written by the audio thread, drained here.
    let accumulator = MeterAccumulator()

    private var timer: Timer?
    private var viewers = 0
    private var silentTime = 0.0
    private var tickCount = 0
    private let interval = 1.0 / 30.0

    func refreshGain() {
        guard let provider = gainProvider else { return }
        let g = provider()
        if g != gain { gain = g }
    }

    func attach() {
        viewers += 1
        guard timer == nil else { return }
        refreshGain()
        tickCount = 0
        _ = accumulator.drain()   // discard anything collected while hidden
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
        left = MeterChannel()
        right = MeterChannel()
        silentTime = 0
        isSilent = false
    }

    private func tick() {
        if tickCount % 5 == 0 { refreshGain() }   // ~6 Hz
        tickCount += 1

        let snap = accumulator.drain()
        let gl = gain.left
        let gr = gain.right
        var l = left
        var r = right
        let config = MeterConfig.load()
        l.update(
            peak: snap.peakL * gl, sumSq: snap.sumSqL * Double(gl * gl), frames: snap.frames, dt: interval,
            holdSeconds: config.holdSeconds, rmsSeconds: config.rmsSeconds
        )
        r.update(
            peak: snap.peakR * gr, sumSq: snap.sumSqR * Double(gr * gr), frames: snap.frames, dt: interval,
            holdSeconds: config.holdSeconds, rmsSeconds: config.rmsSeconds
        )
        left = l
        right = r

        if snap.peakL == 0 && snap.peakR == 0 {
            silentTime += interval
        } else {
            silentTime = 0
        }
        let silent = silentTime > 4
        if silent != isSilent { isSilent = silent }
    }
}
