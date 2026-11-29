import AppKit
import Foundation
import LOFTCore
import LOFTPlatform

typealias LiveConnectionStateMachine = ConnectionStateMachine<ContinuousClock>

/// One running profile: the engine and the state machine that owns it.
/// They are replaced together because the machine consumes the engine's single-consumer exit stream.
struct ProfileSession: Sendable {
    let profile: NASProfile
    let engine: RcloneNFSMountEngine
    let machine: LiveConnectionStateMachine
}

/// Wires the platform adapters into `LOFTCore`. The only place that knows every concrete type.
struct AppComposition: Sendable {
    let paths: LOFTPaths
    let store: ProfileStore
    let accountStore: AccountStore
    let settingsStore: AppSettingsStore
    let credentials: KeychainCredentialStore
    let rcloneLocator: RcloneLocator
    let health: SystemHealthProbe
    let network: NWPathNetworkMonitor
    let sleepWake: SleepWakeObserver
    let loginItems: LoginItemController
    let secretHelper: URL
    let routeProber: any RouteProbing
    let updates: UpdateServices

    static func live() -> AppComposition {
        let paths = LOFTPaths()
        let credentials = KeychainCredentialStore()
        let rcloneLocator = RcloneLocator()
        let secretHelper = Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])
        return AppComposition(
            paths: paths,
            store: ProfileStore(paths: paths),
            accountStore: AccountStore(paths: paths),
            settingsStore: AppSettingsStore(paths: paths),
            credentials: credentials,
            rcloneLocator: rcloneLocator,
            health: SystemHealthProbe(paths: paths, rcloneLocator: rcloneLocator, credentials: credentials),
            network: NWPathNetworkMonitor(),
            sleepWake: SleepWakeObserver(),
            loginItems: LoginItemController(),
            secretHelper: secretHelper,
            routeProber: RouteTester(rcloneLocator: rcloneLocator),
            updates: .live(currentVersion: AppInfo.version())
        )
    }

    func storedProfiles() -> [NASProfile] {
        store.loadAllProfiles()
    }

    /// Each disk gets its own engine and state machine; disks never share a mount, cache or config.
    func makeSession(for profile: NASProfile, timing: TimingPolicy) -> ProfileSession {
        let engine = RcloneNFSMountEngine(paths: paths, rcloneLocator: rcloneLocator, secretHelper: secretHelper)
        let store = store
        let dependencies = ConnectionDependencies(
            engine: engine,
            network: network,
            credentials: credentials,
            health: health,
            persistLastGoodRoute: { route in
                try? store.saveState(ProfileState(lastGoodRoute: route), for: profile.id)
            }
        )
        let machine = LiveConnectionStateMachine(
            profile: profile,
            dependencies: dependencies,
            clock: ContinuousClock(),
            lastGoodRoute: store.loadState(for: profile.id).lastGoodRoute,
            policy: timing.retryPolicy,
            settleDelays: timing.settleDelays
        )
        return ProfileSession(profile: profile, engine: engine, machine: machine)
    }

    func makeConfigWriter(for profile: NASProfile) -> RcloneConfigWriter? {
        guard let rclone = rcloneLocator.locate() else { return nil }
        let builder = RcloneCommandBuilder(
            rclone: rclone,
            paths: paths.profile(profile.id),
            secret: ConfigSecretCommand(helperExecutable: secretHelper, profileID: profile.id),
            home: paths.home.path(percentEncoded: false)
        )
        return RcloneConfigWriter(builder: builder, store: store)
    }

    func mountGuard(for profile: NASProfile) -> MountPointGuard? {
        guard let mountPoint = try? paths.mountPoint(for: profile) else { return nil }
        return MountPointGuard(mountPoint: mountPoint)
    }
}

/// Tries an unsaved route without touching any live mount or config.
protocol RouteProbing: Sendable {
    func test(_ route: RouteConfig, folder: String, profileID: ProfileID, login: inout NASLogin) async -> ProbeResult
}

extension RouteTester: RouteProbing {}

protocol UpdateChecking: Sendable {
    func check() async -> UpdateCheckResult
}

extension GitHubUpdateChecker: UpdateChecking {}

protocol UpdateInstalling: Sendable {
    func stageUpdate(
        manifest: UpdateManifest,
        progress: @escaping @Sendable (StagingProgress) async -> Void
    ) async throws(UpdateFailure) -> StagedUpdate
    func installStagedUpdate(_ staged: StagedUpdate, prepareSafeDisconnect: @Sendable () async -> [ProfileID]) async throws(UpdateFailure)
    func discard(_ staged: StagedUpdate)
}

extension AppBundleUpdater: UpdateInstalling {}

/// Everything the update flow reaches outside the process, swappable so tests never touch the network.
struct UpdateServices: Sendable {
    static let dailyCheck: Duration = .seconds(24 * 60 * 60)
    static let idleRetry: Duration = .seconds(60)

    var currentVersion: SemanticVersion
    var checker: any UpdateChecking
    var installer: any UpdateInstalling
    /// LOFT runs from a writable app bundle on a writable volume, so a verified in-place install is possible.
    var canInstallInPlace: Bool
    var openURL: @MainActor @Sendable (URL) -> Void
    /// Quits so the relaunch scheduled by the installer can start the new bundle.
    var relaunch: @MainActor @Sendable () -> Void
    var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    var checkInterval = Self.dailyCheck
    var idleRetryInterval = Self.idleRetry

    static func live(currentVersion text: String) -> UpdateServices {
        let version = SemanticVersion(text) ?? SemanticVersion(major: 0, minor: 0, patch: 0)
        return UpdateServices(
            currentVersion: version,
            checker: GitHubUpdateChecker(currentVersion: version),
            installer: AppBundleUpdater(),
            canInstallInPlace: AppBundleUpdater.canInstallInPlace(at: Bundle.main.bundleURL),
            openURL: { NSWorkspace.shared.open($0) },
            relaunch: { LOFTAppDelegate.quitForUpdateRelaunch() }
        )
    }
}
