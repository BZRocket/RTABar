import SwiftUI

enum SettingsKey {
    static let accentHex = "accentHex"
    static let rtaMinDB = "rtaMinDB"
    static let rtaMaxDB = "rtaMaxDB"
    static let rtaOffsetDB = "rtaOffsetDB"
    static let rtaBands = "rtaBands"
    static let rtaResponse = "rtaResponse"
    static let rtaSlope = "rtaSlope"
    static let rtaPeakHold = "rtaPeakHold"
    static let rtaStyle = "rtaStyle"
    static let rtaHex = "rtaHex"
    static let popOutOnTop = "popOutOnTop"
    static let meterMinDB = "meterMinDB"
    static let meterHold = "meterHold"
    static let meterResponse = "meterResponse"
    static let refreshRate = "refreshRate"
}

enum SettingsDefault {
    static let accentHex = "9B59B6"
    static let rtaMinDB = -90.0
    static let rtaMaxDB = 0.0
    static let rtaOffsetDB = 0.0
    static let rtaBands = 6          // bands per octave; 0 = raw FFT bins
    static let rtaResponse = 0.35    // seconds
    static let rtaSlope = 0.0        // dB per octave around 1 kHz
    static let rtaPeakHold = true
    static let rtaStyle = "filled"   // bars | line | filled
    static let rtaHex = "9B59B6"
    static let popOutOnTop = false
    static let meterMinDB = -60.0     // bottom of the level meter, dBFS
    static let meterHold = 1.5        // peak hold seconds; 0 = off
    static let meterResponse = 0.3    // RMS averaging time constant, seconds
    static let refreshRate = 20       // display updates per second
}

enum Refresh {
    /// Seconds between display updates, from the "Refresh rate" setting.
    static func interval() -> Double {
        let d = UserDefaults.standard
        let fps = d.object(forKey: SettingsKey.refreshRate) != nil
            ? d.integer(forKey: SettingsKey.refreshRate)
            : SettingsDefault.refreshRate
        return 1.0 / Double(min(60, max(5, fps)))
    }
}

struct AccentPreset: Identifiable {
    let name: String
    let hex: String
    var id: String { hex }
}

enum Theme {
    static let accentPresets: [AccentPreset] = [
        AccentPreset(name: "Purple", hex: "9B59B6"),
        AccentPreset(name: "Blue", hex: "3B82F6"),
        AccentPreset(name: "Teal", hex: "14B8A6"),
        AccentPreset(name: "Green", hex: "4ADE80"),
        AccentPreset(name: "Orange", hex: "F59E0B"),
        AccentPreset(name: "Red", hex: "EF4444"),
        AccentPreset(name: "White", hex: "E5E7EB"),
    ]
}

extension Color {
    /// Creates a color from a 6-digit RGB hex string such as "9B59B6".
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var value: UInt64 = 0xFFFFFF
        if cleaned.count == 6 {
            Scanner(string: cleaned).scanHexInt64(&value)
        }
        self.init(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            opacity: 1
        )
    }
}
