import AppKit

/// LOFT runs as a menu bar agent (`LSUIElement`), so macOS does not bring its windows forward on its own:
/// opening Settings from the menu, or coming back from a keychain prompt or a sheet, could leave the
/// window behind other apps. Every path that should show Settings goes through here.
@MainActor
enum SettingsWindowFocus {
    static let title = "LOFT Settings"

    static func settingsWindow(in windows: [NSWindow] = NSApp.windows) -> NSWindow? {
        windows.first { window in
            window.identifier?.rawValue.hasPrefix(SetupWindowView.windowID) == true || window.title == title
        }
    }

    /// Right after `openWindow` the window may not exist yet, so the request is repeated on the next turns of the run loop.
    static func bringForward() {
        raise()
        Task { @MainActor in
            for _ in 0..<3 {
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(50))
                raise()
            }
        }
    }

    /// Only acts while Settings is open: a closed window stays closed.
    static func keepForward() {
        guard let window = settingsWindow(), window.isVisible else { return }
        let front = window.attachedSheet ?? window
        guard !NSApp.isActive || !front.isKeyWindow else { return }
        raise()
    }

    private static func raise() {
        NSApp.activate()
        guard let window = settingsWindow() else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.orderFrontRegardless()
        (window.attachedSheet ?? window).makeKeyAndOrderFront(nil)
    }
}
