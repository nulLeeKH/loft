import Darwin
import Foundation
import LOFTCore

/// Tries a route before it is saved. Everything happens in a private throwaway folder with its own
/// encrypted `rclone.conf` and control socket, so the disk's real config and any running mount are
/// never read, written or signalled. The throwaway config is locked with a one-time random passphrase
/// held in a `0600` file inside the `0700` folder, never with the disk's keychain secret, so a test
/// neither depends on nor prompts for any keychain item.
public struct RouteTester: Sendable {
    public static let displayName = "Route Test"
    static let passphraseFileName = "passphrase"

    private let rcloneLocator: RcloneLocator
    private let runner: any CommandRunning
    private let redirectChecker: any WebDAVRedirectChecking
    private let options: RcloneMountOptions
    private let timeouts: EngineTimeouts
    /// Short on purpose: the control socket path must fit in 103 bytes.
    private let temporaryRoot: URL
    private let makePassphrase: @Sendable () throws -> Data

    public init(
        rcloneLocator: RcloneLocator = RcloneLocator(),
        runner: any CommandRunning = ProcessCommandRunner(),
        redirectChecker: any WebDAVRedirectChecking = URLSessionRedirectChecker(),
        options: RcloneMountOptions = .standard,
        timeouts: EngineTimeouts = .standard,
        temporaryRoot: URL = URL(filePath: "/tmp", directoryHint: .isDirectory),
        makePassphrase: @escaping @Sendable () throws -> Data = { try ConfigSecret.generate() }
    ) {
        self.rcloneLocator = rcloneLocator
        self.runner = runner
        self.redirectChecker = redirectChecker
        self.options = options
        self.timeouts = timeouts
        self.temporaryRoot = temporaryRoot
        self.makePassphrase = makePassphrase
    }

    /// `login` is wiped and the throwaway folder, passphrase included, removed before returning, whatever the outcome.
    public func test(
        _ route: RouteConfig,
        folder: String,
        profileID: ProfileID,
        login: inout NASLogin
    ) async -> ProbeResult {
        defer { login.wipePassword() }
        guard let rclone = rcloneLocator.locate(), let workspace = makeWorkspace() else { return .unreachable }
        defer { Self.remove(workspace) }

        let paths = LOFTPaths(home: workspace)
        let profile = NASProfile(id: profileID, displayName: Self.displayName, routes: [route], folder: folder, modePreference: .pinned(route.id))
        guard (try? paths.profile(profileID).validatedSocketPath()) != nil,
              let passphraseFile = writeOneTimePassphrase(in: workspace) else { return .unreachable }
        defer { Self.shred(passphraseFile) }

        let builder = RcloneCommandBuilder(
            rclone: rclone,
            paths: paths.profile(profileID),
            secret: .readingPassphrase(at: passphraseFile),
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
        case .encryptionFailed, .encryptionMarkerMissing, .configLocked: .rejected(.configUnlockFailed)
        case .layout, .cannotCreateConfigFile, .controlDaemonUnavailable, .controlDaemonAlreadyRunning, .remoteRejected: .unreachable
        }
    }

    /// `mkdtemp` creates the folder with mode `0700`, owned by this user.
    private func makeWorkspace() -> URL? {
        var template = Array(temporaryRoot.appending(path: "loft-rt-XXXXXX").plainPath.utf8CString)
        guard let created = mkdtemp(&template) else { return nil }
        return URL(filePath: String(cString: created), directoryHint: .isDirectory)
    }

    /// The passphrase exists only in this file and in the rclone children reading it; the buffer is wiped at once.
    private func writeOneTimePassphrase(in workspace: URL) -> URL? {
        guard var passphrase = try? makePassphrase() else { return nil }
        defer { passphrase.resetBytes(in: passphrase.startIndex..<passphrase.endIndex) }
        let file = workspace.appending(path: Self.passphraseFileName)
        let descriptor = open(file.plainPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, LOFTPaths.privateFilePermissions)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        let written = passphrase.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        guard written == passphrase.count else {
            unlink(file.plainPath)
            return nil
        }
        return file
    }

    /// Overwrites the passphrase before unlinking it, so its bytes do not linger in freed blocks of the file.
    static func shred(_ file: URL) {
        let descriptor = open(file.plainPath, O_WRONLY | O_NOFOLLOW)
        if descriptor >= 0 {
            var info = stat()
            if fstat(descriptor, &info) == 0, info.st_size > 0 {
                let zeros = [UInt8](repeating: 0, count: Int(info.st_size))
                _ = zeros.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
                fsync(descriptor)
            }
            close(descriptor)
        }
        unlink(file.plainPath)
    }

    private static func remove(_ workspace: URL) {
        try? FileManager.default.removeItem(at: workspace)
    }
}
