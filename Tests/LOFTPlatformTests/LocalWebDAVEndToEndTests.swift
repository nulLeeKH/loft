import Darwin
import Foundation
import LOFTCore
import Testing
@testable import LOFTPlatform

/// Runs the vendored rclone end to end against its own `serve webdav` on 127.0.0.1 with test-only
/// credentials: no NAS, no mount, nothing leaves this Mac. A shell script stands in for LOFT's
/// `config-secret` helper.
@Suite(.enabled(if: VendoredRclone.url != nil, "vendor/rclone/rclone is not fetched"), .serialized)
struct LocalWebDAVEndToEndTests {
    static let username = "loft-test"
    static let password = #"pa"ss \word-SECRET-7c1e"#

    @Test func configCreateObscuresEachPasswordExactlyOnce() async throws {
        let fixture = try Fixture(serverPort: 9)
        let smb = RouteConfig(id: RouteID(rawValue: "smb-e2e001")!, endpoint: .smb(SMBEndpoint(host: "127.0.0.1", port: 4450)), accountID: Sample.account)
        let profile = Sample.profile(folder: "home", routes: [fixture.webDAVRoute, smb])

        for route in profile.routes {
            var login = NASLogin(username: Self.username, password: Array(Self.password.utf8))
            try await fixture.writer.write(route, profile: profile, login: &login)
            #expect(login.password.isEmpty)
        }

        let configFile = try Data(contentsOf: fixture.writer.builder.paths.rcloneConfig)
        #expect(RcloneConfigWriter.isEncrypted(configAt: fixture.writer.builder.paths.rcloneConfig))
        #expect(configFile.range(of: Data(Self.password.utf8)) == nil)

        let dump = try fixture.configDump()
        let webDAV = try #require(dump[fixture.webDAVRoute.id.remoteName])
        #expect(webDAV["type"] == "webdav")
        #expect(webDAV["url"] == fixture.webDAVURL.absoluteString)
        #expect(webDAV["vendor"] == "other")
        #expect(webDAV["user"] == Self.username)
        let smbSection = try #require(dump[smb.id.remoteName])
        #expect(smbSection["type"] == "smb")
        #expect(smbSection["host"] == "127.0.0.1")
        #expect(smbSection["port"] == "4450")
        for section in [webDAV, smbSection] {
            let stored = try #require(section["pass"])
            #expect(stored != Self.password)
            #expect(try fixture.reveal(stored) == Self.password)
        }
    }

    @Test func probeSeesOKWrongPasswordAndMissingFolderAsTheServerReportsThem() async throws {
        let port = try Self.freeLoopbackPort()
        let fixture = try Fixture(serverPort: port)
        try FileManager.default.createDirectory(at: fixture.served.appending(path: "home/photos"), withIntermediateDirectories: true)
        let server = try fixture.startServer(password: Self.password)
        defer { server.terminate(); server.waitUntilExit() }

        let wholeServer = Sample.profile(routes: [fixture.webDAVRoute])
        var login = NASLogin(username: Self.username, password: Array(Self.password.utf8))
        try await fixture.writer.write(fixture.webDAVRoute, profile: wholeServer, login: &login)

        let engine = fixture.engine()
        let route = fixture.webDAVRoute.id
        #expect(await engine.probe(route, profile: wholeServer) == .ok)
        #expect(await engine.probe(route, profile: Sample.profile(folder: "home", routes: [fixture.webDAVRoute])) == .ok)
        #expect(await engine.probe(route, profile: Sample.profile(folder: "nohome", routes: [fixture.webDAVRoute])) == .rejected(.expectedRootUnavailable(path: "nohome")))

        var wrong = NASLogin(username: Self.username, password: Array("not-the-password".utf8))
        try await fixture.writer.write(fixture.webDAVRoute, profile: wholeServer, login: &wrong)
        #expect(await engine.probe(route, profile: wholeServer) == .rejected(.authentication))
        #expect(await engine.probe(route, profile: Sample.profile(folder: "home", routes: [fixture.webDAVRoute])) == .rejected(.authentication))
    }

    static func freeLoopbackPort() throws -> Int {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                bind(descriptor, pointer, length) == 0 && getsockname(descriptor, pointer, &length) == 0
            }
        }
        try #require(bound)
        return Int(UInt16(bigEndian: address.sin_port))
    }

    private struct Fixture {
        let temporary: TemporaryDirectory
        let rclone: URL
        let helper: URL
        let served: URL
        let webDAVURL: URL
        let webDAVRoute: RouteConfig
        let writer: RcloneConfigWriter

        init(serverPort: Int) throws {
            temporary = try TemporaryDirectory()
            rclone = try #require(VendoredRclone.url)
            helper = temporary.child("helper/config-secret.sh")
            served = temporary.child("served")
            try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: served, withIntermediateDirectories: true)
            let script = "#!/bin/sh\n[ \"$1\" = config-secret ] && [ \"$2\" = \(Sample.profileID.rawValue) ] || exit 64\necho test-only-config-secret\n"
            try Data(script.utf8).write(to: helper)
            chmod(helper.path(percentEncoded: false), 0o700)

            webDAVURL = try #require(URL(string: "http://127.0.0.1:\(serverPort)/"))
            webDAVRoute = RouteConfig(
                id: RouteID(rawValue: "webdav-e2e001")!,
                endpoint: .webDAV(WebDAVEndpoint(url: webDAVURL, vendor: "other")),
                accountID: Sample.account
            )
            let paths = LOFTPaths(home: temporary.url)
            let builder = RcloneCommandBuilder(
                rclone: rclone,
                paths: paths.profile(Sample.profileID),
                secret: ConfigSecretCommand(helperExecutable: helper, profileID: Sample.profileID),
                home: temporary.path
            )
            writer = RcloneConfigWriter(builder: builder, store: ProfileStore(paths: paths))
        }

        func engine() -> RcloneNFSMountEngine {
            RcloneNFSMountEngine(
                paths: LOFTPaths(home: temporary.url),
                rcloneLocator: RcloneLocator(candidates: [rclone]),
                secretHelper: helper
            )
        }

        func startServer(password: String) throws -> Process {
            let server = Process()
            server.executableURL = rclone
            server.arguments = [
                "serve", "webdav", served.path(percentEncoded: false),
                "--addr", "\(webDAVURL.host() ?? "127.0.0.1"):\(webDAVURL.port ?? 0)",
                "--user", LocalWebDAVEndToEndTests.username, "--pass", password,
                "--config", "", "--log-level", "ERROR",
            ]
            server.standardOutput = FileHandle.nullDevice
            server.standardError = FileHandle.nullDevice
            try server.run()
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline, !Self.isListening(webDAVURL) { usleep(100_000) }
            return server
        }

        static func isListening(_ url: URL) -> Bool {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(descriptor) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            address.sin_port = UInt16(url.port ?? 0).bigEndian
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        }

        func configDump() throws -> [String: [String: String]] {
            let output = try run([
                "config", "dump",
                "--config", writer.builder.paths.rcloneConfig.path(percentEncoded: false),
                "--password-command", writer.builder.secret.passwordCommandValue,
                "--ask-password=false",
            ])
            return try JSONDecoder().decode([String: [String: String]].self, from: output)
        }

        func reveal(_ obscured: String) throws -> String {
            String(decoding: try run(["reveal", obscured, "--config", ""]), as: UTF8.self)
                .trimmingCharacters(in: .newlines)
        }

        private func run(_ arguments: [String]) throws -> Data {
            let process = Process()
            process.executableURL = rclone
            process.arguments = arguments
            process.environment = ["HOME": temporary.path, "PATH": "/usr/bin:/bin"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
            return data
        }
    }
}
