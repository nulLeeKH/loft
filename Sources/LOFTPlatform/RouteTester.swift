import Darwin
import Foundation
import LOFTCore

/// Tries a route before it is saved. Everything happens in a private throwaway folder with its own
/// encrypted `rclone.conf` and control socket, so the disk's real config and any running mount are
/// never read, written or signalled. The config is unlocked with the disk's keychain secret through
/// LOFT's `config-secret` helper, which must already exist for `secretOwner`.
public struct RouteTester: Sendable {
    public static let displayName = "Route Test"

    private let rcloneLocator: RcloneLocator
    private let secretHelper: URL
    private let runner: any CommandRunning
    private let redirectChecker: any WebDAVRedirectChecking
    private let options: RcloneMountOptions
    private let timeouts: EngineTimeouts
    /// Short on purpose: the control socket path must fit in 103 bytes.
    private let temporaryRoot: URL

    public init(
        rcloneLocator: RcloneLocator = RcloneLocator(),
        secretHelper: URL,
        runner: any CommandRunning = ProcessCommandRunner(),
        redirectChecker: any WebDAVRedirectChecking = URLSessionRedirectChecker(),
        options: RcloneMountOptions = .standard,
        timeouts: EngineTimeouts = .standard,
        temporaryRoot: URL = URL(filePath: "/tmp", directoryHint: .isDirectory)
    ) {
        self.rcloneLocator = rcloneLocator
        self.secretHelper = secretHelper
        self.runner = runner
        self.redirectChecker = redirectChecker
        self.options = options
        self.timeouts = timeouts
        self.temporaryRoot = temporaryRoot
    }

    /// `login` is wiped and the throwaway folder removed before returning, whatever the outcome.
    public func test(
        _ route: RouteConfig,
        folder: String,
        secretOwner: ProfileID,
        login: inout NASLogin
    ) async -> ProbeResult {
        defer { login.wipePassword() }
        guard let rclone = rcloneLocator.locate(), let workspace = makeWorkspace() else { return .unreachable }
        defer { Self.remove(workspace) }

        let paths = LOFTPaths(home: workspace)
        let profile = NASProfile(id: secretOwner, displayName: Self.displayName, routes: [route], folder: folder, modePreference: .pinned(route.id))
        guard (try? paths.profile(secretOwner).validatedSocketPath()) != nil else { return .unreachable }

        let builder = RcloneCommandBuilder(
            rclone: rclone,
            paths: paths.profile(secretOwner),
            secret: ConfigSecretCommand(helperExecutable: secretHelper, profileID: secretOwner),
            options: options,
            home: workspace.plainPath
        )
        let writer = RcloneConfigWriter(builder: builder, store: ProfileStore(paths: paths), runner: runner)
        do {
            try await writer.write(route, profile: profile, login: &login)
        } catch {
            return Self.result(for: error)
        }
        return await RcloneNFSMountEngine.probe(
            route,
            profile: profile,
            builder: builder,
            runner: runner,
            redirectChecker: redirectChecker,
            timeouts: timeouts
        )
    }

    static func result(for failure: ConfigWriterError) -> ProbeResult {
        switch failure {
        case .encryptionFailed, .encryptionMarkerMissing: .rejected(.configUnlockFailed)
        case .layout, .cannotCreateConfigFile, .controlDaemonUnavailable, .controlDaemonAlreadyRunning, .remoteRejected: .unreachable
        }
    }

    /// `mkdtemp` creates the folder with mode `0700`, owned by this user.
    private func makeWorkspace() -> URL? {
        var template = Array(temporaryRoot.appending(path: "loft-rt-XXXXXX").plainPath.utf8CString)
        guard let created = mkdtemp(&template) else { return nil }
        return URL(filePath: String(cString: created), directoryHint: .isDirectory)
    }

    private static func remove(_ workspace: URL) {
        try? FileManager.default.removeItem(at: workspace)
    }
}
