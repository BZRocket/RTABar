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

    /// Called from the audio thread, so it never waits: if the UI is draining right
    /// now, this block's numbers are dropped (a few ms of level data).
    func add(peakL: Float, sumSqL: Double, peakR: Float, sumSqR: Double, frames: Int) {
        _ = lock.withLockIfAvailable { (s: inout Snapshot) in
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

/// Left/right meter state, published as one value so a frame is one update.
struct MeterPair: Equatable {
    var left = MeterChannel()
    var right = MeterChannel()
}

/// Something the meter views observe. The store keeps two of these: one updated
/// every frame for the bars, one a few times a second for the numeric readouts.
@MainActor
final class MeterValues: ObservableObject {
    @Published private(set) var pair = MeterPair()

    func set(_ newValue: MeterPair) {
        pair = newValue
    }
}

/// Drives the on-screen meters while a panel is visible. The timer only runs
/// while something is on screen, so a hidden app does almost no work.
@MainActor
final class LevelMeterStore: ObservableObject {
    @Published private(set) var isSilent = false
    /// Output-volume gain currently applied to the readings (unity when measuring pre-volume).
    @Published private(set) var gain = OutputGain()

    /// Bars: updated every frame.
    let bars = MeterValues()
    /// Numbers next to the bars: updated about 5 times a second.
    let readouts = MeterValues()

    /// Supplies the gain to apply; polled a few times per second while visible.
    var gainProvider: (() -> OutputGain)?

    /// Written by the audio thread, drained here.
    let accumulator = MeterAccumulator()

    private var timer: Timer?
    private var state = MeterPair()
    private var silentTime = 0.0
    private var readoutClock = 0.0
    private var tickCount = 0
    private var interval = Refresh.interval()

    func refreshGain() {
        guard let provider = gainProvider else { return }
        let g = provider()
        if g != gain { gain = g }
    }

    /// Starts or stops the display timer.
    func setActive(_ active: Bool) {
        if active {
            guard timer == nil else { return }
            refreshGain()
            tickCount = 0
            _ = accumulator.drain()   // discard anything collected while hidden
            startTimer()
        } else {
            guard timer != nil else { return }
            timer?.invalidate()
            timer = nil
            state = MeterPair()
            bars.set(state)
            readouts.set(state)
            silentTime = 0
            readoutClock = 0
            isSilent = false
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
        if tickCount % 5 == 0 { refreshGain() }
        tickCount += 1
        // Pick up a changed refresh rate about once a second.
        if tickCount % 20 == 0, Refresh.interval() != interval {
            startTimer()
        }

        let snap = accumulator.drain()
        let gl = gain.left
        let gr = gain.right
        let config = MeterConfig.load()
        state.left.update(
            peak: snap.peakL * gl, sumSq: snap.sumSqL * Double(gl * gl), frames: snap.frames, dt: interval,
            holdSeconds: config.holdSeconds, rmsSeconds: config.rmsSeconds
        )
        state.right.update(
            peak: snap.peakR * gr, sumSq: snap.sumSqR * Double(gr * gr), frames: snap.frames, dt: interval,
            holdSeconds: config.holdSeconds, rmsSeconds: config.rmsSeconds
        )
        bars.set(state)

        readoutClock += interval
        if readoutClock >= 0.2 {
            readoutClock = 0
            readouts.set(state)
        }

        if snap.peakL == 0 && snap.peakR == 0 {
            silentTime += interval
        } else {
            silentTime = 0
        }
        let silent = silentTime > 4
        if silent != isSilent { isSilent = silent }
    }
}
