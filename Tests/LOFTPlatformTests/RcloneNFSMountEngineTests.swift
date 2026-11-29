import Foundation
import Network
import LOFTCore
import Testing
@testable import LOFTPlatform

/// Engine paths that stop before any real mount. `/usr/bin/true` or a tiny script stands in for rclone.
@Suite struct RcloneNFSMountEngineTests {
    private func makeEngine(
        _ temporary: TemporaryDirectory,
        runner: ScriptedCommandRunner,
        redirects: ScriptedRedirectChecker = ScriptedRedirectChecker(),
        rclone: URL = URL(filePath: "/usr/bin/true"),
        mountTable: MountTable = .system
    ) -> RcloneNFSMountEngine {
        var timeouts = EngineTimeouts()
        timeouts.statusPoll = .milliseconds(20)
        return RcloneNFSMountEngine(
            paths: LOFTPaths(home: temporary.url),
            rcloneLocator: RcloneLocator(candidates: [rclone]),
            secretHelper: URL(filePath: "/Applications/LOFT.app/Contents/MacOS/LOFT"),
            runner: runner,
            redirectChecker: redirects,
            timeouts: timeouts,
            mountTable: mountTable
        )
    }

    @Test func probeListsTheDiskFolderOnce() async throws {
        let temporary = try TemporaryDirectory()
        let runner = ScriptedCommandRunner(fallback: CommandResult(exitCode: 0))
        let redirects = ScriptedRedirectChecker()
        let engine = makeEngine(temporary, runner: runner, redirects: redirects)

        #expect(await engine.probe(.webDAV, profile: Sample.profile(folder: "home")) == .ok)

        #expect(runner.invocations.map { $0.arguments[1] } == ["loft_webdav:home"])
        #expect(runner.invocations.allSatisfy { $0.arguments.first == "lsd" && $0.arguments.contains("--config") })
        #expect(redirects.checkedURLs.isEmpty)
    }

    @Test func aMissingFolderIsNamedByTheDiskFolder() async throws {
        let temporary = try TemporaryDirectory()
        let runner = ScriptedCommandRunner(fallback: CommandResult(exitCode: 3, standardError: "ERROR : error listing: directory not found"))
        let redirects = ScriptedRedirectChecker()
        let engine = makeEngine(temporary, runner: runner, redirects: redirects)

        #expect(await engine.probe(.webDAV, profile: Sample.profile(folder: "home")) == .rejected(.expectedRootUnavailable(path: "home")))
        #expect(await engine.probe(.webDAV, profile: Sample.profile()) == .rejected(.expectedRootUnavailable(path: "/")))
        #expect(redirects.checkedURLs.map(\.absoluteString) == ["https://nas.example.org:5006/home/", "https://nas.example.org:5006/"])
    }

    @Test func aRedirectBehindAListingFailureIsReported() async throws {
        let temporary = try TemporaryDirectory()
        let runner = ScriptedCommandRunner(fallback: CommandResult(exitCode: 1, standardError: "couldn't list files: XML syntax error on line 300"))
        let engine = makeEngine(temporary, runner: runner, redirects: ScriptedRedirectChecker(status: 301))

        #expect(await engine.probe(.webDAV, profile: Sample.profile()) == .rejected(.endpoint(.redirected(status: 301))))
    }

    @Test func loginFailuresNeverTriggerTheRedirectCheck() async throws {
        let temporary = try TemporaryDirectory()
        let runner = ScriptedCommandRunner(fallback: CommandResult(exitCode: 1, standardError: "couldn't list files: 401 Unauthorized: 401 Unauthorized"))
        let redirects = ScriptedRedirectChecker(status: 302)
        let engine = makeEngine(temporary, runner: runner, redirects: redirects)

        #expect(await engine.probe(.webDAV, profile: Sample.profile()) == .rejected(.authentication))
        #expect(redirects.checkedURLs.isEmpty)
    }

    @Test func probeOfAnUnconfiguredRouteRunsNothing() async throws {
        let temporary = try TemporaryDirectory()
        let runner = ScriptedCommandRunner()
        let profile = Sample.profile(routes: [Sample.smbRoute])

        #expect(await makeEngine(temporary, runner: runner).probe(.webDAV, profile: profile) == .unreachable)
        #expect(runner.invocations.isEmpty)
    }

    @Test func mountRefusesANonEmptyMountPointBeforeLaunchingAnything() async throws {
        let temporary = try TemporaryDirectory()
        let runner = ScriptedCommandRunner()
        let mountPoint = temporary.child("Mounts/Home NAS")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: mountPoint.appending(path: "notes.txt"))

        await #expect(throws: MountFailure.mountPointNotEmpty(entryCount: 1)) {
            try await makeEngine(temporary, runner: runner).mount(.smb, profile: Sample.profile())
        }
        #expect(FileManager.default.fileExists(atPath: mountPoint.appending(path: "notes.txt").path(percentEncoded: false)))
        #expect(runner.invocations.isEmpty)
    }

    @Test func unmountingWhatIsNotMountedOnlyRelocks() async throws {
        let temporary = try TemporaryDirectory()
        let runner = ScriptedCommandRunner()
        let mountPoint = temporary.child("Mounts/Home NAS")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)

        try await makeEngine(temporary, runner: runner).unmountIfIdle(profile: Sample.profile())

        #expect(MountPointGuard(mountPoint: mountPoint).isLocked)
        #expect(runner.invocations.isEmpty)
    }

    @Test func activityWithoutAMountIsAnError() async throws {
        let temporary = try TemporaryDirectory()
        await #expect(throws: EngineQueryError.notMounted) {
            try await makeEngine(temporary, runner: ScriptedCommandRunner()).activity(profile: Sample.profile())
        }
    }

    @Test func pendingUploadsComeFromTheDirtyCache() async throws {
        let temporary = try TemporaryDirectory()
        let engine = makeEngine(temporary, runner: ScriptedCommandRunner())
        let paths = try ProfileStore(paths: LOFTPaths(home: temporary.url)).prepareLayout(for: Sample.profileID)
        let record = paths.cacheDirectory(for: .webDAV).appending(path: "vfsMeta/loft_webdav/a.txt")
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"Dirty":true}"#.utf8).write(to: record)

        #expect(await engine.pendingUploads(profile: Sample.profile()) == [.webDAV: PendingUploads(dirtyFiles: 1)])
    }

    @Test func nothingIsAdoptedWithoutALoftMount() async throws {
        let temporary = try TemporaryDirectory()
        #expect(await makeEngine(temporary, runner: ScriptedCommandRunner()).adoptExistingMount(profile: Sample.profile()) == nil)
    }

    @Test func anOrphanedLoopbackMountIsUnmountedWithoutForceAndRemounted() async throws {
        let temporary = try TemporaryDirectory()
        let launched = temporary.child("rclone-launched")
        let rclone = temporary.child("fake-rclone")
        try Data("#!/bin/sh\n/usr/bin/touch '\(launched.path(percentEncoded: false))'\n/bin/sleep 2\n".utf8).write(to: rclone)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rclone.path(percentEncoded: false))
        let mountPoint = temporary.child("Mounts/Home NAS")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)

        let table = StagedMountTable(.loopbackNFS)
        table.remountsOnceExists(launched)
        let runner = ScriptedCommandRunner(replies: [{ invocation in
            guard invocation.executable == MountCommands.umount else { return nil }
            table.clear()
            return CommandResult(exitCode: 0)
        }])
        let engine = makeEngine(temporary, runner: runner, rclone: rclone, mountTable: table.mountTable)

        try await engine.mount(.smb, profile: Sample.profile())

        #expect(runner.invocations.map(\.executable) == [MountCommands.umount])
        #expect(runner.invocations.allSatisfy { !$0.arguments.contains("force") })
        #expect(runner.invocations.first?.arguments.last?.hasSuffix("Mounts/Home NAS") == true)
        #expect(FileManager.default.fileExists(atPath: launched.path(percentEncoded: false)))
    }

    @Test func anOrphanedLoopbackMountThatStaysBusyIsLeftAlone() async throws {
        let temporary = try TemporaryDirectory()
        let mountPoint = temporary.child("Mounts/Home NAS")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let table = StagedMountTable(.loopbackNFS)
        let runner = ScriptedCommandRunner(fallback: CommandResult(exitCode: 16, standardError: "umount: unmount(Home NAS): Resource busy"))
        let engine = makeEngine(temporary, runner: runner, mountTable: table.mountTable)

        await #expect(throws: MountFailure.mountPointOccupiedByForeignMount) {
            try await engine.mount(.smb, profile: Sample.profile())
        }
        #expect(runner.invocations.map(\.executable) == [MountCommands.umount])
        #expect(runner.invocations.allSatisfy { !$0.arguments.contains("force") })
    }

    @Test(arguments: [StagedMountTable.Mounted.externalDrive, .smbShare])
    func aForeignMountIsNeverUnmounted(mounted: StagedMountTable.Mounted) async throws {
        let temporary = try TemporaryDirectory()
        let mountPoint = temporary.child("Mounts/Home NAS")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let runner = ScriptedCommandRunner()
        let engine = makeEngine(temporary, runner: runner, mountTable: StagedMountTable(mounted).mountTable)

        await #expect(throws: MountFailure.mountPointOccupiedByForeignMount) {
            try await engine.mount(.smb, profile: Sample.profile())
        }
        #expect(runner.invocations.isEmpty)
    }
}

/// Pretends something is mounted on every path it is asked about, without mounting anything.
final class StagedMountTable: @unchecked Sendable {
    enum Mounted: Sendable, CaseIterable {
        case loopbackNFS
        case externalDrive
        case smbShare

        func fileSystem(on path: String) -> MountedFileSystem {
            switch self {
            case .loopbackNFS: MountedFileSystem(source: "localhost:/", mountedOn: path, typeName: "nfs")
            case .externalDrive: MountedFileSystem(source: "/dev/disk4s1", mountedOn: path, typeName: "apfs")
            case .smbShare: MountedFileSystem(source: "//user@nas/share", mountedOn: path, typeName: "smbfs")
            }
        }
    }

    private let lock = NSLock()
    private var mounted: Mounted?
    private var remountMarker: URL?

    init(_ mounted: Mounted) {
        self.mounted = mounted
    }

    func clear() {
        lock.withLock { mounted = nil }
    }

    /// Reports a fresh loopback export once `marker` exists, as a real rclone mount would.
    func remountsOnceExists(_ marker: URL) {
        lock.withLock { remountMarker = marker }
    }

    var mountTable: MountTable {
        MountTable { [self] path in
            let (current, marker) = lock.withLock { (mounted, remountMarker) }
            if let current { return current.fileSystem(on: path) }
            guard let marker, FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)) else { return nil }
            return Mounted.loopbackNFS.fileSystem(on: path)
        }
    }
}

@Suite struct SystemHealthProbeTests {
    @Test func bundledRcloneWinsOverSystemInstalls() throws {
        let temporary = try TemporaryDirectory()
        let app = temporary.child("LOFT.app")
        let bundled = app.appending(path: "Contents/Helpers/rclone")
        try FileManager.default.createDirectory(at: bundled.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: bundled)
        chmod(bundled.path(percentEncoded: false), 0o755)

        let candidates = RcloneLocator.defaultCandidates(appBundle: app)

        #expect(candidates.map { $0.path(percentEncoded: false) } == [
            bundled.path(percentEncoded: false), "/usr/local/bin/rclone", "/opt/homebrew/bin/rclone",
        ])
        #expect(RcloneLocator(candidates: candidates).locate() == bundled)
    }

    @Test func nonExecutableCandidatesAreSkipped() throws {
        let temporary = try TemporaryDirectory()
        let plainFile = temporary.child("rclone")
        try Data().write(to: plainFile)

        #expect(RcloneLocator(candidates: [plainFile, temporary.child("absent")]).locate() == nil)
    }

    @Test func factsComeFromTheProbeWithoutMounting() async throws {
        let temporary = try TemporaryDirectory()
        let runner = ScriptedCommandRunner(fallback: CommandResult(exitCode: 0, standardOutput: "rclone v1.72.0\n- go/tags: none\n"))
        let keychain = InMemoryKeychain()
        let credentials = KeychainCredentialStore(keychain: keychain)
        try await credentials.createConfigSecret(for: Sample.profileID)
        let paths = LOFTPaths(home: temporary.url)
        let probe = SystemHealthProbe(
            paths: paths,
            rcloneLocator: RcloneLocator(candidates: [URL(filePath: "/usr/bin/true")]),
            credentials: credentials,
            runner: runner
        )

        let facts = await probe.collectFacts(for: Sample.profile())

        #expect(facts.rcloneVersion == "v1.72.0")
        #expect(facts.mountPoint == .ready)
        #expect(facts.hasConfigSecret)
        #expect(!facts.isConfigEncrypted)
        #expect(runner.invocations.map(\.arguments) == [["version", "--config", ""]])
        #expect(HealthChecker().verdict(for: facts) == .needsAttention(.configUnlockFailed))
    }

    @Test func missingRcloneIsTheOnlyEnvironmentProblem() async throws {
        let temporary = try TemporaryDirectory()
        let runner = ScriptedCommandRunner()
        let credentials = KeychainCredentialStore(keychain: InMemoryKeychain())
        try await credentials.createConfigSecret(for: Sample.profileID)
        let probe = SystemHealthProbe(
            paths: LOFTPaths(home: temporary.url),
            rcloneLocator: RcloneLocator(candidates: [temporary.child("absent")]),
            credentials: credentials,
            runner: runner
        )

        let facts = await probe.collectFacts(for: Sample.profile())

        #expect(facts.rcloneVersion == nil)
        #expect(runner.invocations.isEmpty)
        #expect(HealthChecker().verdict(for: facts) == .needsAttention(.rcloneMissing))
    }
}

/// A loopback listener that stands in for an SMB server's open port. Nothing leaves this Mac.
private final class LoopbackListener: @unchecked Sendable {
    let listener: NWListener
    let port: UInt16

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in connection.cancel() }
        self.listener = listener
        port = await withCheckedContinuation { continuation in
            let resumed = LockedFlag()
            listener.stateUpdateHandler = { state in
                if case .ready = state, resumed.setOnce() { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                if case .failed = state, resumed.setOnce() { continuation.resume(returning: 0) }
            }
            listener.start(queue: .global())
        }
    }

    deinit { listener.cancel() }

    private final class LockedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var isSet = false
        func setOnce() -> Bool { lock.withLock { defer { isSet = true }; return !isSet } }
    }
}

@Suite struct WholeServerProbeTests {
    @Test func probingAWholeServerRouteListsTheServerRootOnItsPort() async throws {
        let temporary = try TemporaryDirectory()
        let listener = try await LoopbackListener()
        try #require(listener.port != 0)
        let route = RouteConfig(
            id: RouteID(rawValue: "smb-0a1b2c")!,
            endpoint: .smb(SMBEndpoint(host: "127.0.0.1", shareRoot: "", port: Int(listener.port))),
            accountID: Sample.account
        )
        let runner = ScriptedCommandRunner(fallback: CommandResult(exitCode: 0))
        let engine = RcloneNFSMountEngine(
            paths: LOFTPaths(home: temporary.url),
            rcloneLocator: RcloneLocator(candidates: [URL(filePath: "/usr/bin/true")]),
            secretHelper: URL(filePath: "/Applications/LOFT.app/Contents/MacOS/LOFT"),
            runner: runner,
            redirectChecker: ScriptedRedirectChecker()
        )

        #expect(await engine.probe(route.id, profile: Sample.profile(routes: [route])) == .ok)
        #expect(await engine.probe(route.id, profile: Sample.profile(folder: "personal", routes: [route])) == .ok)
        #expect(runner.invocations.map { $0.arguments[1] } == ["loft_smb-0a1b2c:", "loft_smb-0a1b2c:personal"])
    }

    @Test func aCustomSMBPortReachesTheRcloneRemote() throws {
        let route = RouteConfig(
            id: RouteID(rawValue: "smb-0a1b2c")!,
            endpoint: .smb(SMBEndpoint(host: "nas.local", shareRoot: "", port: 4450)),
            accountID: Sample.account
        )
        let body = RemoteRequestBody.make(route: route, login: NASLogin(username: "someone", password: Array("pw".utf8)))
        let decoded = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let parameters = try #require(decoded["parameters"] as? [String: String])
        #expect(parameters["host"] == "nas.local")
        #expect(parameters["port"] == "4450")

        let defaultBody = RemoteRequestBody.make(route: Sample.smbRoute, login: NASLogin(username: "someone", password: Array("pw".utf8)))
        let defaultParameters = try #require((try JSONSerialization.jsonObject(with: defaultBody) as? [String: Any])?["parameters"] as? [String: String])
        #expect(defaultParameters["port"] == nil)
    }
}
