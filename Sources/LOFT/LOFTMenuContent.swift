import LOFTCore
import SwiftUI

/// The menu bar dropdown: every disk under a one-line `Name · Status` header, then the entries
/// that open settings exactly where they point, then Launch at Login and Quit.
struct LOFTMenuContent: View {
    let state: MenuState
    let actions: MenuActions
    @Environment(\.openWindow) private var openWindow

    init(state: MenuState, actions: MenuActions = .inert) {
        self.state = state
        self.actions = actions
    }

    var body: some View {
        if state.disks.isEmpty {
            Text(StatusText.setupNeeded)
        }
        ForEach(Array(state.disks.enumerated()), id: \.element.id) { index, disk in
            if index > 0 {
                Divider()
            }
            Section(disk.menuTitle) {
                diskControls(disk)
            }
        }
        Divider()
        if !state.updateItems.isEmpty {
            updateItems
            Divider()
        }
        settingsItems
        Divider()
        appItems
    }

    @ViewBuilder
    private func diskControls(_ disk: DiskPresentation) -> some View {
        Button(disk.primaryAction.title) { actions.performPrimaryAction(disk.id) }
        Button("Open in Finder") { actions.openInFinder(disk.id) }
            .disabled(!disk.canOpenInFinder)
        if !disk.availableModes.isEmpty {
            Picker("Mode: \(disk.modeTitle(disk.mode))", selection: modeBinding(for: disk)) {
                ForEach(disk.availableModes, id: \.self) { mode in
                    Text(disk.modeTitle(mode)).tag(mode)
                }
            }
            .pickerStyle(.menu)
        }
    }

    private var updateItems: some View {
        ForEach(state.updateItems) { item in
            Button(item.title) {
                if item.action == .openSettings {
                    openSettings(.timing)
                } else {
                    actions.performUpdateAction(item.action)
                }
            }
        }
    }

    private var settingsItems: some View {
        ForEach(state.settingsItems) { item in
            Button(item.title) { openSettings(item.target) }
                .keyboardShortcut(item.shortcut.map { KeyboardShortcut(KeyEquivalent($0)) })
        }
    }

    @ViewBuilder
    private var appItems: some View {
        Toggle("Launch at Login", isOn: Binding(get: { state.isLaunchAtLoginEnabled }, set: { actions.setLaunchAtLogin($0) }))
        Button("Quit LOFT") { actions.quit() }
            .keyboardShortcut("q")
    }

    private func openSettings(_ target: SettingsTarget) {
        actions.requestSettings(target)
        openWindow(id: SetupWindowView.windowID)
        SettingsWindowFocus.bringForward()
    }

    private func modeBinding(for disk: DiskPresentation) -> Binding<ModePreference> {
        Binding(get: { disk.mode }, set: { actions.setMode(disk.id, $0) })
    }
}

/// Tracks the live model so the menu re-renders on every snapshot.
struct LiveMenuContent: View {
    let model: LOFTViewModel

    var body: some View {
        LOFTMenuContent(state: model.menuState, actions: model.menuActions())
    }
}

struct LOFTMenuContent_Previews: PreviewProvider {
    static var previews: some View {
        Group {
            VStack(alignment: .leading) { LOFTMenuContent(state: PreviewFixtures.singleDiskMenu) }
                .previewDisplayName("One disk")
            VStack(alignment: .leading) { LOFTMenuContent(state: PreviewFixtures.multiDiskMenu) }
                .previewDisplayName("Several disks")
        }
        .padding()
    }
}
