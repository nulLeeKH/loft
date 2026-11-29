import Foundation
import LOFTCore
import Testing
@testable import LOFTPlatform

@Suite struct FTPPlatformTests {
    static func route(_ security: FTPSecurity, port: Int? = nil) -> RouteConfig {
        RouteConfig(
            id: RouteID(rawValue: "ftp-0a1b2c")!,
            endpoint: .ftp(FTPEndpoint(host: "nas.example.org", port: port, security: security)),
            accountID: Sample.account
        )
    }

    static func decodedRequest(_ route: RouteConfig) throws -> (type: String, parameters: [String: String]) {
        let body = RemoteRequestBody.make(route: route, login: NASLogin(username: "someone", password: Array("pw\"\\".utf8)))
        let decoded = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let parameters = try #require(decoded["parameters"] as? [String: String])
        let options = try #require(decoded["opt"] as? [String: Bool])
        #expect(options["obscure"] == true)
        #expect(decoded["name"] as? String == "loft_ftp-0a1b2c")
        return (try #require(decoded["type"] as? String), parameters)
    }

    @Test func explicitTLSAsksForExplicitTLSOnPort21() throws {
        let (type, parameters) = try Self.decodedRequest(Self.route(.explicitTLS))
        #expect(type == "ftp")
        #expect(parameters == ["host": "nas.example.org", "port": "21", "user": "someone", "pass": "pw\"\\", "explicit_tls": "true"])
    }

    @Test func implicitTLSAsksForTLSOnPort990() throws {
        let (_, parameters) = try Self.decodedRequest(Self.route(.implicitTLS))
        #expect(parameters["tls"] == "true")
        #expect(parameters["explicit_tls"] == nil)
        #expect(parameters["port"] == "990")
    }

    @Test func plainFTPAsksForNeitherTLSFlag() throws {
        let (_, parameters) = try Self.decodedRequest(Self.route(.plain, port: 2121))
        #expect(parameters["tls"] == nil)
        #expect(parameters["explicit_tls"] == nil)
        #expect(parameters["port"] == "2121")
    }

    @Test func ftpRemotesUseTheDiskFolder() {
        let profile = Sample.profile(folder: "home", routes: [Self.route(.explicitTLS)])
        #expect(RcloneCommandBuilder.remotePath(for: Self.route(.explicitTLS), profile: profile) == "loft_ftp-0a1b2c:home")
        #expect(MountProtocol.ftp.rcloneBackendType == "ftp")
    }

    @Test func ftpAndSMBFailFastOnAClosedPortButWebDAVDoesNot() {
        #expect(RcloneNFSMountEngine.portToCheck(Self.route(.implicitTLS).endpoint)?.port == 990)
        #expect(RcloneNFSMountEngine.portToCheck(Self.route(.plain, port: 2121).endpoint)?.host == "nas.example.org")
        #expect(RcloneNFSMountEngine.portToCheck(Sample.smbRoute.endpoint)?.port == 445)
        #expect(RcloneNFSMountEngine.portToCheck(Sample.webDAVRoute.endpoint) == nil)
    }

    static let wrongPassword = #"CRITICAL: Failed to create file system for "loft_ftp-0a1b2c:": NewFs: failed to make FTP connection to "127.0.0.1:2121": 530 "Incorrect password, not logged in""#
    static let noAuthTLS = #"CRITICAL: Failed to create file system for "loft_ftp-0a1b2c:": NewFs: failed to make FTP connection to "127.0.0.1:2121": 550 "Action not taken""#
    static let implicitOnPlain = #"CRITICAL: Failed to create file system for "loft_ftp-0a1b2c:": NewFs: failed to make FTP connection to "127.0.0.1:2121": tls: first record does not look like a TLS handshake"#

    @Test func ftpAnswersAreClassified() {
        func classify(_ stderr: String, exitCode: Int32 = 1, _ security: FTPSecurity?) -> ProbeResult {
            ProbeOutcomeClassifier.classify(CommandResult(exitCode: exitCode, standardError: stderr), folder: "home", ftpSecurity: security)
        }
        #expect(classify(Self.wrongPassword, .explicitTLS) == .rejected(.authentication))
        #expect(classify(Self.wrongPassword, .plain) == .rejected(.authentication))
        #expect(classify(Self.noAuthTLS, .explicitTLS) == .rejected(.endpoint(.tlsNotSpoken)))
        #expect(classify(Self.noAuthTLS, .plain) != .rejected(.endpoint(.tlsNotSpoken)))
        #expect(classify(Self.implicitOnPlain, .implicitTLS) == .rejected(.endpoint(.tlsNotSpoken)))
        #expect(classify("ERROR : error listing: directory not found", exitCode: 3, .plain) == .rejected(.expectedRootUnavailable(path: "home")))
        #expect(classify("dial tcp 127.0.0.1:2121: connect: connection refused", .explicitTLS) == .unreachable)
    }
}

@Suite struct NetworkFingerprintTests {
    static let cafe = LocalAddress(interface: "en0", family: .ipv4, bytes: [192, 168, 0, 23])
    static let home = LocalAddress(interface: "en0", family: .ipv4, bytes: [10, 0, 1, 40])

    static func ipv6(_ suffix: UInt8, prefix: UInt8 = 0x01) -> LocalAddress {
        LocalAddress(interface: "en0", family: .ipv6, bytes: [0x20, 0x01, 0x0d, 0xb8, 0, prefix, 0, 0, 0, 0, 0, 0, 0, 0, 0, suffix])
    }

    static func fingerprint(_ addresses: [LocalAddress], gateways: [String] = ["gw"]) -> NetworkFingerprint {
        NetworkFingerprint(isAvailable: true, interfaces: ["en0/wifi"], gateways: gateways, addresses: addresses)
    }

    @Test func aNewLocalAddressOnTheSameInterfaceIsANewNetwork() {
        #expect(Self.fingerprint([Self.cafe]).snapshot != Self.fingerprint([Self.home]).snapshot)
    }

    @Test func aNewIPv6NetworkIsANewNetwork() {
        #expect(Self.fingerprint([Self.ipv6(1)]).snapshot != Self.fingerprint([Self.ipv6(1, prefix: 2)]).snapshot)
    }

    @Test func rotatingIPv6PrivacyAddressesAreTheSameNetwork() {
        #expect(Self.fingerprint([Self.cafe, Self.ipv6(1)]).snapshot == Self.fingerprint([Self.ipv6(7), Self.ipv6(9), Self.cafe]).snapshot)
    }

    @Test func orderNeverMatters() {
        #expect(Self.fingerprint([Self.cafe, Self.home], gateways: ["a", "b"]).snapshot
            == Self.fingerprint([Self.home, Self.cafe], gateways: ["b", "a"]).snapshot)
    }

    @Test func signaturesAreStableOpaqueAndAddressFree() {
        let snapshot = Self.fingerprint([Self.cafe]).snapshot
        #expect(snapshot.isAvailable)
        #expect(snapshot == Self.fingerprint([Self.cafe]).snapshot)
        #expect(!snapshot.pathSignature.contains("192"))
        #expect(snapshot.pathSignature.allSatisfy { $0.isHexDigit })
    }

    @Test func anUnsatisfiedPathIsUnavailable() {
        #expect(NetworkFingerprint(isAvailable: false, addresses: [Self.cafe]).snapshot == .unavailable)
    }

    @Test func linkLocalAddressesAreRecognised() {
        #expect(LocalAddress(interface: "en0", family: .ipv4, bytes: [169, 254, 3, 4]).isLinkLocal)
        #expect(LocalAddress(interface: "en0", family: .ipv6, bytes: [0xfe, 0x80] + Array(repeating: 0, count: 14)).isLinkLocal)
        #expect(!Self.cafe.isLinkLocal)
        #expect(!Self.ipv6(1).isLinkLocal)
    }

    @Test func onlyRealChangesAreEmitted() {
        let filter = NetworkChangeFilter()
        let cafe = Self.fingerprint([Self.cafe]).snapshot
        let home = Self.fingerprint([Self.home]).snapshot
        #expect(filter.snapshotIfChanged(cafe) == cafe)
        #expect(filter.snapshotIfChanged(cafe) == nil)
        #expect(filter.snapshotIfChanged(home) == home)
        #expect(filter.snapshotIfChanged(.unavailable) == .unavailable)
        #expect(filter.snapshotIfChanged(.unavailable) == nil)
    }

    @Test func readingLocalAddressesNeverReturnsLoopbackOrLinkLocal() {
        let addresses = LocalAddressReader.addresses(on: ["lo0", "en0", "en1"])
        #expect(addresses.allSatisfy { $0.interface != "lo0" && !$0.isLinkLocal })
        #expect(LocalAddressReader.addresses(on: []).isEmpty)
    }
}
