import Darwin
import Foundation
import LOFTCore
import LOFTPlatform
import Testing
@testable import LOFT

/// A disk whose encrypted config can no longer be unlocked, as after an update whose new ad-hoc
/// signature lost keychain access to the old secret, is rebuilt from its profile and the account pool
/// instead of leaving every save stuck on "Couldn't unlock config". The helper script answers with
/// whatever `unlock-secret` holds, so changing that file stands in for losing the old secret.
@Suite(.enabled(if: VendoredRcloneBinary.url != nil, "vendor/rclone/rclone is not fetched"), .serialized)
@MainActor
final class ConfigRecoveryTests {
    let home: URL
    let secretFile: URL
    let keychain = TestKeychain()
    let composition: AppComposition

    init() throws {
        home = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: "loft-cr-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        secretFile = home.appending(path: "unlock-secret")
        try Data("first-test-only-secret\n".utf8).write(to: secretFile)
        let helper = home.appending(path: "config-secret.sh")
        let script = "#!/bin/sh\n[ \"$1\" = config-secret ] || exit 64\n/bin/cat \"\(secretFile.path(percentEncoded: false))\"\n"
        try Data(script.utf8).write(to: helper)
        chmod(helper.path(percentEncoded: false), 0o700)

        let locator = RcloneLocator(candidates: [try #require(VendoredRcloneBinary.url)])
        composition = TestComposition.make(
            home: home,
            credentials: KeychainCredentialStore(keychain: keychain, resealer: KeychainResealer(build: "test-build")),
            rcloneLocator: locator,
            secretHelper: helper,
            routeProber: RouteTester(rcloneLocator: locator)
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: home)
    }

    private func makeModel() throws -> LOFTViewModel {
        let suite = home.appending(path: "defaults").path(percentEncoded: false)
        return LOFTViewModel(composition: composition, defaults: try #require(UserDefaults(suiteName: suite)))
    }

    private func remoteNames(of profile: NASProfile) async throws -> [String] {
        try await #require(composition.makeConfigWriter(for: profile)).remoteNames()
    }

    @Test func aLockedConfigIsRebuiltWithEveryRouteOnTheNextSave() async throws {
        let model = try makeModel()
        var account = AccountDraft()
        account.username = "owner"
        let accountID = try #require(await model.saveAccount(account, password: Array("test-only".utf8)))

        var draft = DiskDraft()
        draft.volumeName = "Studio"
        draft.addRoute(.smb, accountID: accountID)
        draft.addRoute(.webDAV, accountID: accountID)
        draft.routes[0].address = "127.0.0.1:1"
        draft.routes[1].scheme = .http
        draft.routes[1].address = "127.0.0.1:1"
        let saved = try #require(await model.saveDisk(draft))
        let expectedRemotes = saved.routes.map(\.id.remoteName).sorted()
        #expect(try await remoteNames(of: saved) == expectedRemotes)
        let secretBefore = try keychain.copy(service: ConfigSecret.keychainService, account: saved.id.rawValue)

        try Data("second-test-only-secret\n".utf8).write(to: secretFile)
        var editor = DiskEditor(selection: saved.id, disks: model.disks)
        editor.draft.routes[0].address = "127.0.0.1:2"
        let resaved = try #require(await model.saveDisk(editor.draft))

        #expect(model.setupState.feedback?.text.contains("couldn’t save connection details") != true)
        #expect(try await remoteNames(of: resaved) == expectedRemotes)
        #expect(try keychain.copy(service: ConfigSecret.keychainService, account: saved.id.rawValue) != secretBefore)
        #expect(keychain.seal(service: ConfigSecret.keychainService, account: saved.id.rawValue) == BuildSeal.current)
        await model.prepareForTermination()
    }

    @Test func onlyUnlockFailuresLeadToARebuild() {
        #expect(LOFTViewModel.mayBeUnreadableConfig(.configLocked))
        #expect(!LOFTViewModel.mayBeUnreadableConfig(.controlDaemonUnavailable))
        #expect(LOFTViewModel.mayBeUnreadableConfig(.encryptionFailed(EncryptionFailure(rcloneExitCode: 0, helperExitCode: 69))))
        #expect(!LOFTViewModel.mayBeUnreadableConfig(.remoteRejected))
        #expect(!LOFTViewModel.mayBeUnreadableConfig(.controlDaemonAlreadyRunning))
        #expect(!LOFTViewModel.mayBeUnreadableConfig(.layout))
    }
}
