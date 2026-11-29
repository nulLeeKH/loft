import Foundation
import LOFTCore
import LOFTPlatform
import Testing
@testable import LOFT

struct RouteTestBoardTests {
    static let smb = RouteID(rawValue: "smb-home")!
    static let webDAV = RouteID(rawValue: "webdav-home")!

    static func draft() -> DiskDraft {
        var draft = DiskDraft(PreviewFixtures.home)
        draft.routes[0].address = "nas.local"
        return draft
    }

    @Test func runsFromTestingToItsVerdict() throws {
        var board = RouteTestBoard()
        #expect(board.status(of: Self.smb) == nil)

        let startedTicket = board.begin(Self.smb)
        let ticket = try #require(startedTicket)
        #expect(board.status(of: Self.smb) == .testing)
        #expect(board.isTesting(Self.smb))
        #expect(board.begin(Self.smb) == nil)

        board.finish(Self.smb, ticket: ticket, with: .ok)
        #expect(board.status(of: Self.smb) == .ok)
        #expect(!board.isTesting(Self.smb))
    }

    @Test func labelsAreShortAndEnglish() {
        #expect(RouteTestStatus.testing.label == "Testing…")
        #expect(RouteTestStatus.ok.label == "✓ OK")
        #expect(RouteTestStatus.failed("Unreachable").label == "Unreachable")
    }

    @Test func aResultForAClearedRouteIsDropped() throws {
        var board = RouteTestBoard()
        let startedTicket = board.begin(Self.smb)
        let ticket = try #require(startedTicket)
        board.clear(Self.smb)
        board.finish(Self.smb, ticket: ticket, with: .ok)
        #expect(board.status(of: Self.smb) == nil)
    }

    @Test func onlyTheNewestRunMayFinish() throws {
        var board = RouteTestBoard()
        let startedStale = board.begin(Self.smb)
        let stale = try #require(startedStale)
        board.clearAll()
        let startedFresh = board.begin(Self.smb)
        let fresh = try #require(startedFresh)
        board.finish(Self.smb, ticket: stale, with: .failed("Unreachable"))
        #expect(board.status(of: Self.smb) == .testing)
        board.finish(Self.smb, ticket: fresh, with: .ok)
        #expect(board.status(of: Self.smb) == .ok)
    }

    static func boardWithBothPassed() throws -> RouteTestBoard {
        var board = RouteTestBoard()
        for route in [smb, webDAV] {
            let startedTicket = board.begin(route)
            let ticket = try #require(startedTicket)
            board.finish(route, ticket: ticket, with: .ok)
        }
        return board
    }

    @Test(arguments: ["address", "account", "scheme", "vendor"])
    func editingARouteClearsOnlyThatRoute(field: String) throws {
        var board = try Self.boardWithBothPassed()
        let before = Self.draft()
        var after = before
        switch field {
        case "address": after.routes[1].address = "other.example.com:5006"
        case "account": after.routes[1].accountID = PreviewFixtures.family.id
        case "scheme": after.routes[1].scheme = .http
        default: after.routes[1].vendor = "nextcloud"
        }
        board.draftChanged(from: before, to: after)
        #expect(board.status(of: Self.smb) == .ok)
        #expect(board.status(of: Self.webDAV) == nil)
    }

    @Test func aNewPortIsANewAddress() throws {
        var board = try Self.boardWithBothPassed()
        let before = Self.draft()
        var after = before
        after.routes[0].address = "nas.local:4450"
        board.draftChanged(from: before, to: after)
        #expect(board.status(of: Self.smb) == nil)
        #expect(board.status(of: Self.webDAV) == .ok)
    }

    @Test func changingTheFolderClearsEveryRoute() throws {
        var board = try Self.boardWithBothPassed()
        let before = Self.draft()
        var after = before
        after.folder = "media"
        board.draftChanged(from: before, to: after)
        #expect(board.statuses.isEmpty)
    }

    @Test func switchingDisksClearsEveryRoute() throws {
        var board = try Self.boardWithBothPassed()
        board.draftChanged(from: Self.draft(), to: DiskDraft(PreviewFixtures.archive))
        #expect(board.statuses.isEmpty)
        board = try Self.boardWithBothPassed()
        board.draftChanged(from: Self.draft(), to: DiskDraft())
        #expect(board.statuses.isEmpty)
    }

    @Test func removingARouteClearsIt() throws {
        var board = try Self.boardWithBothPassed()
        let before = Self.draft()
        var after = before
        after.removeRoute(Self.webDAV)
        board.draftChanged(from: before, to: after)
        #expect(board.status(of: Self.webDAV) == nil)
        #expect(board.status(of: Self.smb) == .ok)
    }

    @Test func reorderingAndRenamingKeepVerdicts() throws {
        var board = try Self.boardWithBothPassed()
        let before = Self.draft()
        var after = before
        after.moveRoute(Self.webDAV, by: -1)
        after.volumeName = "Renamed"
        board.draftChanged(from: before, to: after)
        #expect(board.status(of: Self.smb) == .ok)
        #expect(board.status(of: Self.webDAV) == .ok)
    }

    @Test func failuresUseTheSharedProbeWording() {
        #expect(StatusText.routeTest(.ok, .smb) == .ok)
        #expect(StatusText.routeTest(.unreachable, .smb) == .failed("Unreachable"))
        #expect(StatusText.routeTest(.rejected(.authentication), .webDAV) == .failed("Authentication rejected (401/403)"))
        #expect(StatusText.routeTest(.rejected(.expectedRootUnavailable(path: "media")), .smb) == .failed("Folder “media” not found"))
    }
}

/// Drives the view model's **Test** button with an in-memory keychain and a scripted prober. No rclone
/// runs, no mount is touched and the profile store is never written.
@MainActor
final class RouteTestButtonTests {
    let home: URL
    let keychain = TestKeychain()
    let prober = ScriptedProber()
    let composition: AppComposition

    init() throws {
        home = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: "loft-rt-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        composition = TestComposition.make(home: home, credentials: KeychainCredentialStore(keychain: keychain), routeProber: prober)
    }

    deinit {
        try? FileManager.default.removeItem(at: home)
    }

    private func makeModel() throws -> LOFTViewModel {
        let suite = home.appending(path: "defaults").path(percentEncoded: false)
        return LOFTViewModel(composition: composition, defaults: try #require(UserDefaults(suiteName: suite)))
    }

    private func savedAccount(in model: LOFTViewModel, password: String = "test-only") async throws -> AccountID {
        var account = AccountDraft()
        account.username = "owner"
        return try #require(await model.saveAccount(account, password: Array(password.utf8)))
    }

    private func newDiskDraft(account: AccountID?) -> DiskDraft {
        var draft = DiskDraft()
        draft.volumeName = "Studio"
        draft.folder = "/media/"
        draft.addRoute(.smb, accountID: account)
        draft.routes[0].address = "nas.local:4450"
        return draft
    }

    @Test func anUnsavedNewDiskIsProbedAsDraftedWithoutAnyConfigSecret() async throws {
        let model = try makeModel()
        let account = try await savedAccount(in: model)
        let draft = newDiskDraft(account: account)
        let route = draft.routes[0].id
        let owner = DiskDraft.profileID(for: "Studio")

        await model.testRoute(route, in: draft)

        #expect(model.setupState.routeTests.status(of: route) == .ok)
        #expect(await !composition.credentials.hasConfigSecret(for: owner))
        let call = try #require(prober.calls.first)
        #expect(call.profileID == owner)
        #expect(call.folder == "media")
        #expect(call.username == "owner")
        #expect(call.route.endpoint == .smb(SMBEndpoint(host: "nas.local", shareRoot: "", port: 4450)))
        #expect(composition.store.loadAllProfiles().isEmpty)
        #expect(model.disks.isEmpty)
    }

    @Test func anExistingSecretIsLeftUntouched() async throws {
        let model = try makeModel()
        let account = try await savedAccount(in: model)
        let owner = DiskDraft.profileID(for: "Studio")
        try await composition.credentials.createConfigSecret(for: owner)
        let before = try keychain.copy(service: ConfigSecret.keychainService, account: owner.rawValue)
        let readsBefore = keychain.copies(service: ConfigSecret.keychainService)

        let draft = newDiskDraft(account: account)
        await model.testRoute(draft.routes[0].id, in: draft)

        #expect(try keychain.copy(service: ConfigSecret.keychainService, account: owner.rawValue) == before)
        #expect(keychain.copies(service: ConfigSecret.keychainService) == readsBefore + 1)
    }

    @Test func showsTestingWhileTheProbeRuns() async throws {
        let model = try makeModel()
        let account = try await savedAccount(in: model)
        let draft = newDiskDraft(account: account)
        let route = draft.routes[0].id
        prober.hold()

        let run = Task { await model.testRoute(route, in: draft) }
        while prober.calls.isEmpty { await Task.yield() }
        #expect(model.setupState.routeTests.status(of: route) == .testing)

        await model.testRoute(route, in: draft)
        #expect(prober.calls.count == 1)

        prober.release()
        await run.value
        #expect(model.setupState.routeTests.status(of: route) == .ok)
    }

    @Test func anEditDuringTheProbeDropsItsLateVerdict() async throws {
        let model = try makeModel()
        let account = try await savedAccount(in: model)
        let draft = newDiskDraft(account: account)
        let route = draft.routes[0].id
        prober.hold()

        let run = Task { await model.testRoute(route, in: draft) }
        while prober.calls.isEmpty { await Task.yield() }
        var edited = draft
        edited.routes[0].address = "other.local"
        model.setupActions().draftChanged(draft, edited)
        prober.release()
        await run.value

        #expect(model.setupState.routeTests.status(of: route) == nil)
    }

    @Test func probeFailuresReadAsShortReasons() async throws {
        let model = try makeModel()
        let account = try await savedAccount(in: model)
        let draft = newDiskDraft(account: account)
        prober.answer(.rejected(.authentication))

        await model.testRoute(draft.routes[0].id, in: draft)

        #expect(model.setupState.routeTests.status(of: draft.routes[0].id) == .failed("Authentication rejected"))
    }

    @Test func anIncompleteRouteFailsWithoutProbing() async throws {
        let model = try makeModel()
        let account = try await savedAccount(in: model)
        var draft = newDiskDraft(account: account)
        draft.routes[0].address = ""

        await model.testRoute(draft.routes[0].id, in: draft)

        #expect(model.setupState.routeTests.status(of: draft.routes[0].id) == .failed("Route 1: enter an SMB address."))
        #expect(prober.calls.isEmpty)
    }

    @Test func aRouteWithoutAnAccountOrPasswordFailsWithoutProbing() async throws {
        let model = try makeModel()
        let draft = newDiskDraft(account: nil)
        await model.testRoute(draft.routes[0].id, in: draft)
        #expect(model.setupState.routeTests.status(of: draft.routes[0].id) == .failed("Route 1: choose an account."))

        let id = try #require(AccountID(rawValue: "account-nopass"))
        try composition.accountStore.upsert(StoredAccount(id: id, label: "nopass", username: "nopass"))
        _ = try await savedAccount(in: model)
        let withoutPassword = newDiskDraft(account: id)
        await model.testRoute(withoutPassword.routes[0].id, in: withoutPassword)
        #expect(model.setupState.routeTests.status(of: withoutPassword.routes[0].id) == .failed("“nopass” has no password."))
        #expect(prober.calls.isEmpty)
    }

    @Test func resettingClearsEveryVerdict() async throws {
        let model = try makeModel()
        let account = try await savedAccount(in: model)
        let draft = newDiskDraft(account: account)
        await model.testRoute(draft.routes[0].id, in: draft)
        model.setupActions().resetRouteTests()
        #expect(model.setupState.routeTests.statuses.isEmpty)
    }
}
