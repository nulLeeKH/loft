import Foundation
import LOFTCore

/// Sample states for previews and screenshots. Hosts use reserved example names only.
enum PreviewFixtures {
    static let owner = StoredAccount(id: AccountID(rawValue: "account-owner")!, label: "Studio Admin", username: "owner")
    static let family = StoredAccount(id: AccountID(rawValue: "account-family")!, label: "Family Share", username: "family")
    static let accounts = [owner, family]

    static let homeSMB = RouteConfig(
        id: RouteID(rawValue: "smb-home")!,
        endpoint: .smb(SMBEndpoint(host: "nas.local", shareRoot: "")),
        accountID: owner.id
    )
    static let homeWebDAV = RouteConfig(
        id: RouteID(rawValue: "webdav-home")!,
        endpoint: .webDAV(WebDAVEndpoint(url: URL(string: "https://nas.example.com:5006/")!, vendor: "other")),
        accountID: owner.id
    )
    static let archiveWebDAV = RouteConfig(
        id: RouteID(rawValue: "webdav-archive")!,
        endpoint: .webDAV(WebDAVEndpoint(url: URL(string: "https://archive.example.com/")!, vendor: "other")),
        accountID: family.id
    )

    static let home = NASProfile(
        id: ProfileID(rawValue: "home")!,
        displayName: "Home",
        routes: [homeSMB, homeWebDAV],
        folder: "home",
        modePreference: .automatic
    )
    static let archive = NASProfile(
        id: ProfileID(rawValue: "archive")!,
        displayName: "Archive",
        routes: [archiveWebDAV],
        modePreference: .automatic
    )

    static let homeConnected = DiskPresentation(
        profile: home,
        snapshot: Snapshot(state: .connected(.smb), intent: .stayConnected, configuredRoutes: home.configuredRoutes, activeRoute: homeSMB.id, lastGoodRoute: homeSMB.id)
    )
    static let homeUploading = DiskPresentation(
        profile: home,
        snapshot: Snapshot(state: .uploading, intent: .stayConnected, configuredRoutes: home.configuredRoutes, activeRoute: homeWebDAV.id, drainOwner: homeWebDAV.id, pendingUploadCount: 3)
    )
    static let archiveOffline = DiskPresentation(
        profile: archive,
        snapshot: Snapshot(configuredRoutes: archive.configuredRoutes)
    )

    static let singleDiskMenu = MenuState(disks: [homeConnected], isLaunchAtLoginEnabled: true, setupNeedsAttention: false)
    static let multiDiskMenu = MenuState(disks: [archiveOffline, homeUploading], isLaunchAtLoginEnabled: true, setupNeedsAttention: false)
    static let emptyMenu = MenuState(disks: [], isLaunchAtLoginEnabled: false, setupNeedsAttention: true)

    static let healthyEnvironment = EnvironmentStatus(isRcloneAvailable: true)
    static let brokenEnvironment = EnvironmentStatus(isRcloneAvailable: false)

    static let setup = SetupState(
        disks: [archiveOffline, homeConnected],
        accounts: accounts,
        accountsWithPassword: Set(accounts.map(\.id)),
        timing: .standard,
        environment: healthyEnvironment
    )

    static let setupWithProblems = SetupState(
        disks: [archiveOffline],
        accounts: [family],
        accountsWithPassword: [],
        timing: .standard,
        environment: brokenEnvironment,
        feedback: SetupFeedback(text: "“Family Share” has no password. Add one in the Accounts tab.", isError: true)
    )
}
