import SwiftUI

@main
struct RTABarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // All UI is owned by AppDelegate (status item, popover, pop-out window).
        // SwiftUI still needs at least one scene.
        Settings { EmptyView() }
    }
}
