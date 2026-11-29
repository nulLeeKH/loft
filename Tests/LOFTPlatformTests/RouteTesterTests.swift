import Darwin
import Foundation
import LOFTCore
import Testing
@testable import LOFTPlatform

@Suite struct RouteTesterWithoutRcloneTests {
    @Test func withoutRcloneTheRouteIsUnreachableAndTheLoginStillWiped() async throws {
        let temporary = try TemporaryDirectory()
        let tester = RouteTester(
            rcloneLocator: RcloneLocator(candidates: [temporary.child("missing-rclone")]),
            temporaryRoot: temporary.url
        )
        var login = NASLogin(username: "loft-test", password: Array("SECRET".utf8))
        #expect(await tester.test(Sample.webDAVRoute, folder: "", profileID: Sample.profileID, login: &login) == .unreachable)
        #expect(login.password.isEmpty)
    }

    @Test func configFailuresMapToWhatTheUserCanActOn() {
        #expect(RouteTester.result(for: .encryptionFailed(EncryptionFailure(rcloneExitCode: 1))) == .rejected(.configUnlockFailed))
        #expect(RouteTester.result(for: .encryptionMarkerMissing) == .rejected(.configUnlockFailed))
        #expect(RouteTester.result(for: .configLocked) == .rejected(.configUnlockFailed))
        #expect(RouteTester.result(for: .controlDaemonUnavailable) == .unreachable)
        #expect(RouteTester.result(for: .remoteRejected) == .unreachable)
    }

    /// What rclone would see while the throwaway config is being encrypted.
    private final class PassphraseWitness: @unchecked Sendable {
        let lock = NSLock()
        var passwordCommand: String?
        var passphrase: Data?
        var permissions: Int?
        var workspace: String?
    }

    private static func fakeRclone(in temporary: TemporaryDirectory) throws -> URL {
        let rclone = temporary.child("rclone")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: rclone)
        chmod(rclone.path(percentEncoded: false), 0o700)
        return rclone
    }

    @Test func theThrowawayConfigIsLockedWithAOneTimePassphraseNotTheKeychain() async throws {
        let temporary = try TemporaryDirectory()
        let scratch = temporary.child("rt")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let witness = PassphraseWitness()
        let runner = ScriptedCommandRunner(replies: [{ invocation in
            guard invocation.arguments.contains("encryption"),
                  let flag = invocation.arguments.firstIndex(of: "--password-command") else { return nil }
            let command = invocation.arguments[flag + 1]
            let file = String(command.split(separator: " ").last ?? "")
            let attributes = try? FileManager.default.attributesOfItem(atPath: file)
            witness.lock.withLock {
                witness.passwordCommand = command
                witness.passphrase = FileManager.default.contents(atPath: file)
                witness.permissions = (attributes?[.posixPermissions] as? NSNumber)?.intValue
                witness.workspace = URL(filePath: file).deletingLastPathComponent().path(percentEncoded: false)
            }
            return CommandResult(exitCode: 0)
        }])
        let generated = Data("one-time-test-passphrase".utf8)
        let tester = RouteTester(
            rcloneLocator: RcloneLocator(candidates: [try Self.fakeRclone(in: temporary)]),
            runner: runner,
            temporaryRoot: scratch,
            makePassphrase: { generated }
        )
        var login = NASLogin(username: "loft-test", password: Array("SECRET".utf8))

        let result = await tester.test(Sample.webDAVRoute, folder: "", profileID: Sample.profileID, login: &login)

        #expect(result == .rejected(.configUnlockFailed))
        #expect(login.password.isEmpty)
        let command = try #require(witness.lock.withLock { witness.passwordCommand })
        #expect(command.hasPrefix("\"/bin/cat\" "))
        #expect(!command.contains(ConfigSecretCommand.helperVerb))
        #expect(witness.lock.withLock { witness.passphrase } == generated)
        #expect(witness.lock.withLock { witness.permissions } == 0o600)
        let workspace = try #require(witness.lock.withLock { witness.workspace })
        #expect(workspace.hasPrefix(scratch.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: workspace))
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path(percentEncoded: false)).isEmpty)
        #expect(!runner.invocations.flatMap(\.arguments).contains(ConfigSecretCommand.helperVerb))
        #expect(!runner.invocations.contains { $0.environment.values.contains { $0.contains("one-time-test-passphrase") } })
    }

    @Test func eachTestGetsAFreshPassphrase() async throws {
        let temporary = try TemporaryDirectory()
        let scratch = temporary.child("rt")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let seen = PassphraseWitness()
        var collected: [Data] = []
        let runner = ScriptedCommandRunner(replies: [{ invocation in
            guard let flag = invocation.arguments.firstIndex(of: "--password-command") else { return nil }
            let file = String(invocation.arguments[flag + 1].split(separator: " ").last ?? "")
            seen.lock.withLock { seen.passphrase = FileManager.default.contents(atPath: file) }
            return CommandResult(exitCode: 0)
        }])
        let tester = RouteTester(rcloneLocator: RcloneLocator(candidates: [try Self.fakeRclone(in: temporary)]), runner: runner, temporaryRoot: scratch)
        for _ in 0..<2 {
            var login = NASLogin(username: "loft-test", password: Array("SECRET".utf8))
            _ = await tester.test(Sample.webDAVRoute, folder: "", profileID: Sample.profileID, login: &login)
            collected.append(try #require(seen.lock.withLock { seen.passphrase }))
        }
        #expect(collected[0] != collected[1])
        #expect(collected.allSatisfy { $0.count >= 64 })
    }

    @Test func aPassphraseThatCannotBeMadeLeavesNothingBehind() async throws {
        struct NoRandomness: Error {}
        let temporary = try TemporaryDirectory()
        let scratch = temporary.child("rt")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let runner = ScriptedCommandRunner()
        let tester = RouteTester(
            rcloneLocator: RcloneLocator(candidates: [try Self.fakeRclone(in: temporary)]),
            runner: runner,
            temporaryRoot: scratch,
            makePassphrase: { throw NoRandomness() }
        )
        var login = NASLogin(username: "loft-test", password: Array("SECRET".utf8))
        #expect(await tester.test(Sample.webDAVRoute, folder: "", profileID: Sample.profileID, login: &login) == .unreachable)
        #expect(login.password.isEmpty)
        #expect(runner.invocations.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.path(percentEncoded: false)).isEmpty)
    }

    @Test func shreddingZeroesThenRemovesTheFile() throws {
        let temporary = try TemporaryDirectory()
        let file = temporary.child("passphrase")
        try Data("secret".utf8).write(to: file)
        RouteTester.shred(file)
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }
}

/// Tests unsaved routes against the vendored rclone's own `serve webdav` and `serve ftp` on 127.0.0.1.
/// No `config-secret` helper exists at all: the throwaway config never needs the keychain.
@Suite(.enabled(if: VendoredRclone.url != nil, "vendor/rclone/rclone is not fetched"), .serialized)
struct RouteTesterTests {
    static let username = "loft-test"
    static let password = #"route "test" \SECRET-41d2"#
    static let savedConfig = Data("# existing encrypted config placeholder\nRCLONE_ENCRYPT_V0:\nAAAA\n".utf8)

    private struct Fixture {
        let temporary: TemporaryDirectory
        let rclone: URL
        let served: URL
        let scratch: URL
        let savedHome: URL
        let route: RouteConfig
        let port: Int

        enum Server {
            case webDAV
            case ftp(FTPSecurity)
        }

        let server: Server

        init(server: Server = .webDAV) throws {
            self.server = server
            temporary = try TemporaryDirectory()
            rclone = try #require(VendoredRclone.url)
            served = temporary.child("served")
            scratch = temporary.child("rt")
            savedHome = temporary.child("home")
            for folder in [served.appending(path: "home/photos"), scratch] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            port = try LocalWebDAVEndToEndTests.freeLoopbackPort()
            route = switch server {
            case .webDAV:
                RouteConfig(
                    id: RouteID(rawValue: "webdav-rt0001")!,
                    endpoint: .webDAV(WebDAVEndpoint(url: URL(string: "http://127.0.0.1:\(port)/")!, vendor: "other")),
                    accountID: Sample.account
                )
            case .ftp(let security):
                RouteConfig(
                    id: RouteID(rawValue: "ftp-rt0001")!,
                    endpoint: .ftp(FTPEndpoint(host: "127.0.0.1", port: port, security: security)),
                    accountID: Sample.account
                )
            }

            let saved = LOFTPaths(home: savedHome).profile(Sample.profileID)
            try FileManager.default.createDirectory(at: saved.runDirectory, withIntermediateDirectories: true)
            try Self.write(RouteTesterTests.savedConfig, to: saved.rcloneConfig)
        }

        static func write(_ data: Data, to file: URL) throws {
            try data.write(to: file)
            chmod(file.path(percentEncoded: false), 0o600)
        }

        var savedPaths: ProfilePaths { LOFTPaths(home: savedHome).profile(Sample.profileID) }

        var tester: RouteTester {
            RouteTester(rcloneLocator: RcloneLocator(candidates: [rclone]), temporaryRoot: scratch)
        }

        var scratchEntries: [String] {
            (try? FileManager.default.contentsOfDirectory(atPath: scratch.path(percentEncoded: false))) ?? []
        }

        func startServer() throws -> Process {
            let server = Process()
            server.executableURL = rclone
            let kind = if case .ftp = self.server { "ftp" } else { "webdav" }
            server.arguments = [
                "serve", kind, served.path(percentEncoded: false),
                "--addr", "127.0.0.1:\(port)",
                "--user", RouteTesterTests.username, "--pass", RouteTesterTests.password,
                "--config", "", "--log-level", "ERROR",
            ]
            server.standardOutput = FileHandle.nullDevice
            server.standardError = FileHandle.nullDevice
            server.environment = ["HOME": temporary.path, "PATH": "/usr/bin:/bin"]
            try server.run()
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline, !Self.isListening(port) { usleep(100_000) }
            return server
        }

        static func isListening(_ port: Int) -> Bool {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(descriptor) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = UInt16(port).bigEndian
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        }

        func test(password: String, folder: String) async -> (ProbeResult, NASLogin) {
            var login = NASLogin(username: RouteTesterTests.username, password: Array(password.utf8))
            let result = await tester.test(route, folder: folder, profileID: Sample.profileID, login: &login)
            return (result, login)
        }
    }

    @Test func classifiesTheServersAnswersAndLeavesNothingBehind() async throws {
        let fixture = try Fixture()
        let server = try fixture.startServer()
        defer { server.terminate(); server.waitUntilExit() }
        let configBefore = try FileManager.default.attributesOfItem(atPath: fixture.savedPaths.rcloneConfig.path(percentEncoded: false))

        let cases: [(password: String, folder: String, expected: ProbeResult)] = [
            (Self.password, "", .ok),
            (Self.password, "home", .ok),
            (Self.password, "nohome", .rejected(.expectedRootUnavailable(path: "nohome"))),
            ("not-the-password", "home", .rejected(.authentication)),
        ]
        for testCase in cases {
            let (result, login) = await fixture.test(password: testCase.password, folder: testCase.folder)
            #expect(result == testCase.expected, "folder '\(testCase.folder)'")
            #expect(login.password.isEmpty)
            #expect(fixture.scratchEntries.isEmpty)
        }

        let saved = fixture.savedPaths
        #expect(try Data(contentsOf: saved.rcloneConfig) == Self.savedConfig)
        let configAfter = try FileManager.default.attributesOfItem(atPath: saved.rcloneConfig.path(percentEncoded: false))
        #expect(configAfter[.modificationDate] as? Date == configBefore[.modificationDate] as? Date)
        #expect(try FileManager.default.contentsOfDirectory(atPath: saved.runDirectory.path(percentEncoded: false)).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: saved.directory.path(percentEncoded: false)).sorted() == ["rclone.conf", "run"])
    }

    @Test func plainFTPRoutesAreTestedLikeAnyOther() async throws {
        let fixture = try Fixture(server: .ftp(.plain))
        let server = try fixture.startServer()
        defer { server.terminate(); server.waitUntilExit() }

        let cases: [(password: String, folder: String, expected: ProbeResult)] = [
            (Self.password, "", .ok),
            (Self.password, "home", .ok),
            (Self.password, "nohome", .rejected(.expectedRootUnavailable(path: "nohome"))),
            ("not-the-password", "home", .rejected(.authentication)),
        ]
        for testCase in cases {
            let (result, login) = await fixture.test(password: testCase.password, folder: testCase.folder)
            #expect(result == testCase.expected, "folder '\(testCase.folder)'")
            #expect(login.password.isEmpty)
            #expect(fixture.scratchEntries.isEmpty)
        }
        #expect(try Data(contentsOf: fixture.savedPaths.rcloneConfig) == Self.savedConfig)
    }

    @Test(arguments: [FTPSecurity.explicitTLS, .implicitTLS])
    func ftpsAgainstAPlainServerSaysTLSIsMissing(security: FTPSecurity) async throws {
        let fixture = try Fixture(server: .ftp(security))
        let server = try fixture.startServer()
        defer { server.terminate(); server.waitUntilExit() }
        let (result, login) = await fixture.test(password: Self.password, folder: "home")
        #expect(result == .rejected(.endpoint(.tlsNotSpoken)))
        #expect(login.password.isEmpty)
    }

    @Test func aClosedFTPPortIsUnreachable() async throws {
        let fixture = try Fixture(server: .ftp(.explicitTLS))
        let (result, login) = await fixture.test(password: Self.password, folder: "")
        #expect(result == .unreachable)
        #expect(login.password.isEmpty)
    }

    @Test func anUnreachableServerIsReportedAsSuch() async throws {
        let fixture = try Fixture()
        let (result, login) = await fixture.test(password: Self.password, folder: "")
        #expect(result == .unreachable)
        #expect(login.password.isEmpty)
        #expect(fixture.scratchEntries.isEmpty)
    }
}
