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
            secretHelper: temporary.child("helper"),
            temporaryRoot: temporary.url
        )
        var login = NASLogin(username: "loft-test", password: Array("SECRET".utf8))
        #expect(await tester.test(Sample.webDAVRoute, folder: "", secretOwner: Sample.profileID, login: &login) == .unreachable)
        #expect(login.password.isEmpty)
    }

    @Test func configFailuresMapToWhatTheUserCanActOn() {
        #expect(RouteTester.result(for: .encryptionFailed(EncryptionFailure(rcloneExitCode: 1))) == .rejected(.configUnlockFailed))
        #expect(RouteTester.result(for: .encryptionMarkerMissing) == .rejected(.configUnlockFailed))
        #expect(RouteTester.result(for: .controlDaemonUnavailable) == .unreachable)
        #expect(RouteTester.result(for: .remoteRejected) == .unreachable)
    }
}

/// Tests unsaved routes against the vendored rclone's own `serve webdav` and `serve ftp` on 127.0.0.1. A shell
/// script stands in for LOFT's `config-secret` helper, and the real keychain is never touched.
@Suite(.enabled(if: VendoredRclone.url != nil, "vendor/rclone/rclone is not fetched"), .serialized)
struct RouteTesterTests {
    static let username = "loft-test"
    static let password = #"route "test" \SECRET-41d2"#
    static let savedConfig = Data("# existing encrypted config placeholder\nRCLONE_ENCRYPT_V0:\nAAAA\n".utf8)

    private struct Fixture {
        let temporary: TemporaryDirectory
        let rclone: URL
        let helper: URL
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

        init(helperSucceeds: Bool = true, server: Server = .webDAV) throws {
            self.server = server
            temporary = try TemporaryDirectory()
            rclone = try #require(VendoredRclone.url)
            helper = temporary.child("helper.sh")
            served = temporary.child("served")
            scratch = temporary.child("rt")
            savedHome = temporary.child("home")
            for folder in [served.appending(path: "home/photos"), scratch] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let body = helperSucceeds
                ? "[ \"$1\" = config-secret ] && [ \"$2\" = \(Sample.profileID.rawValue) ] || exit 64\necho test-only-route-secret\n"
                : "exit 69\n"
            try Data("#!/bin/sh\n\(body)".utf8).write(to: helper)
            chmod(helper.path(percentEncoded: false), 0o700)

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
            RouteTester(rcloneLocator: RcloneLocator(candidates: [rclone]), secretHelper: helper, temporaryRoot: scratch)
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
            let result = await tester.test(route, folder: folder, secretOwner: Sample.profileID, login: &login)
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

    @Test func aMissingConfigSecretIsAnUnlockFailureNotAWrongPassword() async throws {
        let fixture = try Fixture(helperSucceeds: false)
        let server = try fixture.startServer()
        defer { server.terminate(); server.waitUntilExit() }
        let (result, login) = await fixture.test(password: Self.password, folder: "")
        #expect(result == .rejected(.configUnlockFailed))
        #expect(login.password.isEmpty)
        #expect(fixture.scratchEntries.isEmpty)
        #expect(try Data(contentsOf: fixture.savedPaths.rcloneConfig) == Self.savedConfig)
    }
}
