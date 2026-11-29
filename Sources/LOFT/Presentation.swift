import Foundation
import LOFTCore

/// Plain values the views render, so every view can be drawn from fixtures without a live system.

enum AppInfo {
    static let credit = "Built by BURGESS1977™"
    /// The version `build_app.sh` stamps by default, shown when running outside an app bundle.
    static let unbundledVersion = "0.1.4"

    static func version(in bundle: Bundle = .main) -> String {
        bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? unbundledVersion
    }

    static var footer: String { "LOFT \(version()) · \(credit)" }
}

struct SetupFeedback: Equatable {
    var text: String
    var isError: Bool

    /// What an editor sheet shows inside itself: only the error of its own failed save.
    static func inlineError(_ feedback: SetupFeedback?, afterFailedSave hasFailedSave: Bool) -> String? {
        guard hasFailedSave, let feedback, feedback.isError else { return nil }
        return feedback.text
    }
}

enum PrimaryAction: Equatable {
    case connect
    case disconnect
    case retry

    init(_ snapshot: Snapshot) {
        self = if snapshot.state.attentionReason != nil {
            .retry
        } else if snapshot.intent == .stayConnected || snapshot.isMounted {
            .disconnect
        } else {
            .connect
        }
    }

    var title: String {
        switch self {
        case .connect: "Connect"
        case .disconnect: "Safely Disconnect"
        case .retry: "Retry"
        }
    }

    /// The shorter label of the Disks list, where the row already names the disk.
    var compactTitle: String {
        switch self {
        case .connect: "Connect"
        case .disconnect: "Disconnect"
        case .retry: "Retry"
        }
    }
}

struct DiskPresentation: Identifiable, Equatable {
    var profile: NASProfile
    var snapshot: Snapshot
    /// The stored Connect or Disconnect choice, which survives relaunches.
    var keepConnected = true

    var id: ProfileID { profile.id }
    var name: String { profile.displayName }
    var headline: String { StatusText.headline(for: snapshot, routes: profile.routes) }
    /// The disk's one-line menu header, such as `Studio NAS · Connected via SMB`.
    var menuTitle: String { "\(name) · \(headline)" }
    /// The routes in the order they are tried, such as `SMB, WebDAV`.
    var routeSummary: String { profile.routes.map { StatusText.routeName($0.id, in: profile.routes) }.joined(separator: ", ") }
    /// The Disks list's second line, such as `Connected via SMB · SMB, WebDAV`.
    var listSubtitle: String { routeSummary.isEmpty ? headline : "\(headline) · \(routeSummary)" }
    var icon: MenuBarIcon { MenuBarIcon(snapshot.state) }
    var primaryAction: PrimaryAction { PrimaryAction(snapshot) }
    var canOpenInFinder: Bool { snapshot.isMounted }
    var mode: ModePreference { snapshot.mode }

    /// A single route needs no mode choice: automatic already means "use it".
    var availableModes: [ModePreference] {
        guard profile.routes.count > 1 else { return [] }
        return [.automatic] + profile.routes.map { .pinned($0.id) }
    }

    func modeTitle(_ mode: ModePreference) -> String {
        StatusText.modeTitle(mode, routes: profile.routes)
    }

    /// Nothing is mounted and no engine work is running.
    var isIdle: Bool { !snapshot.isMounted && snapshot.operation == nil }

    var isBusyForUpdate: Bool { snapshot.isBusyForUpdate }

    static let editMenuTitle = "Edit Disk…"
    static let removalBlockedHelp = "Safely disconnect before deleting"
    var removalHelp: String { isIdle ? "Delete Disk" : Self.removalBlockedHelp }
}

extension Snapshot {
    /// Uploading, draining or mid-operation: an update must wait. A quiet mounted disk may be safely disconnected.
    var isBusyForUpdate: Bool {
        state == .uploading || drainOwner != nil || pendingUploadCount > 0 || operation != nil
    }
}

struct MenuState: Equatable {
    var disks: [DiskPresentation]
    var setupNeedsAttention: Bool
    var updateItems: [UpdateMenuItem] = []

    var icon: MenuBarIcon { MenuBarIcon.summarizing(disks.map(\.snapshot.state)) }
    var headline: String { StatusText.overallHeadline(for: disks) }

    /// The menu items that open the settings window, each straight onto the place it names.
    var settingsItems: [SettingsMenuItem] {
        [
            SettingsMenuItem(title: setupNeedsAttention ? "Manage Disks… ⚠︎" : "Manage Disks…", target: .disks),
            SettingsMenuItem(title: "Accounts…", target: .accounts),
            SettingsMenuItem(title: "Settings…", target: .general),
        ]
    }
}

// MARK: - Settings routing

enum SettingsTab: Hashable, CaseIterable {
    case disks
    case accounts
    case general
}

/// Where a menu bar item lands in the settings window.
enum SettingsTarget: Hashable {
    /// The Disks list, without opening an editor.
    case disks
    /// The Disks list with the editor of one disk open on top of it.
    case editDisk(ProfileID)
    case accounts
    case general

    /// A disk that no longer exists opens only the list.
    func route(disks: [ProfileID]) -> SettingsRoute {
        switch self {
        case .disks: SettingsRoute(tab: .disks)
        case .editDisk(let id): SettingsRoute(tab: .disks, editingDisk: disks.contains(id) ? id : nil)
        case .accounts: SettingsRoute(tab: .accounts)
        case .general: SettingsRoute(tab: .general)
        }
    }
}

struct SettingsRoute: Equatable {
    var tab: SettingsTab
    var editingDisk: ProfileID?
}

/// One press of a settings menu item. A fresh ID lets pressing the same item twice route again.
struct SettingsRequest: Equatable, Identifiable {
    let id = UUID()
    let target: SettingsTarget
}

struct SettingsMenuItem: Equatable, Identifiable {
    let title: String
    let target: SettingsTarget

    var id: SettingsTarget { target }
}

struct MenuActions {
    var performPrimaryAction: @MainActor (ProfileID) -> Void
    var openInFinder: @MainActor (ProfileID) -> Void
    var setMode: @MainActor (ProfileID, ModePreference) -> Void
    var requestSettings: @MainActor (SettingsTarget) -> Void
    var performUpdateAction: @MainActor (UpdateMenuAction) -> Void
    var quit: @MainActor () -> Void

    static var inert: MenuActions {
        MenuActions(
            performPrimaryAction: { _ in },
            openInFinder: { _ in },
            setMode: { _, _ in },
            requestSettings: { _ in },
            performUpdateAction: { _ in },
            quit: {}
        )
    }
}

struct SetupState: Equatable {
    var disks: [DiskPresentation]
    var accounts: [StoredAccount]
    var accountsWithPassword: Set<AccountID>
    var timing: TimingPolicy
    var environment: EnvironmentStatus
    var isLaunchAtLoginEnabled = false
    var isCheckingEnvironment = false
    var isSaving = false
    var feedback: SetupFeedback?
    var routeTests = RouteTestBoard()
    var updates = UpdatePresentation()

    func disks(using account: AccountID) -> [DiskPresentation] {
        disks.filter { $0.profile.uses(account) }
    }

    func accountLabel(_ id: AccountID) -> String {
        accounts.first { $0.id == id }?.label ?? "Legacy account"
    }
}

struct SetupActions {
    var saveDisk: @MainActor (DiskDraft) async -> NASProfile?
    var performPrimaryAction: @MainActor (ProfileID) -> Void
    var removeDisk: @MainActor (ProfileID) async -> Bool
    var saveAccount: @MainActor (AccountDraft, [UInt8]) async -> AccountID?
    var removeAccount: @MainActor (AccountID) async -> Void
    var saveTiming: @MainActor (TimingPolicy) -> Void
    var setLaunchAtLogin: @MainActor (Bool) -> Void = { _ in }
    var recheckEnvironment: @MainActor () async -> Void
    var clearFeedback: @MainActor () -> Void
    var testRoute: @MainActor (RouteID, DiskDraft) async -> Void = { _, _ in }
    var draftChanged: @MainActor (DiskDraft, DiskDraft) -> Void = { _, _ in }
    var resetRouteTests: @MainActor () -> Void = {}
    var setUpdateMode: @MainActor (UpdateMode) async -> Void = { _ in }
    var performUpdateAction: @MainActor (UpdateAction) -> Void = { _ in }

    static var inert: SetupActions {
        SetupActions(
            saveDisk: { _ in nil },
            performPrimaryAction: { _ in },
            removeDisk: { _ in false },
            saveAccount: { _, _ in nil },
            removeAccount: { _ in },
            saveTiming: { _ in },
            recheckEnvironment: {},
            clearFeedback: {}
        )
    }
}

// MARK: - Route tests

/// The inline verdict of one route's **Test** button.
enum RouteTestStatus: Equatable {
    case testing
    case ok
    case failed(String)

    var label: String {
        switch self {
        case .testing: "Testing…"
        case .ok: "✓ OK"
        case .failed(let reason): reason
        }
    }

    var isTesting: Bool { self == .testing }
}

/// Every route test of the disk being edited. Each run holds a ticket, so a result that arrives after
/// its route was edited, cleared or replaced by another run is dropped instead of shown.
struct RouteTestBoard: Equatable {
    private(set) var statuses: [RouteID: RouteTestStatus] = [:]
    private var tickets: [RouteID: Int] = [:]
    private var nextTicket = 0

    func status(of route: RouteID) -> RouteTestStatus? {
        statuses[route]
    }

    func isTesting(_ route: RouteID) -> Bool {
        statuses[route]?.isTesting == true
    }

    /// Returns `nil` while the route is already being tested.
    mutating func begin(_ route: RouteID) -> Int? {
        guard !isTesting(route) else { return nil }
        nextTicket += 1
        tickets[route] = nextTicket
        statuses[route] = .testing
        return nextTicket
    }

    mutating func finish(_ route: RouteID, ticket: Int, with status: RouteTestStatus) {
        guard tickets[route] == ticket else { return }
        tickets[route] = nil
        statuses[route] = status
    }

    mutating func clear(_ route: RouteID) {
        statuses[route] = nil
        tickets[route] = nil
    }

    mutating func clearAll() {
        statuses.removeAll()
        tickets.removeAll()
    }

    /// Another disk or a new folder voids every verdict; an edited or removed route voids only its own.
    /// Reordering routes changes nothing a test depends on.
    mutating func draftChanged(from previous: DiskDraft, to current: DiskDraft) {
        guard previous.existingID == current.existingID, previous.normalizedFolder == current.normalizedFolder else {
            clearAll()
            return
        }
        let currentRoutes = Dictionary(current.routes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for route in previous.routes where currentRoutes[route.id].map({ !$0.testsSameTarget(as: route) }) ?? true {
            clear(route.id)
        }
    }
}

extension RouteDraft {
    func testsSameTarget(as other: RouteDraft) -> Bool {
        address == other.address && scheme == other.scheme && vendor == other.vendor && accountID == other.accountID
    }
}

// MARK: - Updates

extension UpdateMode {
    var title: String {
        switch self {
        case .off: "Off"
        case .notifyOnly: "Notify only"
        case .downloadAndAsk: "Download & ask"
        case .autoInstall: "Install automatically"
        }
    }

    var explanation: String {
        switch self {
        case .off: "Only Check for Updates looks for new versions."
        case .notifyOnly: "Shows when a newer version is available."
        case .downloadAndAsk: "Downloads and verifies in the background, then asks to install."
        case .autoInstall: "Downloads, verifies and installs once every disk is idle."
        }
    }
}

extension UpdateManifest {
    /// `v0.2.0`, whatever spelling the manifest used.
    var versionLabel: String { "v\(semanticVersion?.description ?? version)" }
}

extension DownloadProgress {
    static let bytesPerMegabyte: Int64 = 1024 * 1024

    /// ` (14 / 30 MB)`, ` (14 MB)` without a known total, and nothing before the first megabyte of an unknown total.
    var sizeSuffix: String {
        let received = receivedBytes / Self.bytesPerMegabyte
        guard let expectedBytes else { return received > 0 ? " (\(received) MB)" : "" }
        let total = max(1, (expectedBytes + Self.bytesPerMegabyte / 2) / Self.bytesPerMegabyte)
        return " (\(min(received, total)) / \(total) MB)"
    }
}

/// A button in the Updates section.
enum UpdateAction: Equatable, Identifiable {
    case check(isEnabled: Bool)
    case downloadAndInstall(versionLabel: String)
    case install(versionLabel: String)
    case download(URL)

    var id: String {
        switch self {
        case .check: "check"
        case .downloadAndInstall: "downloadAndInstall"
        case .install: "install"
        case .download: "download"
        }
    }

    var title: String {
        switch self {
        case .check: "Check for Updates"
        case .downloadAndInstall(let version): "Download & Install (\(version))"
        case .install(let version): "Install & Relaunch (\(version))"
        case .download: "Download from GitHub…"
        }
    }

    var isEnabled: Bool {
        if case .check(let isEnabled) = self { return isEnabled }
        return true
    }
}

enum UpdateMenuAction: Equatable {
    case downloadAndInstall
    case install
    case download(URL)
    case openSettings
}

struct UpdateMenuItem: Equatable, Identifiable {
    let title: String
    let action: UpdateMenuAction

    var id: String { title }
}

/// What the Updates section and the menu show for one update stage. Nothing here touches the network.
struct UpdatePresentation: Equatable {
    static let releasesURL = URL(string: "https://github.com/nulLeeKH/loft/releases/latest")!

    var stage: UpdateStage = .idle
    var mode: UpdateMode = .standard
    var currentVersion = AppInfo.unbundledVersion
    /// The newest release seen, kept after a failure so its GitHub page stays one click away.
    var knownManifest: UpdateManifest?
    /// A one-off message, such as why an install was refused, shown instead of the stage line.
    var notice: String?
    /// False when LOFT runs from a disk image or a folder it cannot write to; updates then go through GitHub.
    var canInstallInPlace = true

    var downloadURL: URL { knownManifest?.releaseNotesURL ?? Self.releasesURL }

    var status: String {
        if let notice { return notice }
        return switch stage {
        case .idle: mode.checksAutomatically ? "Checks GitHub once a day." : "Automatic checks are off."
        case .checking: "Checking for updates…"
        case .upToDate: "LOFT \(currentVersion) is the latest version."
        case .available(let manifest): "LOFT \(manifest.versionLabel) is available."
        case .downloading(let manifest, let progress): "Downloading LOFT \(manifest.versionLabel)\(progress.sizeSuffix)…"
        case .verifying(let manifest): "Verifying LOFT \(manifest.versionLabel)…"
        case .readyToInstall(let manifest, _): "\(manifest.versionLabel) is downloaded and verified."
        case .waitingForIdle(let manifest): "\(manifest.versionLabel) is ready. Waiting for disks to finish…"
        case .installing(let manifest): "Installing LOFT \(manifest.versionLabel)…"
        case .failed(let failure): StatusText.updateFailure(failure)
        }
    }

    /// Why LOFT only links to GitHub instead of installing, shown under the status line.
    var installLocationHint: String? {
        guard !canInstallInPlace else { return nil }
        if case .available = stage { return StatusText.moveToApplications }
        return mode.downloadsInBackground ? StatusText.moveToApplications : nil
    }

    var isError: Bool {
        if notice != nil { return true }
        if case .failed(let failure) = stage { return !failure.isInformational }
        return false
    }

    var isInProgress: Bool {
        switch stage {
        case .checking, .downloading, .verifying, .installing, .waitingForIdle: true
        default: false
        }
    }

    /// The mode cannot change mid-check, mid-download or mid-install. Waiting for idle disks can still be called off.
    var locksModePicker: Bool {
        switch stage {
        case .checking, .downloading, .verifying, .installing: true
        default: false
        }
    }

    var actions: [UpdateAction] {
        switch stage {
        case .idle, .upToDate:
            [.check(isEnabled: true)]
        case .checking:
            knownManifest == nil ? [.check(isEnabled: false)] : [.download(downloadURL), .check(isEnabled: false)]
        case .downloading, .verifying, .installing:
            [.download(downloadURL), .check(isEnabled: false)]
        case .available(let manifest):
            canInstallInPlace
                ? [.download(downloadURL), .downloadAndInstall(versionLabel: manifest.versionLabel)]
                : [.download(downloadURL), .check(isEnabled: true)]
        case .readyToInstall(let manifest, _):
            [.download(downloadURL), .install(versionLabel: manifest.versionLabel)]
        case .waitingForIdle:
            [.download(downloadURL)]
        case .failed:
            [.download(downloadURL), .check(isEnabled: true)]
        }
    }

    /// Nothing at all unless there is something to act on.
    var menuItems: [UpdateMenuItem] {
        switch stage {
        case .available(let manifest) where canInstallInPlace:
            [
                UpdateMenuItem(title: "Update to \(manifest.versionLabel)…", action: .downloadAndInstall),
                UpdateMenuItem(title: "Download from GitHub…", action: .download(downloadURL)),
            ]
        case .available(let manifest):
            [UpdateMenuItem(title: "Update Available (\(manifest.versionLabel)) — Download from GitHub…", action: .download(downloadURL))]
        case .readyToInstall(let manifest, _):
            [
                UpdateMenuItem(title: "Install Update (\(manifest.versionLabel))…", action: .install),
                UpdateMenuItem(title: "Download from GitHub…", action: .download(downloadURL)),
            ]
        case .waitingForIdle(let manifest):
            [UpdateMenuItem(title: "Update Ready (\(manifest.versionLabel)) — Waiting for Idle", action: .openSettings)]
        default:
            []
        }
    }
}
