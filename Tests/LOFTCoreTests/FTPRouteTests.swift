import Foundation
import Testing
@testable import LOFTCore

@Suite("FTP routes")
struct FTPRouteTests {
    static let explicitRoute = RouteConfig(
        id: RouteID(rawValue: "ftp-0a1b2c")!,
        endpoint: .ftp(FTPEndpoint(host: "nas.example.com")),
        accountID: Fixture.account
    )

    @Test func securityModesHaveTheirStandardPorts() {
        #expect(FTPSecurity.allCases == [.explicitTLS, .implicitTLS, .plain])
        #expect(FTPSecurity.explicitTLS.defaultPort == 21)
        #expect(FTPSecurity.implicitTLS.defaultPort == 990)
        #expect(FTPSecurity.plain.defaultPort == 21)
        #expect(FTPEndpoint(host: "nas").security == .explicitTLS)
        #expect(FTPEndpoint(host: "nas", security: .implicitTLS).effectivePort == 990)
        #expect(FTPEndpoint(host: "nas", port: 2121, security: .implicitTLS).effectivePort == 2121)
        #expect(!FTPSecurity.plain.usesTLS && FTPSecurity.explicitTLS.usesTLS && FTPSecurity.implicitTLS.usesTLS)
    }

    @Test func ftpRouteSpeaksFTPAndSharesTheAccountPool() {
        #expect(Self.explicitRoute.mountProtocol == .ftp)
        #expect(Self.explicitRoute.ftpSecurity == .explicitTLS)
        #expect(Fixture.smbRoute.ftpSecurity == nil)
        let profile = Fixture.profile(routes: [Fixture.smbRoute, Self.explicitRoute])
        #expect(profile.uses(Fixture.account))
        #expect(profile.folder == "Documents")
    }

    @Test(arguments: FTPSecurity.allCases)
    func profileWithFTPRoundTrips(security: FTPSecurity) throws {
        let route = RouteConfig(id: RouteID(rawValue: "ftp-9")!, endpoint: .ftp(FTPEndpoint(host: "h", port: 2121, security: security)), accountID: Fixture.account)
        let profile = Fixture.profile(routes: [Fixture.smbRoute, Fixture.webDAVRoute, route])
        let decoded = try JSONDecoder().decode(NASProfile.self, from: JSONEncoder().encode(profile))
        #expect(decoded == profile)
        #expect(decoded.routes.map(\.mountProtocol) == [.smb, .webDAV, .ftp])
    }

    @Test func profilesSavedWithOnlySMBAndWebDAVStillDecode() throws {
        let saved = try JSONEncoder().encode(Fixture.profile())
        let decoded = try JSONDecoder().decode(NASProfile.self, from: saved)
        #expect(decoded.routes == [Fixture.smbRoute, Fixture.webDAVRoute])
    }

    @Test func anFTPEndpointWithoutASecurityFieldIsExplicitTLS() throws {
        let decoded = try JSONDecoder().decode(FTPEndpoint.self, from: Data(#"{"host":"nas"}"#.utf8))
        #expect(decoded == FTPEndpoint(host: "nas", security: .explicitTLS))
    }

    @Test func generatedFTPRouteIDsAreSlugs() {
        let id = RouteID.generate(for: .ftp)
        #expect(id.rawValue.hasPrefix("ftp-"))
        #expect(id.rawValue.count <= RouteID.maximumLength)
    }

    @Test func connectedStateIsProtocolNeutral() {
        #expect(MountProtocol.ftp.connectedState == .connected(.ftp))
        #expect(ConnectionState.connected(.ftp).isConnected)
        #expect(ConnectionState.connected(.ftp).connectedProtocol == .ftp)
        #expect(ConnectionState.uploading.connectedProtocol == nil)
        let snapshot = Snapshot(configuredRoutes: [Self.explicitRoute.route])
        #expect(snapshot.connectedState(of: Self.explicitRoute.id) == .connected(.ftp))
    }

    @Test func anFTPDiskConnectsAndDrainsBackToFTP() {
        var connecting = Snapshot.connecting(.evaluatingHealth)
        connecting.configuredRoutes = [Self.explicitRoute.route]
        let (mounted, _) = run(
            connecting,
            .healthEvaluated(HealthReport(verdict: .healthy)),
            .probeFinished(Self.explicitRoute.id, .ok),
            .mountFinished(Self.explicitRoute.id, .mounted)
        )
        #expect(mounted.state == .connected(.ftp))

        let (uploading, _) = transition(mounted, event: .transferActivityChanged(TransferActivity(uploadsInProgress: 1)))
        #expect(uploading.state == .uploading)
        let (idle, _) = run(uploading, .transferActivityChanged(.idle), .transferActivityChanged(.idle))
        #expect(idle.state == .connected(.ftp))
    }

    @Test(arguments: [
        ("nas.example.com", FTPSecurity.explicitTLS, "nas.example.com", Int?.none, FTPSecurity.explicitTLS, ""),
        ("nas.example.com:21", .explicitTLS, "nas.example.com", nil, .explicitTLS, ""),
        ("nas.example.com:2121", .plain, "nas.example.com", 2121, .plain, ""),
        ("nas.example.com:990", .implicitTLS, "nas.example.com", nil, .implicitTLS, ""),
        ("ftps://nas.example.com/home/", .explicitTLS, "nas.example.com", nil, .implicitTLS, "home"),
        ("ftp://user@nas.example.com:2121/a/b", .implicitTLS, "nas.example.com", 2121, .explicitTLS, "a/b"),
        ("ftp://nas.example.com", .plain, "nas.example.com", nil, .plain, ""),
        ("[fd00::2]:2121", .explicitTLS, "fd00::2", 2121, .explicitTLS, ""),
    ])
    func addressesParseIntoHostPortAndMode(
        text: String, picked: FTPSecurity, host: String, port: Int?, security: FTPSecurity, folder: String
    ) {
        let address = FTPAddress(security: picked, address: text)
        #expect(address.host == host)
        #expect(address.port == port)
        #expect(address.security == security)
        #expect(address.folder == folder)
    }

    @Test func addressTextRoundTripsThroughTheEndpoint() throws {
        let address = FTPAddress(security: .plain, address: "nas.example.com:2121")
        let endpoint = try #require(address.endpoint)
        #expect(endpoint == FTPEndpoint(host: "nas.example.com", port: 2121, security: .plain))
        #expect(FTPAddress(endpoint).addressText == "nas.example.com:2121")
        #expect(FTPAddress(FTPEndpoint(host: "fd00::2", port: 2121)).addressText == "[fd00::2]:2121")
        #expect(FTPAddress(address: "").endpoint == nil)
        #expect(FTPAddress(address: "bad host").endpoint == nil)
    }
}
