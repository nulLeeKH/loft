import Darwin
import Foundation
import LOFTCore

/// A downloaded, verified and unpacked release waiting to be installed. Nothing outside `directory`
/// has been touched yet, so it can wait for the disks to go idle for as long as it takes.
public struct StagedUpdate: Sendable, Equatable {
    public let manifest: UpdateManifest
    public let directory: URL
    public let appBundle: URL

    public init(manifest: UpdateManifest, directory: URL, appBundle: URL) {
        self.manifest = manifest
        self.directory = directory
        self.appBundle = appBundle
    }
}

/// Starts the freshly installed bundle once the running process has quit.
public protocol AppRelaunching: Sendable {
    func scheduleRelaunch(of app: URL) throws(UpdateFailure)
}

/// A detached shell waits for this process to exit, then opens the new bundle. The path and process
/// identifier travel as positional arguments, never spliced into the script.
public struct WaitingShellRelauncher: AppRelaunching {
    static let script = #"while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open "$2""#

    public init() {}

    public func scheduleRelaunch(of app: URL) throws(UpdateFailure) {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", Self.script, "loft-relaunch", String(getpid()), app.plainPath]
        process.environment = ChildEnvironment.minimal()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw .installFailed
        }
    }
}

/// Replaces the installed `LOFT.app` in two separate steps. `stageUpdate` only downloads, verifies and
/// unpacks into a private folder. `installStagedUpdate` first has every disk disconnected while idle,
/// never by force, and swaps the bundle only when all of them are.
public struct AppBundleUpdater: Sendable {
    public static let bundleName = "LOFT.app"
    public static let bundleIdentifier = "com.burgess1977.loft"
    public static let maximumArchiveBytes = 512 * 1024 * 1024
    public static let downloadTimeout: Duration = .seconds(600)
    static let toolTimeout: Duration = .seconds(120)
    static let requiredExecutables = ["Contents/MacOS/LOFT", "Contents/Helpers/rclone"]

    public let installedApp: URL
    private let verifier: UpdateVerifier
    private let transport: any UpdateTransport
    private let runner: any CommandRunning
    private let relauncher: any AppRelaunching
    private let stagingRoot: URL

    public init(
        installedApp: URL = Bundle.main.bundleURL,
        verifier: UpdateVerifier = UpdateVerifier(),
        transport: any UpdateTransport = URLSessionUpdateTransport(),
        runner: any CommandRunning = ProcessCommandRunner(),
        relauncher: any AppRelaunching = WaitingShellRelauncher(),
        stagingRoot: URL = FileManager.default.temporaryDirectory
    ) {
        self.installedApp = installedApp
        self.verifier = verifier
        self.transport = transport
        self.runner = runner
        self.relauncher = relauncher
        self.stagingRoot = stagingRoot
    }

    /// An in-place install swaps the bundle next to itself, so it needs a writable bundle on a writable
    /// volume. A copy run straight from a mounted disk image or a translocated quarantine copy has neither.
    public static func canInstallInPlace(at app: URL) -> Bool {
        guard app.pathExtension == "app", isRealDirectory(app) else { return false }
        var volume = statfs()
        guard statfs(app.plainPath, &volume) == 0, volume.f_flags & UInt32(MNT_RDONLY) == 0 else { return false }
        return access(app.deletingLastPathComponent().plainPath, W_OK) == 0 && access(app.plainPath, W_OK) == 0
    }

    // MARK: - Stage

    public func stageUpdate(manifest: UpdateManifest) async throws(UpdateFailure) -> StagedUpdate {
        try await stageUpdate(manifest: manifest, progress: { _ in })
    }

    public func stageUpdate(
        manifest: UpdateManifest,
        progress: @escaping @Sendable (StagingProgress) async -> Void
    ) async throws(UpdateFailure) -> StagedUpdate {
        try verifier.verifyManifest(manifest)
        let directory = try makePrivateDirectory()
        do {
            let archive = directory.appending(path: "update.tar.gz")
            try await transport.download(
                manifest.archiveURL,
                to: archive,
                timeout: Self.downloadTimeout,
                maximumBytes: Self.maximumArchiveBytes,
                progress: { await progress(.downloading($0)) }
            )
            await progress(.verifying)
            try verifier.verify(archiveAt: archive, against: manifest)

            let unpacked = directory.appending(path: "unpacked", directoryHint: .isDirectory)
            try await unpack(archive, into: unpacked)
            try? FileManager.default.removeItem(at: archive)

            let staged = StagedUpdate(manifest: manifest, directory: directory, appBundle: unpacked.appending(path: Self.bundleName, directoryHint: .isDirectory))
            try await validateBundle(of: staged)
            return staged
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    public func discard(_ staged: StagedUpdate) {
        try? FileManager.default.removeItem(at: staged.directory)
    }

    // MARK: - Install

    /// `prepareSafeDisconnect` disconnects every disk that is idle and returns the ones it could not.
    /// Any busy disk stops the install with the staged bundle kept, so it can be retried once they are idle.
    public func installStagedUpdate(
        _ staged: StagedUpdate,
        prepareSafeDisconnect: @Sendable () async -> [ProfileID]
    ) async throws(UpdateFailure) {
        try await validateBundle(of: staged)
        let busy = await prepareSafeDisconnect()
        guard busy.isEmpty else { throw .busyDisks(busy) }

        try swapInstalledBundle(with: staged.appBundle)
        discard(staged)
        try relauncher.scheduleRelaunch(of: installedApp)
    }

    /// Copies the new bundle next to the installed one, then exchanges the two in one atomic rename.
    /// If anything fails before the exchange, the installed bundle is exactly as it was.
    func swapInstalledBundle(with newBundle: URL) throws(UpdateFailure) {
        let parent = installedApp.deletingLastPathComponent()
        let incoming = parent.appending(path: ".\(Self.bundleName).incoming-\(UUID().uuidString.prefix(8).lowercased())", directoryHint: .isDirectory)
        do {
            try FileManager.default.copyItem(at: newBundle, to: incoming)
        } catch {
            try? FileManager.default.removeItem(at: incoming)
            throw .installFailed
        }

        guard FileManager.default.fileExists(atPath: installedApp.plainPath) else {
            guard rename(incoming.plainPath, installedApp.plainPath) == 0 else {
                try? FileManager.default.removeItem(at: incoming)
                throw .installFailed
            }
            return
        }
        guard renamex_np(incoming.plainPath, installedApp.plainPath, UInt32(RENAME_SWAP)) == 0 else {
            try? FileManager.default.removeItem(at: incoming)
            throw .installFailed
        }
        try? FileManager.default.removeItem(at: incoming)
    }

    // MARK: - Helpers

    private func makePrivateDirectory() throws(UpdateFailure) -> URL {
        var template = Array(stagingRoot.appending(path: "loft-update-XXXXXXXX").plainPath.utf8CString)
        guard let created = mkdtemp(&template) else { throw .installFailed }
        return URL(filePath: String(cString: created), directoryHint: .isDirectory)
    }

    /// Every entry must sit inside `LOFT.app/`; the system tar also refuses absolute and `..` paths.
    private func unpack(_ archive: URL, into destination: URL) async throws(UpdateFailure) {
        let tar = URL(filePath: "/usr/bin/tar")
        let listing = await runner.run(CommandInvocation(executable: tar, arguments: ["-tzf", archive.plainPath]), timeout: Self.toolTimeout)
        guard listing.exitCode == 0, !listing.timedOut, Self.entriesStayInsideBundle(listing.standardOutput) else {
            throw .bundleInvalid
        }
        do {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            throw .installFailed
        }
        let extraction = await runner.run(
            CommandInvocation(executable: tar, arguments: ["-xzf", archive.plainPath, "-C", destination.plainPath]),
            timeout: Self.toolTimeout
        )
        guard extraction.exitCode == 0, !extraction.timedOut else { throw .bundleInvalid }
    }

    static func entriesStayInsideBundle(_ listing: String) -> Bool {
        let entries = listing.split(whereSeparator: \.isNewline).map(String.init)
        return !entries.isEmpty && entries.allSatisfy { entry in
            let components = entry.split(separator: "/", omittingEmptySubsequences: true)
            return components.first == Substring(bundleName) && !components.contains("..")
        }
    }

    /// The shape LOFT needs to run, the right identity, the promised version and a valid code signature.
    private func validateBundle(of staged: StagedUpdate) async throws(UpdateFailure) {
        let bundle = staged.appBundle
        guard Self.isRealDirectory(bundle), Self.symlinksStayInside(bundle) else { throw .bundleInvalid }
        for executable in Self.requiredExecutables {
            let path = bundle.appending(path: executable).plainPath
            guard Self.isRegularFile(path), FileManager.default.isExecutableFile(atPath: path) else { throw .bundleInvalid }
        }
        let infoPlist = bundle.appending(path: "Contents/Info.plist")
        guard Self.isRegularFile(infoPlist.plainPath),
              let data = try? Data(contentsOf: infoPlist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == Self.bundleIdentifier,
              let shortVersion = (info["CFBundleShortVersionString"] as? String).flatMap(SemanticVersion.init),
              shortVersion == staged.manifest.semanticVersion else {
            throw .bundleInvalid
        }
        let signature = await runner.run(
            CommandInvocation(executable: URL(filePath: "/usr/bin/codesign"), arguments: ["--verify", "--deep", "--strict", bundle.plainPath]),
            timeout: Self.toolTimeout
        )
        guard signature.exitCode == 0, !signature.timedOut else { throw .bundleInvalid }
    }

    /// Every symbolic link in the bundle must resolve inside it, through any chain of links, so an archive
    /// cannot plant a link that later reads or writes outside `LOFT.app`. Absolute targets are refused outright.
    static func symlinksStayInside(_ bundle: URL) -> Bool {
        let root = bundle.standardizedFileURL.plainPath
        guard let walker = FileManager.default.enumerator(atPath: root) else { return false }
        while let relative = walker.nextObject() as? String {
            let path = (root as NSString).appendingPathComponent(relative)
            var info = stat()
            guard lstat(path, &info) == 0 else { return false }
            guard info.st_mode & S_IFMT == S_IFLNK else { continue }
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path),
                  !target.hasPrefix("/"),
                  resolvesInside(root: root, linkDirectory: (path as NSString).deletingLastPathComponent, target: target) else {
                return false
            }
        }
        return true
    }

    /// Follows the link one component at a time, splicing in the target of every nested link it meets,
    /// and fails as soon as the path would step above the bundle or the chain grows too long.
    private static func resolvesInside(root: String, linkDirectory: String, target: String) -> Bool {
        let rootComponents = (root as NSString).pathComponents
        var components = (linkDirectory as NSString).pathComponents
        var pending = (target as NSString).pathComponents
        var hops = 0
        guard components.starts(with: rootComponents) else { return false }
        while !pending.isEmpty {
            let component = pending.removeFirst()
            if component == "." || component == "/" || component.isEmpty { continue }
            if component == ".." {
                guard components.count > rootComponents.count else { return false }
                components.removeLast()
                continue
            }
            components.append(component)
            let current = NSString.path(withComponents: components)
            var info = stat()
            guard lstat(current, &info) == 0, info.st_mode & S_IFMT == S_IFLNK else { continue }
            hops += 1
            guard hops <= 32,
                  let nested = try? FileManager.default.destinationOfSymbolicLink(atPath: current),
                  !nested.hasPrefix("/") else { return false }
            components.removeLast()
            pending = (nested as NSString).pathComponents + pending
        }
        return components.starts(with: rootComponents)
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.plainPath, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }
}
