import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let model = AppModel()
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var popOutWindow: NSWindow?
    private var lastPopoverClose = Date.distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        model.onTogglePopOut = { [weak self] in self?.togglePopOut() }
        setUpStatusItem()
        setUpPopover()

        // Apply the "keep on top" setting live when it changes.
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyWindowPreferences() }
        }
    }

    // MARK: - Status item

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "RTABar")
            button.target = self
            button.action = #selector(statusItemClicked(_:))
        }
        statusItem = item
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        // If the pop-out window is open, the icon just brings it forward.
        if let window = popOutWindow, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        if popover.isShown {
            popover.performClose(sender)
        } else if Date().timeIntervalSince(lastPopoverClose) > 0.25 {
            // The time check stops a click that just dismissed the popover
            // from immediately re-opening it.
            showPopover()
        }
    }

    // MARK: - Popover

    private func setUpPopover() {
        let hosting = NSHostingController(rootView: PanelView().environmentObject(model))
        hosting.sizingOptions = []
        popover.contentViewController = hosting
        popover.contentSize = NSSize(width: PanelMetrics.width, height: PanelMetrics.height)
        popover.behavior = .transient
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.delegate = self
    }

    private func showPopover() {
        guard let button = statusItem?.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverDidShow(_ notification: Notification) {
        model.setPopoverVisible(true)
    }

    func popoverDidClose(_ notification: Notification) {
        lastPopoverClose = Date()
        model.setPopoverVisible(false)
    }

    // MARK: - Pop-out window

    private func togglePopOut() {
        if model.isPoppedOut {
            popOutWindow?.close()   // windowWillClose resets isPoppedOut
            showPopover()
        } else {
            popOut()
        }
    }

    private func popOut() {
        popover.performClose(nil)
        let window = popOutWindow ?? makePopOutWindow()
        popOutWindow = window
        model.isPoppedOut = true
        window.makeKeyAndOrderFront(nil)
        model.setWindowVisible(true)
        NSApp.activate()
    }

    private func makePopOutWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: PanelView().environmentObject(model))
        hosting.sizingOptions = []
        let window = NSWindow(contentViewController: hosting)
        window.title = "RTABar"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: PanelMetrics.width, height: PanelMetrics.height))
        window.contentMinSize = NSSize(width: PanelMetrics.minWidth, height: PanelMetrics.minHeight)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.delegate = self
        window.collectionBehavior.insert(.fullScreenAuxiliary)
        window.level = Self.popOutLevel()

        // Remember where the window was last placed and how big it was.
        if !window.setFrameUsingName("RTABarPopOut") {
            window.center()
        }
        _ = window.setFrameAutosaveName("RTABarPopOut")

        // Enforce the minimum size, including for a frame restored from an older session.
        let minFrame = Self.minimumFrameSize(for: window)
        var frame = window.frame
        if frame.width < minFrame.width || frame.height < minFrame.height {
            frame.size.width = max(frame.width, minFrame.width)
            frame.size.height = max(frame.height, minFrame.height)
            window.setFrame(frame, display: false)
        }
        window.minSize = minFrame
        window.contentMinSize = NSSize(width: PanelMetrics.minWidth, height: PanelMetrics.minHeight)
        return window
    }

    private static func minimumFrameSize(for window: NSWindow) -> NSSize {
        window.frameRect(
            forContentRect: NSRect(x: 0, y: 0, width: PanelMetrics.minWidth, height: PanelMetrics.minHeight)
        ).size
    }

    /// Belt and braces: never let the user drag the window below the minimum size.
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard sender === popOutWindow else { return frameSize }
        let minFrame = Self.minimumFrameSize(for: sender)
        return NSSize(
            width: max(frameSize.width, minFrame.width),
            height: max(frameSize.height, minFrame.height)
        )
    }

    private static func popOutLevel() -> NSWindow.Level {
        UserDefaults.standard.bool(forKey: SettingsKey.popOutOnTop) ? .floating : .normal
    }

    private func applyWindowPreferences() {
        popOutWindow?.level = Self.popOutLevel()
    }

    func windowWillClose(_ notification: Notification) {
        model.isPoppedOut = false
        model.setWindowVisible(false)
    }

    /// Covered by other windows, minimized or on another Space: nothing to draw.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === popOutWindow else { return }
        model.setWindowVisible(window.isVisible && window.occlusionState.contains(.visible))
    }
}
