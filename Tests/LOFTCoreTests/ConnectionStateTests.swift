import Foundation
import Testing
@testable import LOFTCore

@Suite("Model values")
struct ModelTests {
    @Test func onlyMountedStatesCountAsConnected() {
        #expect(ConnectionState.connected(.smb).isConnected)
        #expect(ConnectionState.connected(.webDAV).isConnected)
        #expect(ConnectionState.uploading.isConnected)
        #expect(!ConnectionState.disconnected.isConnected)
        #expect(!ConnectionState.connecting.isConnected)
        #expect(!ConnectionState.needsAttention(.rcloneMissing).isConnected)
    }

    @Test func connectedStateMatchesRoute() {
        #expect(MountProtocol.smb.connectedState == .connected(.smb))
        #expect(MountProtocol.webDAV.connectedState == .connected(.webDAV))
    }

    @Test(arguments: [
        ("home", true),
        ("nas-01", true),
        ("abcdefghijklmnop", true),
        ("abcdefghijklmnopq", false),
        ("", false),
        ("Home", false),
        ("has space", false),
        ("../escape", false),
    ])
    func profileIDsAreShortSlugs(rawValue: String, isValid: Bool) {
        #expect((ProfileID(rawValue: rawValue) != nil) == isValid)
    }

    @Test func profileRejectsInvalidIDWhenDecoding() throws {
        let valid = try JSONEncoder().encode(Fixture.profile())
        #expect(try JSONDecoder().decode(NASProfile.self, from: valid) == Fixture.profile())

        let invalid = String(decoding: valid, as: UTF8.self)
            .replacingOccurrences(of: "home-nas", with: "Not A Slug")
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(NASProfile.self, from: Data(invalid.utf8))
        }
    }

    @Test func configuredRoutesFollowWebDAVPresence() {
        #expect(Fixture.profile().configuredRoutes.map(\.id) == [.smb, .webDAV])
        #expect(Fixture.profile(withWebDAV: false).configuredRoutes.map(\.id) == [.smb])
    }

    @Test(arguments: [
        (ModePreference.automatic, RouteID.smb, true),
        (.automatic, .webDAV, true),
        (.smbOnly, .smb, true),
        (.smbOnly, .webDAV, false),
        (.webDAVOnly, .smb, false),
        (.webDAVOnly, .webDAV, true),
    ])
    func modeAllowsRoutes(mode: ModePreference, route: RouteID, allowed: Bool) {
        #expect(mode.allows(route) == allowed)
    }

    @Test func userActionReasonsAreNotResolvedByNetworkChanges() {
        #expect(AttentionReason.rcloneMissing.awaitsUserAction)
        #expect(AttentionReason.authenticationRejected(.smb).awaitsUserAction)
        #expect(AttentionReason.mountPointNotEmpty(entryCount: 1).awaitsUserAction)
        #expect(!AttentionReason.unsentChangesAwaitingOrigin(.smb, pendingFiles: 1).awaitsUserAction)
        #expect(!AttentionReason.unmountRefusedBusy(.openFiles).awaitsUserAction)
        #expect(!AttentionReason.retriesExhausted(lastFailure: .unreachable).awaitsUserAction)
    }
}
