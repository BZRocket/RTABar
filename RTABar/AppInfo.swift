import Foundation

/// Facts shown on the About tab. Fill in the two empty strings before you publish.
enum AppInfo {
    /// e.g. "https://github.com/yourname/RTABar". Leave empty to hide the GitHub buttons.
    static let repositoryURLString = "https://github.com/BZRocket/RTABar"

    /// e.g. your name. Leave empty to show only the license.
    static let copyrightHolder = "BZRocket"

    static let copyrightYear = "2026"
    static let licenseName = "GPL-3.0"

    static var repositoryURL: URL? {
        repositoryURLString.isEmpty ? nil : URL(string: repositoryURLString)
    }

    static var issuesURL: URL? {
        repositoryURL?.appendingPathComponent("issues")
    }

    static var versionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Version \(version) (\(build))"
    }

    static var licenseLine: String {
        copyrightHolder.isEmpty
            ? licenseName
            : "\(licenseName)  ·  © \(copyrightYear) \(copyrightHolder)"
    }
}
