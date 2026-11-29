import Darwin
import Foundation
import LOFTCore

/// Finds rclone. The app-bundled helper wins so a standalone LOFT never depends on a system install.
public struct RcloneLocator: Sendable {
    public static let systemCandidates = [
        URL(filePath: "/usr/local/bin/rclone"),
        URL(filePath: "/opt/homebrew/bin/rclone"),
    ]

    public let candidates: [URL]

    public init(candidates: [URL] = RcloneLocator.defaultCandidates()) {
        self.candidates = candidates
    }

    public static func defaultCandidates(appBundle: URL = Bundle.main.bundleURL) -> [URL] {
        [appBundle.appending(path: "Contents/Helpers/rclone")] + systemCandidates
    }

    public func locate() -> URL? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }
    }
}

/// Collects health facts for `HealthChecker`. It never mounts a NAS remote.
public struct SystemHealthProbe: HealthProbe {
    public let paths: LOFTPaths
    public let rcloneLocator: RcloneLocator
    public let credentials: any CredentialStore
    public let runner: any CommandRunning

    public init(
        paths: LOFTPaths = LOFTPaths(),
        rcloneLocator: RcloneLocator = RcloneLocator(),
        credentials: any CredentialStore,
        runner: any CommandRunning = ProcessCommandRunner()
    ) {
        self.paths = paths
        self.rcloneLocator = rcloneLocator
        self.credentials = credentials
        self.runner = runner
    }

    public func collectFacts(for profile: NASProfile) async -> HealthFacts {
        let rcloneInfo = await rcloneLocator.locate().asyncFlatMap(rcloneVersion)
        return HealthFacts(
            rcloneVersion: rcloneInfo?.version,
            mountPoint: mountPointStatus(for: profile),
            hasConfigSecret: await credentials.hasConfigSecret(for: profile.id),
            isConfigEncrypted: RcloneConfigWriter.isEncrypted(configAt: paths.profile(profile.id).rcloneConfig)
        )
    }

    public func pendingCacheUploads(for profile: NASProfile) -> [RouteID: PendingUploads] {
        DirtyCacheScanner(paths: paths.profile(profile.id)).pendingUploads()
    }

    func mountPointStatus(for profile: NASProfile) -> MountPointStatus {
        guard let mountPoint = try? paths.mountPoint(for: profile) else { return .unsafe(.ownerMismatch) }
        let guardian = MountPointGuard(mountPoint: mountPoint)
        if let mounted = guardian.mountedFileSystem() {
            return mounted.isLoopbackNFS ? .ready : .occupiedByForeignMount
        }
        return guardian.prepare()
    }

    private func rcloneVersion(_ rclone: URL) async -> RcloneVersionInfo? {
        let result = await runner.run(RcloneCommandBuilder.version(rclone: rclone, home: paths.home.path(percentEncoded: false)), timeout: .seconds(10))
        guard result.exitCode == 0, !result.timedOut else { return nil }
        return RcloneVersionParser.parse(result.standardOutput)
    }
}

extension Optional where Wrapped: Sendable {
    func asyncFlatMap<Result: Sendable>(_ transform: (Wrapped) async -> Result?) async -> Result? {
        guard let value = self else { return nil }
        return await transform(value)
    }
}

enum MountCommands {
    static let umount = URL(filePath: "/sbin/umount")
    static let diskutil = URL(filePath: "/usr/sbin/diskutil")
}
