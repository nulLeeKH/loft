import AppKit
import LOFTCore
import SwiftUI

/// Renders the real LOFT views offscreen into 2x PNGs. Compiled together with Sources/LOFT by
/// render_screenshots.sh; it never orders a window onto the screen and touches no live system.
@main
@MainActor
enum ScreenshotRenderer {
    static let scale: CGFloat = 2

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.appearance = NSAppearance(named: .aqua)

        let output = URL(filePath: CommandLine.arguments.dropFirst().first ?? "assets/screenshots", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        renderMenu(to: output.appending(path: "menubar.png"))
        renderSetup(tab: .disks, to: output.appending(path: "settings-disks.png"))
        renderSetup(tab: .accounts, to: output.appending(path: "settings-accounts.png"))
        renderSetup(tab: .timing, to: output.appending(path: "settings-timing.png"))
    }

    // MARK: Scenes

    static func renderMenu(to file: URL) {
        let view = MenuScreenshot(state: ShowcaseFixtures.menu)
            .environment(\.colorScheme, .light)
        let hosting = NSHostingView(rootView: view)
        hosting.frame.size = hosting.fittingSize
        let window = offscreenWindow(styleMask: [.borderless], content: hosting)
        window.backgroundColor = .clear
        window.isOpaque = false
        settle()
        hosting.frame.size = hosting.fittingSize
        window.setContentSize(hosting.fittingSize)
        settle()
        write(snapshot(of: hosting), to: file)
    }

    static func renderSetup(tab: SetupWindowView.Tab, to file: URL) {
        let view = SetupWindowView(state: ShowcaseFixtures.setup, initialTab: tab, initialDisk: ShowcaseFixtures.archive.id)
        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        hosting.frame.size = size
        let window = offscreenWindow(styleMask: [.titled, .closable, .miniaturizable], content: hosting)
        window.title = "LOFT Settings"
        window.setContentSize(size)
        settle()
        window.display()
        settle()
        write(composite(frame: window.contentView?.superview ?? hosting, content: hosting), to: file)
    }

    // MARK: Offscreen plumbing

    static func offscreenWindow(styleMask: NSWindow.StyleMask, content: NSView) -> NSWindow {
        let window = OffscreenWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: content.frame.size),
                              styleMask: styleMask, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = content
        content.layoutSubtreeIfNeeded()
        return window
    }

    static func settle() {
        for _ in 0..<10 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        }
    }

    static func snapshot(of view: NSView) -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let representation = blankRepresentation(size: view.bounds.size)
        view.cacheDisplay(in: view.bounds, to: representation)
        return representation
    }

    static func blankRepresentation(size: NSSize) -> NSBitmapImageRep {
        let bounds = NSRect(origin: .zero, size: size)
        let representation = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(bounds.width * scale),
            pixelsHigh: Int(bounds.height * scale),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        representation.size = bounds.size
        return representation
    }

    /// The window frame supplies the title bar and tab switcher; the content view is drawn on top of it,
    /// because the frame's own pass leaves SwiftUI's form content blank.
    static func composite(frame: NSView, content: NSView) -> NSBitmapImageRep {
        let frameImage = snapshot(of: frame)
        let contentImage = snapshot(of: content)
        let contentRect = content.convert(content.bounds, to: frame)
        let result = blankRepresentation(size: frame.bounds.size)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: result)
        frameImage.draw(in: frame.bounds)
        contentImage.draw(in: contentRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        return result
    }

    static func write(_ representation: NSBitmapImageRep, to file: URL) {
        guard let data = representation.representation(using: .png, properties: [:]) else {
            fatalError("could not encode \(file.lastPathComponent)")
        }
        do {
            try data.write(to: file)
            print("\(file.path) \(representation.pixelsWide)x\(representation.pixelsHigh)")
        } catch {
            fatalError("could not write \(file.path): \(error)")
        }
    }
}

/// Draws as the focused window so controls keep their active tint, without ever being ordered on screen.
private final class OffscreenWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var backingScaleFactor: CGFloat { ScreenshotRenderer.scale }
}

/// The menu bar strip with LOFT's glyph and the real `LOFTMenuContent` styled as an open dropdown.
private struct MenuScreenshot: View {
    let state: MenuState

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 14) {
                Spacer()
                Image(nsImage: state.icon.image())
                    .renderingMode(.template)
                    .foregroundStyle(.black.opacity(0.85))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 5).fill(.black.opacity(0.1)))
                Image(systemName: "wifi").foregroundStyle(.black.opacity(0.85))
                Text("Thu Nov 27  6:00 PM").foregroundStyle(.black.opacity(0.85))
            }
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .frame(maxWidth: .infinity)
            .background(.white.opacity(0.55))

            VStack(alignment: .leading, spacing: 2) {
                LOFTMenuContent(state: state)
                    .buttonStyle(MenuItemButtonStyle())
                    .toggleStyle(MenuCheckToggleStyle())
                    .labelsHidden()
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 12)
            .frame(width: 280, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.97)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.black.opacity(0.12), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
            .padding(.trailing, 150)
            .padding(.bottom, 36)
        }
        .frame(width: 640)
    }
}

private struct MenuItemButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        MenuItemRow(label: configuration.label)
    }
}

private struct MenuItemRow<Label: View>: View {
    let label: Label
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        label
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary.opacity(0.6))
            .padding(.leading, 22)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MenuCheckToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark")
                .font(.system(size: 11, weight: .semibold))
                .opacity(configuration.isOn ? 1 : 0)
                .frame(width: 14)
            configuration.label.foregroundStyle(.primary)
        }
        .padding(.leading, 2)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Showcase states. Hosts use reserved example names only.
private enum ShowcaseFixtures {
    static let admin = StoredAccount(id: AccountID(rawValue: "account-studio")!, label: "Studio Admin", username: "studio")
    static let backup = StoredAccount(id: AccountID(rawValue: "account-backup")!, label: "Archive Backup", username: "backup")
    static let family = StoredAccount(id: AccountID(rawValue: "account-family")!, label: "Family Share", username: "family")
    static let accounts = [admin, backup, family]

    static let studioSMB = RouteConfig(
        id: RouteID(rawValue: "smb-studio")!,
        endpoint: .smb(SMBEndpoint(host: "studio-nas.local", shareRoot: "")),
        accountID: admin.id
    )
    static let studioWebDAV = RouteConfig(
        id: RouteID(rawValue: "webdav-studio")!,
        endpoint: .webDAV(WebDAVEndpoint(url: URL(string: "https://studio.example.com/")!, vendor: "other")),
        accountID: admin.id
    )
    static let archiveWebDAV = RouteConfig(
        id: RouteID(rawValue: "webdav-archive")!,
        endpoint: .webDAV(WebDAVEndpoint(url: URL(string: "https://archive.example.com:5006/")!, vendor: "other")),
        accountID: backup.id
    )
    static let archiveSMB = RouteConfig(
        id: RouteID(rawValue: "smb-archive")!,
        endpoint: .smb(SMBEndpoint(host: "archive-nas.local", shareRoot: "")),
        accountID: backup.id
    )
    static let archiveFTP = RouteConfig(
        id: RouteID(rawValue: "ftp-archive")!,
        endpoint: .ftp(FTPEndpoint(host: "archive.example.com", security: .explicitTLS)),
        accountID: backup.id
    )

    static let studio = NASProfile(
        id: ProfileID(rawValue: "studio")!,
        displayName: "Studio NAS",
        routes: [studioSMB, studioWebDAV],
        folder: "projects",
        modePreference: .automatic
    )
    static let archive = NASProfile(
        id: ProfileID(rawValue: "archive")!,
        displayName: "Archive NAS",
        routes: [archiveSMB, archiveWebDAV, archiveFTP],
        folder: "backups",
        modePreference: .automatic
    )

    static let studioConnected = DiskPresentation(
        profile: studio,
        snapshot: Snapshot(state: .connected(.smb), intent: .stayConnected, configuredRoutes: studio.configuredRoutes,
                           activeRoute: studioSMB.id, lastGoodRoute: studioSMB.id)
    )
    static let archiveStandby = DiskPresentation(
        profile: archive,
        snapshot: Snapshot(configuredRoutes: archive.configuredRoutes, lastGoodRoute: archiveWebDAV.id)
    )

    static let menu = MenuState(disks: [studioConnected, archiveStandby], isLaunchAtLoginEnabled: true, setupNeedsAttention: false)

    static let setup = SetupState(
        disks: [studioConnected, archiveStandby],
        accounts: accounts,
        accountsWithPassword: [admin.id, backup.id],
        timing: .standard,
        environment: EnvironmentStatus(isRcloneAvailable: true),
        routeTests: passedRouteTest(archiveWebDAV.id),
        updates: UpdatePresentation(stage: .upToDate, mode: .notifyOnly, currentVersion: AppInfo.unbundledVersion)
    )

    static func passedRouteTest(_ route: RouteID) -> RouteTestBoard {
        var board = RouteTestBoard()
        if let ticket = board.begin(route) { board.finish(route, ticket: ticket, with: .ok) }
        return board
    }
}
