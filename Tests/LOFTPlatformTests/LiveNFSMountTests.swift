import Darwin
import Foundation
import LOFTCore
import Testing
@testable import LOFTPlatform

/// Mounts for real through `rclone nfsmount` and the macOS NFS client, then unmounts without force.
/// The remote is an rclone `union` over local folders, so nothing leaves this Mac. (An `alias` would not do:
/// it resolves to its target, so `vfs/list` would not name the LOFT remote.) Opt-in because it
/// creates a real mount: `LOFT_LIVE_NFS_TEST=1 swift test --filter LiveNFSMountTests`.
@Suite(
    .enabled(if: VendoredRclone.url != nil, "vendor/rclone/rclone is not fetched"),
    .enabled(if: ProcessInfo.processInfo.environment["LOFT_LIVE_NFS_TEST"] == "1", "set LOFT_LIVE_NFS_TEST=1"),
    .serialized
)
struct LiveNFSMountTests {
    @Test func mountsWritesReadoptsAndUnmountsWithoutForce() async throws {
        let temporary = try TemporaryDirectory()
        let paths = LOFTPaths(home: temporary.url)
        let profile = Sample.profile(routes: [Sample.smbRoute])
        let rclone = try #require(VendoredRclone.url)
        let helper = try writeHelper(in: temporary)
        let source = temporary.child("nas/volume1")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("hello from the NAS\n".utf8).write(to: source.appending(path: "readme.txt"))
        let emptyUpstream = temporary.child("empty")
        try FileManager.default.createDirectory(at: emptyUpstream, withIntermediateDirectories: true)
        try await createUnionRemote(rclone: rclone, helper: helper, paths: paths, upstreams: [temporary.child("nas"), emptyUpstream])

        let mountPoint = try paths.mountPoint(for: profile)
        let guardian = MountPointGuard(mountPoint: mountPoint)
        defer { if guardian.mountedFileSystem() != nil { unmountForCleanup(mountPoint) } }

        let engine = RcloneNFSMountEngine(paths: paths, rcloneLocator: RcloneLocator(candidates: [rclone]), secretHelper: helper)
        try await engine.mount(.smb, profile: profile)

        let mounted = try #require(guardian.mountedFileSystem())
        #expect(mounted.isLoopbackNFS)
        #expect(try String(contentsOf: mountPoint.appending(path: "readme.txt"), encoding: .utf8) == "hello from the NAS\n")
        try Data("written through LOFT\n".utf8).write(to: mountPoint.appending(path: "upload.txt"))

        let readopted = RcloneNFSMountEngine(paths: paths, rcloneLocator: RcloneLocator(candidates: [rclone]), secretHelper: helper)
        #expect(await readopted.adoptExistingMount(profile: profile) == .smb)

        try await waitUntilUploaded(engine: engine, profile: profile)
        try await engine.unmountIfIdle(profile: profile)

        #expect(guardian.mountedFileSystem() == nil)
        #expect(guardian.isLocked)
        #expect(permissions(of: mountPoint.path(percentEncoded: false)) == 0o555)
        #expect(try String(contentsOf: source.appending(path: "upload.txt"), encoding: .utf8) == "written through LOFT\n")
        #expect(!FileManager.default.fileExists(atPath: paths.profile(profile.id).rcSocket.path(percentEncoded: false)))
    }

    private func writeHelper(in temporary: TemporaryDirectory) throws -> URL {
        let helper = temporary.child("LOFT helper")
        let script = "#!/bin/sh\n[ \"$1\" = config-secret ] || exit 64\necho test-only-config-secret\n"
        try Data(script.utf8).write(to: helper)
        chmod(helper.path(percentEncoded: false), 0o700)
        return helper
    }

    private func createUnionRemote(rclone: URL, helper: URL, paths: LOFTPaths, upstreams: [URL]) async throws {
        let store = ProfileStore(paths: paths)
        let profilePaths = try store.prepareLayout(for: Sample.profileID, routes: [.smb])
        let builder = RcloneCommandBuilder(
            rclone: rclone,
            paths: profilePaths,
            secret: ConfigSecretCommand(helperExecutable: helper, profileID: Sample.profileID),
            home: paths.home.path(percentEncoded: false)
        )
        try await RcloneConfigWriter(builder: builder, store: store).ensureEncryptedConfig()
        var create = builder.setConfigEncryption()
        let upstreamList = "\(upstreams[0].path(percentEncoded: false)) \(upstreams[1].path(percentEncoded: false)):ro"
        create.arguments = ["config", "create", RouteID.smb.remoteName, "union", "upstreams=\(upstreamList)"]
            + create.arguments.drop { $0 != "--config" }
        let result = await ProcessCommandRunner().run(create, timeout: .seconds(30))
        try #require(result.exitCode == 0, "rclone config create failed")
    }

    private func waitUntilUploaded(engine: RcloneNFSMountEngine, profile: NASProfile) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while ContinuousClock.now < deadline {
            if let activity = try? await engine.activity(profile: profile), !activity.hasPendingUploads,
               await engine.pendingUploads(profile: profile).isEmpty {
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    private func unmountForCleanup(_ mountPoint: URL) {
        let process = Process()
        process.executableURL = URL(filePath: "/sbin/umount")
        process.arguments = [mountPoint.path(percentEncoded: false)]
        try? process.run()
        process.waitUntilExit()
    }
}
