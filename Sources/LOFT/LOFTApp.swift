import AppKit
import LOFTCore
import SwiftUI

struct LOFTApp: App {
    @NSApplicationDelegateAdaptor(LOFTAppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            LiveMenuContent(model: appDelegate.model)
        } label: {
            MenuBarLabel(state: appDelegate.model.menuState)
        }

        Window("LOFT Settings", id: SetupWindowView.windowID) {
            LiveSetupWindow(model: appDelegate.model)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
    }
}

struct MenuBarLabel: View {
    let state: MenuState

    var body: some View {
        Image(nsImage: state.icon.image())
            .accessibilityLabel(Text("LOFT — \(state.headline)"))
    }
}

@MainActor
final class LOFTAppDelegate: NSObject, NSApplicationDelegate {
    static let terminationGracePeriod: Duration = .seconds(30)
    static let updateRelaunchExitDeadline: TimeInterval = 1.0
    /// Set once an installed update has already disconnected every disk, so quitting skips the unmount pass.
    private(set) static var isQuittingForUpdate = false

    let model = LOFTViewModel(composition: .live())
    private var isTerminating = false

    /// Quits on the next run loop turn, outside any SwiftUI control transaction that could swallow it,
    /// and exits outright if AppKit still defers, so the waiting relauncher starts the new bundle promptly.
    static func quitForUpdateRelaunch() {
        isQuittingForUpdate = true
        DispatchQueue.main.async { NSApp.terminate(nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + updateRelaunchExitDeadline) { exit(0) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.launch()
    }

    /// Defers quitting until an idle mount is unmounted, bounded so a hung NAS cannot block quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.isQuittingForUpdate { return .terminateNow }
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        let model = model
        Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await model.prepareForTermination() }
                group.addTask { try? await Task.sleep(for: Self.terminationGracePeriod) }
                await group.next()
                group.cancelAll()
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
