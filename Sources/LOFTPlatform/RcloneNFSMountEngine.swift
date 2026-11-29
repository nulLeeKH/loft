import Darwin
import Foundation
import LOFTCore
import Network

public struct EngineTimeouts: Sendable, Equatable {
    public var mountConfirmation: Duration = .seconds(15)
    public var probe: Duration = .seconds(30)
    public var portCheck: Duration = .seconds(2)
    public var redirectCheck: Duration = .seconds(5)
    public var unmountCommand: Duration = .seconds(15)
    public var processExit: Duration = .seconds(10)
    public var statusPoll: Duration = .milliseconds(250)
    public var staleMountClear: Duration = .seconds(3)

    public init() {}

    public static let standard = EngineTimeouts()
}

public enum EngineQueryError: Error, Sendable, Equatable {
    case notMounted
    case indeterminate
}

/// `MountEngine` backed by `rclone nfsmount`: rclone serves the remote on a loopback NFS server and the
/// built-in macOS NFS client mounts it, so no third-party driver or system extension is needed.
///
/// There is no forced unmount, no SIGKILL and no cache deletion anywhere in this type (invariant I7). rclone answers SIGTERM on a live NFS mount with `diskutil umount force`, so this
/// type only signals an rclone whose mount is already gone or never appeared.
public actor RcloneNFSMountEngine: MountEngine {
    public nonisolated let exits: AsyncStream<EngineExit>
    private let exitContinuation: AsyncStream<EngineExit>.Continuation

    private let paths: LOFTPaths
    private let store: ProfileStore
    private let rcloneLocator: RcloneLocator
    private let secretHelper: URL
    private let runner: any CommandRunning
    private let redirectChecker: any WebDAVRedirectChecking
    private let options: RcloneMountOptions
    private let timeouts: EngineTimeouts
    private let mountTable: MountTable

    private var sessions: [ProfileID: MountSession] = [:]
    private var busyProfiles: Set<ProfileID> = []

    public init(
        paths: LOFTPaths = LOFTPaths(),
        rcloneLocator: RcloneLocator = RcloneLocator(),
        secretHelper: URL,
        runner: any CommandRunning = ProcessCommandRunner(),
        redirectChecker: any WebDAVRedirectChecking = URLSessionRedirectChecker(),
        options: RcloneMountOptions = .standard,
        timeouts: EngineTimeouts = .standard,
        mountTable: MountTable = .system
    ) {
        self.paths = paths
        self.store = ProfileStore(paths: paths)
        self.rcloneLocator = rcloneLocator
        self.secretHelper = secretHelper
        self.runner = runner
        self.redirectChecker = redirectChecker
        self.options = options
        self.timeouts = timeouts
        self.mountTable = mountTable
        (exits, exitContinuation) = AsyncStream.makeStream(of: EngineExit.self)
    }

    // MARK: - Probe

    public func probe(_ routeID: RouteID, profile: NASProfile) async -> ProbeResult {
        guard let route = profile.route(routeID), let builder = builder(for: profile) else { return .unreachable }
        return await Self.probe(route, profile: profile, builder: builder, runner: runner, redirectChecker: redirectChecker, timeouts: timeouts)
    }

    /// One `rclone lsd` of the disk's folder, shared with `RouteTester` so a saved and an unsaved route are judged alike.
    static func probe(
        _ route: RouteConfig,
        profile: NASProfile,
        builder: RcloneCommandBuilder,
        runner: any CommandRunning,
        redirectChecker: any WebDAVRedirectChecking,
        timeouts: EngineTimeouts
    ) async -> ProbeResult {
        if let (host, port) = Self.portToCheck(route.endpoint) {
            let portOpen = await TCPPortCheck.isOpen(host: host, port: UInt16(clamping: port), timeout: timeouts.portCheck)
            guard portOpen else { return .unreachable }
        }

        let result = await runner.run(builder.listDirectories(route, profile: profile), timeout: timeouts.probe)
        let outcome = ProbeOutcomeClassifier.classify(result, folder: profile.folder, ftpSecurity: route.ftpSecurity)
        guard case .webDAV(let endpoint) = route.endpoint, Self.mayHideRedirect(outcome) else { return outcome }
        let target = URLSessionRedirectChecker.target(endpoint, folder: profile.folder)
        guard let status = await redirectChecker.redirectStatus(of: target, timeout: timeouts.redirectCheck) else { return outcome }
        return .rejected(.endpoint(.redirected(status: status)))
    }

    /// SMB and FTP fail fast on a closed port; WebDAV leaves that to rclone and the redirect check.
    static func portToCheck(_ endpoint: RouteEndpoint) -> (host: String, port: Int)? {
        switch endpoint {
        case .smb(let endpoint): (endpoint.host, endpoint.effectivePort)
        case .ftp(let endpoint): (endpoint.host, endpoint.effectivePort)
        case .webDAV: nil
        }
    }

    /// Failures a followed redirect can masquerade as. Login, TLS and network failures speak for themselves.
    static func mayHideRedirect(_ outcome: ProbeResult) -> Bool {
        switch outcome {
        case .rejected(.expectedRootUnavailable), .rejected(.endpoint(.notWebDAV)): true
        default: false
        }
    }

    // MARK: - Mount

    public func mount(_ route: RouteID, profile: NASProfile) async throws(MountFailure) {
        guard busyProfiles.insert(profile.id).inserted else { throw .engineExited }
        defer { busyProfiles.remove(profile.id) }

        guard let routeConfig = profile.route(route), let builder = builder(for: profile) else { throw .engineExited }
        let profilePaths = try preparedProfilePaths(for: profile)
        let mountPoint: URL
        do {
            mountPoint = try paths.mountPoint(for: profile)
        } catch {
            throw .mountPointUnsafe(.ownerMismatch)
        }
        let guardian = MountPointGuard(mountPoint: mountPoint, mountTable: mountTable)

        if let existing = sessions[profile.id], existing.route == route, guardian.mountedFileSystem()?.isLoopbackNFS == true {
            return
        }
        if let mounted = guardian.mountedFileSystem() {
            if let adopted = await adoptExistingMount(profile: profile) {
                guard adopted == route else { throw .mountPointOccupiedByForeignMount }
                return
            }
            guard mounted.isLoopbackNFS, await clearOrphanedLoopbackMount(at: guardian) else {
                throw .mountPointOccupiedByForeignMount
            }
        }

        switch guardian.prepare() {
        case .ready: break
        case .notEmpty(let entryCount): throw .mountPointNotEmpty(entryCount: entryCount)
        case .occupiedByForeignMount: throw .mountPointOccupiedByForeignMount
        case .unsafe(let defect): throw .mountPointUnsafe(defect)
        }

        try await clearStaleControlSocket(at: profilePaths)

        let log = RotatingLogFile(file: profilePaths.rcloneLog)
        let child: ChildProcess
        do {
            child = try ChildProcess(builder.mount(routeConfig, profile: profile, mountPoint: mountPoint)) { log.append($0) }
        } catch {
            throw .engineExited
        }

        if let failure = await awaitMountConfirmation(of: child, at: guardian) {
            await abandonFailedStart(child, socketPath: profilePaths.rcSocket, guardian: guardian)
            throw failure
        }

        let session = MountSession(route: route, mountPoint: mountPoint, socket: profilePaths.rcSocket, process: .child(child))
        sessions[profile.id] = session
        let profileID = profile.id
        child.onExit { [weak self] status in
            Task { await self?.engineProcessExited(profileID, token: session.token, status: status) }
        }
    }

    /// A loopback NFS export with no rclone left to answer for it is what a crashed or force-quit LOFT leaves
    /// behind. It is unmounted without force, so files still open on it keep it mounted and the mount fails.
    private func clearOrphanedLoopbackMount(at guardian: MountPointGuard) async -> Bool {
        guard await unmountWithoutForce(guardian.mountPoint) else { return false }
        let deadline = ContinuousClock.now.advanced(by: timeouts.staleMountClear)
        while guardian.mountedFileSystem() != nil {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: timeouts.statusPoll)
        }
        return true
    }

    /// Success means `statfs` shows rclone's loopback NFS export on the mount point. A live process or RC
    /// socket proves nothing: rclone starts both before `mount_nfs` runs. The mount point was verified
    /// empty and unmounted just before the child started, so the export that appears there is its own.
    private func awaitMountConfirmation(of child: ChildProcess, at guardian: MountPointGuard) async -> MountFailure? {
        let deadline = ContinuousClock.now.advanced(by: timeouts.mountConfirmation)
        while ContinuousClock.now < deadline {
            if guardian.mountedFileSystem()?.isLoopbackNFS == true { return nil }
            if let startupFailure = MountStderrDiagnoser.diagnose(child.recentStandardError) {
                return startupFailure.mountFailure
            }
            guard child.isRunning else { return .engineExited }
            try? await Task.sleep(for: timeouts.statusPoll)
        }
        return guardian.mountedFileSystem()?.isLoopbackNFS == true ? nil : .timedOut
    }

    private func abandonFailedStart(_ child: ChildProcess, socketPath: URL, guardian: MountPointGuard) async {
        child.terminate()
        await child.waitForExit(timeout: timeouts.processExit)
        if !child.isRunning { unlink(socketPath.path(percentEncoded: false)) }
        if guardian.mountedFileSystem() == nil { guardian.lock() }
    }

    private func preparedProfilePaths(for profile: NASProfile) throws(MountFailure) -> ProfilePaths {
        do {
            let profilePaths = try store.prepareLayout(for: profile.id, routes: profile.routes.map(\.id))
            _ = try profilePaths.validatedSocketPath()
            try PrivateDirectory.verify(profilePaths.runDirectory)
            return profilePaths
        } catch {
            throw .engineExited
        }
    }

    /// A socket that answers belongs to a live rclone of this profile; a mount-less one is asked to quit.
    private func clearStaleControlSocket(at profilePaths: ProfilePaths) async throws(MountFailure) {
        let socketPath = profilePaths.rcSocket.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: socketPath) else { return }
        let client = RcloneRCClient(socketPath: socketPath, timeout: .seconds(2))
        if await client.isResponsive() {
            _ = try? await client.call(.coreQuit)
            let deadline = ContinuousClock.now.advanced(by: timeouts.processExit)
            while ContinuousClock.now < deadline, await client.isResponsive() {
                try? await Task.sleep(for: timeouts.statusPoll)
            }
            guard await !client.isResponsive() else { throw .engineExited }
        }
        unlink(socketPath)
    }

    // MARK: - Unmount

    public func unmountIfIdle(profile: NASProfile) async throws(UnmountRefusal) {
        guard busyProfiles.insert(profile.id).inserted else { throw UnmountRefusal(cause: .volumeBusy) }
        defer { busyProfiles.remove(profile.id) }

        guard let mountPoint = try? paths.mountPoint(for: profile) else { throw UnmountRefusal(cause: .volumeBusy) }
        let guardian = MountPointGuard(mountPoint: mountPoint, mountTable: mountTable)
        guard guardian.mountedFileSystem() != nil else {
            sessions[profile.id] = nil
            guardian.lock()
            return
        }
        if sessions[profile.id] == nil, await adoptExistingMount(profile: profile) == nil {
            throw UnmountRefusal(cause: .volumeBusy)
        }
        guard var session = sessions[profile.id] else { throw UnmountRefusal(cause: .volumeBusy) }

        let client = RcloneRCClient(socketPath: session.socket.path(percentEncoded: false), timeout: .seconds(5))
        try await refuseUnlessUploadsSettled(client)
        guard await OpenFileScanner(runner: runner).scan(mountPoint) == .idle else {
            throw UnmountRefusal(cause: .openFiles)
        }

        session.isStopping = true
        sessions[profile.id] = session
        guard await unmountWithoutForce(mountPoint) else {
            session.isStopping = false
            sessions[profile.id] = session
            throw UnmountRefusal(cause: .volumeBusy)
        }

        if await session.process.waitForExit(timeout: timeouts.processExit) == false {
            session.process.terminate()
            _ = await session.process.waitForExit(timeout: timeouts.processExit)
        }
        guard guardian.mountedFileSystem() == nil else { throw UnmountRefusal(cause: .volumeBusy) }
        if await !client.isResponsive() { unlink(session.socket.path(percentEncoded: false)) }
        guardian.lock()
    }

    /// Why a safe disconnect would be refused right now, or `nil` when the volume looks idle.
    /// Read-only: it never unmounts, signals rclone or touches the cache.
    public func busyCause(profile: NASProfile) async -> BusyCause? {
        guard let mountPoint = try? paths.mountPoint(for: profile) else { return .volumeBusy }
        guard MountPointGuard(mountPoint: mountPoint, mountTable: mountTable).mountedFileSystem() != nil else { return nil }
        if sessions[profile.id] == nil, await adoptExistingMount(profile: profile) == nil { return .volumeBusy }
        guard let session = sessions[profile.id] else { return .volumeBusy }
        let client = RcloneRCClient(socketPath: session.socket.path(percentEncoded: false), timeout: .seconds(5))
        do {
            try await refuseUnlessUploadsSettled(client)
        } catch {
            return error.cause
        }
        return await OpenFileScanner(runner: runner).scan(mountPoint) == .idle ? nil : .openFiles
    }

    private func refuseUnlessUploadsSettled(_ client: RcloneRCClient) async throws(UnmountRefusal) {
        let stats = try? await client.call(.vfsStats)
        guard let activity = stats.flatMap(VFSStatsDecoder.activity(from:)),
              !activity.hasPendingUploads, activity.erroredFiles == 0 else {
            throw UnmountRefusal(cause: .pendingUploads)
        }
        let queue = try? await client.call(.vfsQueue)
        guard queue.map(VFSQueueDecoder.state(from:))?.isProvablyEmpty == true else {
            throw UnmountRefusal(cause: .pendingUploads)
        }
    }

    /// `/sbin/umount` first because only it explains failures; `diskutil unmount` (never `force`) as fallback.
    private func unmountWithoutForce(_ mountPoint: URL) async -> Bool {
        let path = mountPoint.plainPath
        let umount = await runner.run(CommandInvocation(executable: MountCommands.umount, arguments: [path]), timeout: timeouts.unmountCommand)
        if umount.exitCode == 0 { return true }
        let reportedBusy = umount.standardError.lowercased().contains("busy")
        guard !reportedBusy, !umount.timedOut else { return false }
        let diskutil = await runner.run(CommandInvocation(executable: MountCommands.diskutil, arguments: ["unmount", path]), timeout: timeouts.unmountCommand)
        return diskutil.exitCode == 0
    }

    // MARK: - Activity

    public func activity(profile: NASProfile) async throws -> TransferActivity {
        guard let session = sessions[profile.id] else { throw EngineQueryError.notMounted }
        let client = RcloneRCClient(socketPath: session.socket.path(percentEncoded: false), timeout: .seconds(5))
        guard let data = try? await client.call(.vfsStats), let activity = VFSStatsDecoder.activity(from: data) else {
            throw EngineQueryError.indeterminate
        }
        return activity
    }

    public func pendingUploads(profile: NASProfile) async -> [RouteID: PendingUploads] {
        DirtyCacheScanner(paths: paths.profile(profile.id)).pendingUploads()
    }

    // MARK: - Re-adoption

    /// Takes over a LOFT mount left by a previous app run when its RC socket still answers.
    @discardableResult
    public func adoptExistingMount(profile: NASProfile) async -> RouteID? {
        if let session = sessions[profile.id] { return session.route }
        guard let mountPoint = try? paths.mountPoint(for: profile),
              MountPointGuard(mountPoint: mountPoint, mountTable: mountTable).mountedFileSystem()?.isLoopbackNFS == true else { return nil }

        let socket = paths.profile(profile.id).rcSocket
        let client = RcloneRCClient(socketPath: socket.path(percentEncoded: false), timeout: .seconds(2))
        guard let route = await client.mountedRoute(),
              let pid = await client.processID(), kill(pid, 0) == 0 else { return nil }

        let token = UUID()
        let profileID = profile.id
        let watcher = AdoptedProcessWatcher(processIdentifier: pid) { [weak self] in
            Task { await self?.engineProcessExited(profileID, token: token, status: nil) }
        }
        sessions[profile.id] = MountSession(route: route, mountPoint: mountPoint, socket: socket, process: .adopted(watcher), token: token)
        return route
    }

    // MARK: - Exit handling

    private func engineProcessExited(_ profileID: ProfileID, token: UUID, status: Int32?) {
        guard let session = sessions[profileID], session.token == token else { return }
        sessions[profileID] = nil
        let guardian = MountPointGuard(mountPoint: session.mountPoint, mountTable: mountTable)
        if guardian.mountedFileSystem() == nil {
            unlink(session.socket.path(percentEncoded: false))
            guardian.lock()
        }
        let exitedCleanly = session.isStopping && (status ?? 0) == 0
        exitContinuation.yield(EngineExit(route: session.route, isAbnormal: !exitedCleanly))
    }

    private func builder(for profile: NASProfile) -> RcloneCommandBuilder? {
        guard let rclone = rcloneLocator.locate() else { return nil }
        return RcloneCommandBuilder(
            rclone: rclone,
            paths: paths.profile(profile.id),
            secret: ConfigSecretCommand(helperExecutable: secretHelper, profileID: profile.id),
            options: options,
            home: paths.home.path(percentEncoded: false)
        )
    }
}

struct MountSession: Sendable {
    enum EngineProcess: Sendable {
        case child(ChildProcess)
        case adopted(AdoptedProcessWatcher)

        func terminate() {
            switch self {
            case .child(let child): child.terminate()
            case .adopted(let watcher): watcher.terminate()
            }
        }

        /// `true` once the process is gone.
        func waitForExit(timeout: Duration) async -> Bool {
            switch self {
            case .child(let child):
                return await child.waitForExit(timeout: timeout) != nil
            case .adopted(let watcher):
                let deadline = ContinuousClock.now.advanced(by: timeout)
                while ContinuousClock.now < deadline, watcher.isRunning {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                return !watcher.isRunning
            }
        }
    }

    let route: RouteID
    let mountPoint: URL
    let socket: URL
    let process: EngineProcess
    var token = UUID()
    var isStopping = false
}

enum TCPPortCheck {
    static func isOpen(host: String, port: UInt16, timeout: Duration) async -> Bool {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: .tcp)
        let outcome = SingleResume()
        let isOpen = await withCheckedContinuation { continuation in
            outcome.install(continuation)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: outcome.resume(true)
                case .failed, .waiting, .cancelled: outcome.resume(false)
                default: break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout.timeInterval) {
                outcome.resume(false)
            }
        }
        connection.cancel()
        return isOpen
    }

    private final class SingleResume: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?

        func install(_ continuation: CheckedContinuation<Bool, Never>) {
            lock.withLock { self.continuation = continuation }
        }

        func resume(_ value: Bool) {
            let pending = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            pending?.resume(returning: value)
        }
    }
}
