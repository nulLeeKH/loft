import Foundation
import LOFTCore
import LOFTPlatform
@testable import LOFT

/// A composition over a throwaway home, an in-memory keychain and scripted update services.
enum TestComposition {
    static func make(
        home: URL,
        credentials: KeychainCredentialStore = KeychainCredentialStore(keychain: TestKeychain()),
        rcloneLocator: RcloneLocator = RcloneLocator(candidates: []),
        secretHelper: URL = URL(filePath: "/usr/bin/false"),
        routeProber: any RouteProbing = ScriptedProber(),
        updates: UpdateServices = UpdateTestKit.services()
    ) -> AppComposition {
        let paths = LOFTPaths(home: home)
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
            routeProber: routeProber,
            updates: updates
        )
    }
}

/// Answers route tests from a script. `hold()` keeps the next test running until `release()`.
final class ScriptedProber: RouteProbing, @unchecked Sendable {
    struct Call: Equatable {
        var route: RouteConfig
        var folder: String
        var profileID: ProfileID
        var username: String
    }

    private let lock = NSLock()
    private var result: ProbeResult
    private var held: CheckedContinuation<Void, Never>?
    private var isHolding = false
    private var recorded: [Call] = []

    init(result: ProbeResult = .ok) {
        self.result = result
    }

    var calls: [Call] { lock.withLock { recorded } }

    func answer(_ result: ProbeResult) {
        lock.withLock { self.result = result }
    }

    func hold() {
        lock.withLock { isHolding = true }
    }

    func release() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            isHolding = false
            defer { held = nil }
            return held
        }
        continuation?.resume()
    }

    func test(_ route: RouteConfig, folder: String, profileID: ProfileID, login: inout NASLogin) async -> ProbeResult {
        defer { login.wipePassword() }
        let username = login.username
        lock.withLock { recorded.append(Call(route: route, folder: folder, profileID: profileID, username: username)) }
        if lock.withLock({ isHolding }) {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock { () -> Bool in
                    guard isHolding else { return true }
                    held = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
        return lock.withLock { result }
    }
}

final class ScriptedChecker: UpdateChecking, @unchecked Sendable {
    private let lock = NSLock()
    private var results: [UpdateCheckResult]
    private var count = 0

    init(_ results: [UpdateCheckResult]) {
        self.results = results
    }

    var checks: Int { lock.withLock { count } }

    func check() async -> UpdateCheckResult {
        lock.withLock {
            count += 1
            return results.count > 1 ? results.removeFirst() : (results.first ?? .upToDate)
        }
    }
}

/// Stages instantly and installs only after asking for the disks, exactly like `AppBundleUpdater`.
final class ScriptedInstaller: UpdateInstalling, @unchecked Sendable {
    private let lock = NSLock()
    private var stageFailure: UpdateFailure?
    private var installFailure: UpdateFailure?
    private var record = (staged: 0, installed: 0, discarded: 0, disconnectRequests: 0)
    private var progressSteps: [StagingProgress]
    private let afterEachStep: @Sendable () async -> Void

    init(
        stageFailure: UpdateFailure? = nil,
        installFailure: UpdateFailure? = nil,
        progressSteps: [StagingProgress] = [],
        afterEachStep: @escaping @Sendable () async -> Void = {}
    ) {
        self.stageFailure = stageFailure
        self.installFailure = installFailure
        self.progressSteps = progressSteps
        self.afterEachStep = afterEachStep
    }

    var stagedCount: Int { lock.withLock { record.staged } }
    var installedCount: Int { lock.withLock { record.installed } }
    var discardedCount: Int { lock.withLock { record.discarded } }
    var disconnectRequests: Int { lock.withLock { record.disconnectRequests } }

    func stageUpdate(
        manifest: UpdateManifest,
        progress: @escaping @Sendable (StagingProgress) async -> Void
    ) async throws(UpdateFailure) -> StagedUpdate {
        if let failure = lock.withLock({ stageFailure }) { throw failure }
        for step in lock.withLock({ progressSteps }) {
            await progress(step)
            await afterEachStep()
        }
        lock.withLock { record.staged += 1 }
        return UpdateTestKit.staged(manifest)
    }

    func installStagedUpdate(_ staged: StagedUpdate, prepareSafeDisconnect: @Sendable () async -> [ProfileID]) async throws(UpdateFailure) {
        lock.withLock { record.disconnectRequests += 1 }
        let busy = await prepareSafeDisconnect()
        guard busy.isEmpty else { throw .busyDisks(busy) }
        if let failure = lock.withLock({ installFailure }) { throw failure }
        lock.withLock { record.installed += 1 }
    }

    func discard(_ staged: StagedUpdate) {
        lock.withLock { record.discarded += 1 }
    }
}

@MainActor
final class UpdateRecorder {
    var openedURLs: [URL] = []
    var relaunches = 0
}

@MainActor
final class ScriptedDiskGate: UpdateDiskGate {
    var busyDiskNames: [String]
    var refusing: [ProfileID]
    var disconnectCalls = 0

    init(busy: [String] = [], refusing refused: [ProfileID] = []) {
        busyDiskNames = busy
        refusing = refused
    }

    func prepareSafeDisconnectForUpdate() async -> [ProfileID] {
        disconnectCalls += 1
        return refusing
    }
}

enum UpdateTestKit {
    static let current = SemanticVersion(major: 0, minor: 1, patch: 1)
    static let manifest = UpdateManifest(
        version: "0.2.0",
        archiveURL: URL(string: "https://github.com/nulLeeKH/loft/releases/download/v0.2.0/LOFT-0.2.0.tar.gz")!,
        releaseNotesURL: URL(string: "https://github.com/nulLeeKH/loft/releases/tag/v0.2.0")!,
        sha256: String(repeating: "a", count: 64)
    )

    static func staged(_ manifest: UpdateManifest) -> StagedUpdate {
        let directory = URL(filePath: "/nonexistent/loft-update-test", directoryHint: .isDirectory)
        return StagedUpdate(manifest: manifest, directory: directory, appBundle: directory.appending(path: "LOFT.app"))
    }

    /// Never sleeps for real: a background loop parks until the test ends and cancels it.
    static func services(
        checker: any UpdateChecking = ScriptedChecker([.upToDate]),
        installer: any UpdateInstalling = ScriptedInstaller(),
        canInstallInPlace: Bool = true,
        recorder: UpdateRecorder? = nil
    ) -> UpdateServices {
        UpdateServices(
            currentVersion: current,
            checker: checker,
            installer: installer,
            canInstallInPlace: canInstallInPlace,
            openURL: { url in recorder?.openedURLs.append(url) },
            relaunch: { recorder?.relaunches += 1 },
            sleep: { _ in
                let parked = AsyncStream<Void> { _ in }
                for await _ in parked {}
            }
        )
    }
}
