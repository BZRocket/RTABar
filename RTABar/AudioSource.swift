import Foundation

/// Which audio the app is analyzing. Persisted between launches.
struct SourceSelection: Codable, Equatable {
    enum Kind: String, Codable {
        case system        // everything playing on the Mac (global tap)
        case outputDevice  // audio being sent to a specific output device (device tap)
        case inputDevice   // an input device such as BlackHole, a mic or an interface
    }

    var kind: Kind = .system
    var uid: String? = nil
    var name: String? = nil
    var channelPair: Int = 0   // 0 = channels 1-2, 1 = channels 3-4, ...

    private static let defaultsKey = "sourceSelection"

    static func load() -> SourceSelection {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let value = try? JSONDecoder().decode(SourceSelection.self, from: data) else {
            return SourceSelection()
        }
        return value
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

/// Where in the chain output levels are measured.
enum MonitorPoint: String {
    case pre    // before the output device's volume control (the digital signal being sent)
    case post   // after it (closer to what you actually hear)
}

enum CaptureStatus: Equatable {
    case idle
    case running
    case waiting(String)   // selected device isn't present; will start when it appears
    case failed(String)
}
