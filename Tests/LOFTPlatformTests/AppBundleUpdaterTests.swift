import Darwin
import Foundation
import LOFTCore
import Testing
@testable import LOFTPlatform

/// Builds fake `LOFT.app` archives with the system tar and installs them inside a temporary folder.
/// No real app is replaced or relaunched, and nothing is downloaded.
@Suite struct AppBundleUpdaterTests {
    static let busyDisk = ProfileID(rawValue: "home-nas")!

    private struct Fixture {
        let temporary: TemporaryDirectory
        let installedApp: URL
        let stagingRoot: URL
        let relauncher = RecordingRelauncher()

        init() throws {
            temporary = try TemporaryDirectory()
            let applications = temporary.child("Applications")
            stagingRoot = temporary.child("staging")
            try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
            installedApp = applications.appending(path: "LOFT.app", directoryHint: .isDirectory)
            try Self.makeBundle(at: installedApp, version: "0.1.1", marker: "old")
        }

        static func makeBundle(
            at bundle: URL,
            version: String,
            marker: String,
            identifier: String = AppBundleUpdater.bundleIdentifier,
            includeRclone: Bool = true
        ) throws {
            let contents = bundle.appending(path: "Contents", directoryHint: .isDirectory)
            for folder in ["MacOS", "Helpers"] {
                try FileManager.default.createDirectory(at: contents.appending(path: folder), withIntermediateDirectories: true)
            }
            var executables = ["MacOS/LOFT"]
            if includeRclone { executables.append("Helpers/rclone") }
            for executable in executables {
                let file = contents.appending(path: executable)
                try Data("#!/bin/sh\necho \(marker)\n".utf8).write(to: file)
                chmod(file.path(percentEncoded: false), 0o755)
            }
            let info: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": version, "CFBundleExecutable": "LOFT"]
            let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try plist.write(to: contents.appending(path: "Info.plist"))
        }

        func archive(
            version: String = "0.2.0",
            marker: String = "new",
            identifier: String = AppBundleUpdater.bundleIdentifier,
            includeRclone: Bool = true,
            extraTopLevelFile: Bool = false,
            symlinks: [(path: String, target: String)] = []
        ) throws -> Data {
            let source = temporary.child("source-\(UUID().uuidString.prefix(6))")
            try Self.makeBundle(at: source.appending(path: "LOFT.app"), version: version, marker: marker, identifier: identifier, includeRclone: includeRclone)
            for link in symlinks {
                let location = source.appending(path: "LOFT.app").appending(path: link.path)
                try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(atPath: location.path(percentEncoded: false), withDestinationPath: link.target)
            }
            var entries = ["LOFT.app"]
            if extraTopLevelFile {
                try Data("x".utf8).write(to: source.appending(path: "stray.txt"))
                entries.append("stray.txt")
            }
            let output = temporary.child("archive-\(UUID().uuidString.prefix(6)).tar.gz")
            let tar = Process()
            tar.executableURL = URL(filePath: "/usr/bin/tar")
            tar.arguments = ["-czf", output.path(percentEncoded: false), "-C", source.path(percentEncoded: false)] + entries
            tar.environment = ["COPYFILE_DISABLE": "1", "PATH": "/usr/bin:/bin"]
            try tar.run()
            tar.waitUntilExit()
            try #require(tar.terminationStatus == 0)
            return try Data(contentsOf: output)
        }

        func updater(serving archive: Data) -> (AppBundleUpdater, FixtureUpdateTransport) {
            let transport = FixtureUpdateTransport(bodies: [UpdateSample.archiveURL: archive])
            let updater = AppBundleUpdater(
                installedApp: installedApp,
                verifier: UpdateVerifier(),
                transport: transport,
                runner: SignatureCheckPassingRunner(),
                relauncher: relauncher,
                stagingRoot: stagingRoot
            )
            return (updater, transport)
        }

        var stagingEntries: [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path(percentEncoded: false))) ?? []
        }

        var installedMarker: String {
            (try? String(contentsOf: installedApp.appending(path: "Contents/MacOS/LOFT"), encoding: .utf8)) ?? ""
        }

        var applicationsEntries: [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: installedApp.deletingLastPathComponent().path(percentEncoded: false))) ?? []
        }
    }

    @Test func stagesAVerifiedBundleInAPrivateFolderWithoutTouchingTheInstalledApp() async throws {
        let fixture = try Fixture()
        let archive = try fixture.archive()
        let (updater, transport) = fixture.updater(serving: archive)

        let staged = try await updater.stageUpdate(manifest: UpdateSample.manifest(archive: archive))

        #expect(transport.requests == [UpdateSample.archiveURL])
        #expect(permissions(of: staged.directory.path(percentEncoded: false)) == 0o700)
        #expect(fixture.stagingEntries == [staged.directory.lastPathComponent])
        #expect(FileManager.default.isExecutableFile(atPath: staged.appBundle.appending(path: "Contents/Helpers/rclone").path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: staged.directory.appending(path: "update.tar.gz").path(percentEncoded: false)))
        #expect(fixture.installedMarker.contains("old"))
        #expect(fixture.relauncher.relaunched.isEmpty)
    }

    @Test func refusesToDownloadFromAnUntrustedHost() async throws {
        let fixture = try Fixture()
        let archive = try fixture.archive()
        let (updater, transport) = fixture.updater(serving: archive)
        let manifest = UpdateSample.manifest(archive: archive, archiveURL: URL(string: "https://example.com/LOFT-0.2.0.tar.gz")!)
        await #expect(throws: UpdateFailure.untrustedDownloadHost) {
            try await updater.stageUpdate(manifest: manifest)
        }
        #expect(transport.requests.isEmpty)
        #expect(fixture.stagingEntries.isEmpty)
    }

    @Test func discardsATamperedDownload() async throws {
        let fixture = try Fixture()
        let genuine = try fixture.archive()
        let (updater, _) = fixture.updater(serving: try fixture.archive(marker: "tampered"))
        await #expect(throws: UpdateFailure.checksumMismatch) {
            try await updater.stageUpdate(manifest: UpdateSample.manifest(archive: genuine))
        }
        #expect(fixture.stagingEntries.isEmpty)
    }

    @Test(arguments: [
        [(path: "Contents/Resources/escape", target: "../../../outside")],
        [(path: "Contents/Resources/absolute", target: "/etc")],
        [(path: "Contents/Resources/hop", target: "../MacOS/jump"), (path: "Contents/MacOS/jump", target: "../../..")],
        [(path: "Contents/Resources/loop-a", target: "loop-b"), (path: "Contents/Resources/loop-b", target: "loop-a")],
    ])
    func rejectsSymlinksThatLeaveTheBundle(links: [(path: String, target: String)]) async throws {
        let fixture = try Fixture()
        let archive = try fixture.archive(symlinks: links)
        let (updater, _) = fixture.updater(serving: archive)
        await #expect(throws: UpdateFailure.bundleInvalid) {
            try await updater.stageUpdate(manifest: UpdateSample.manifest(archive: archive))
        }
        #expect(fixture.stagingEntries.isEmpty)
        #expect(fixture.installedMarker.contains("old"))
    }

    @Test func acceptsSymlinksThatStayInsideTheBundle() async throws {
        let fixture = try Fixture()
        let archive = try fixture.archive(symlinks: [
            (path: "Contents/Frameworks/Kit.framework/Versions/Current", target: "A"),
            (path: "Contents/Frameworks/Kit.framework/Kit", target: "Versions/Current/Kit"),
            (path: "Contents/Resources/helper", target: "../Helpers/rclone"),
        ])
        let (updater, _) = fixture.updater(serving: archive)
        let staged = try await updater.stageUpdate(manifest: UpdateSample.manifest(archive: archive))
        #expect(AppBundleUpdater.symlinksStayInside(staged.appBundle))
        updater.discard(staged)
    }

    @Test func aWritableBundleCanBeUpdatedInPlace() throws {
        let fixture = try Fixture()
        #expect(AppBundleUpdater.canInstallInPlace(at: fixture.installedApp))
    }

    @Test func aBundleInAFolderItCannotWriteToCannotBeUpdatedInPlace() throws {
        let fixture = try Fixture()
        let applications = fixture.installedApp.deletingLastPathComponent().path(percentEncoded: false)
        chmod(applications, 0o555)
        defer { chmod(applications, 0o755) }
        #expect(!AppBundleUpdater.canInstallInPlace(at: fixture.installedApp))
    }

    @Test func aBundleOnAReadOnlyVolumeCannotBeUpdatedInPlace() throws {
        let systemApp = URL(filePath: "/System/Applications/Calculator.app", directoryHint: .isDirectory)
        try #require(FileManager.default.fileExists(atPath: systemApp.path(percentEncoded: false)))
        #expect(!AppBundleUpdater.canInstallInPlace(at: systemApp))
    }

    @Test func somethingThatIsNotAnAppBundleCannotBeUpdatedInPlace() throws {
        let fixture = try Fixture()
        #expect(!AppBundleUpdater.canInstallInPlace(at: fixture.installedApp.deletingLastPathComponent()))
        #expect(!AppBundleUpdater.canInstallInPlace(at: fixture.temporary.child("Missing.app")))
    }

    @Test func rejectsBundlesThatAreNotWhatTheManifestPromised() async throws {
        let fixture = try Fixture()
        let defects = [
            try fixture.archive(version: "0.3.0"),
            try fixture.archive(identifier: "com.example.other"),
            try fixture.archive(includeRclone: false),
            try fixture.archive(extraTopLevelFile: true),
            Data("not a tarball".utf8),
        ]
        for archive in defects {
            let (updater, _) = fixture.updater(serving: archive)
            await #expect(throws: UpdateFailure.bundleInvalid) {
                try await updater.stageUpdate(manifest: UpdateSample.manifest(archive: archive))
            }
        }
        #expect(fixture.stagingEntries.isEmpty)
        #expect(fixture.installedMarker.contains("old"))
    }

    @Test func aBusyDiskStopsTheInstallAndKeepsTheStagedBundleForLater() async throws {
        let fixture = try Fixture()
        let archive = try fixture.archive()
        let (updater, _) = fixture.updater(serving: archive)
        let staged = try await updater.stageUpdate(manifest: UpdateSample.manifest(archive: archive))

        await #expect(throws: UpdateFailure.busyDisks([Self.busyDisk])) {
            try await updater.installStagedUpdate(staged) { [Self.busyDisk] }
        }

        #expect(fixture.installedMarker.contains("old"))
        #expect(FileManager.default.fileExists(atPath: staged.appBundle.path(percentEncoded: false)))
        #expect(fixture.applicationsEntries == ["LOFT.app"])
        #expect(fixture.relauncher.relaunched.isEmpty)
    }

    @Test func swapsTheBundleAtomicallyOnceEveryDiskIsIdle() async throws {
        let fixture = try Fixture()
        let archive = try fixture.archive()
        let (updater, _) = fixture.updater(serving: archive)
        let staged = try await updater.stageUpdate(manifest: UpdateSample.manifest(archive: archive))
        let disconnects = Counter()

        await #expect(throws: UpdateFailure.busyDisks([Self.busyDisk])) {
            try await updater.installStagedUpdate(staged) { disconnects.increment(); return [Self.busyDisk] }
        }
        try await updater.installStagedUpdate(staged) { disconnects.increment(); return [] }

        #expect(disconnects.value == 2)
        #expect(fixture.installedMarker.contains("new"))
        #expect(fixture.applicationsEntries == ["LOFT.app"])
        #expect(!FileManager.default.fileExists(atPath: staged.directory.path(percentEncoded: false)))
        #expect(fixture.relauncher.relaunched == [fixture.installedApp])
    }

    @Test func aStagedBundleThatWentMissingIsNotInstalled() async throws {
        let fixture = try Fixture()
        let archive = try fixture.archive()
        let (updater, _) = fixture.updater(serving: archive)
        let staged = try await updater.stageUpdate(manifest: UpdateSample.manifest(archive: archive))
        updater.discard(staged)
        let disconnects = Counter()

        await #expect(throws: UpdateFailure.bundleInvalid) {
            try await updater.installStagedUpdate(staged) { disconnects.increment(); return [] }
        }
        #expect(disconnects.value == 0)
        #expect(fixture.installedMarker.contains("old"))
    }

    @Test func archiveEntriesMustStayInsideTheBundle() {
        #expect(AppBundleUpdater.entriesStayInsideBundle("LOFT.app/\nLOFT.app/Contents/\nLOFT.app/Contents/Info.plist\n"))
        #expect(!AppBundleUpdater.entriesStayInsideBundle(""))
        #expect(!AppBundleUpdater.entriesStayInsideBundle("LOFT.app/\nOther.app/x\n"))
        #expect(!AppBundleUpdater.entriesStayInsideBundle("LOFT.app/../../etc/passwd\n"))
        #expect(!AppBundleUpdater.entriesStayInsideBundle("LOFT.application/x\n"))
    }
}

/// Runs the real system tar but answers `codesign --verify` itself: the fake bundles are unsigned.
struct SignatureCheckPassingRunner: CommandRunning {
    func run(_ invocation: CommandInvocation, timeout: Duration) async -> CommandResult {
        if invocation.executable.lastPathComponent == "codesign" { return CommandResult(exitCode: 0) }
        return await ProcessCommandRunner().run(invocation, timeout: timeout)
    }
}

final class RecordingRelauncher: AppRelaunching, @unchecked Sendable {
    private let lock = NSLock()
    private var apps: [URL] = []

    var relaunched: [URL] { lock.withLock { apps } }

    func scheduleRelaunch(of app: URL) throws(UpdateFailure) {
        lock.withLock { apps.append(app) }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    func increment() {
        lock.withLock { count += 1 }
    }
}
