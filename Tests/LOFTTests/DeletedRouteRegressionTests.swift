import Darwin
import Foundation
import Security
import LOFTCore
import LOFTPlatform
import Testing
@testable import LOFT

/// A disk with SMB and WebDAV routes whose WebDAV route is deleted and saved must never get it back:
/// not in the editor, not in the disk list, not in the stored profile and not in `rclone.conf`.
enum DeletedRouteFixture {
    static let account = PreviewFixtures.owner.id
    static let smb = RouteConfig(id: .smb, endpoint: .smb(SMBEndpoint(host: "nas.local", shareRoot: "")), accountID: account)
    static let webDAV = RouteConfig(
        id: .webDAV,
        endpoint: .webDAV(WebDAVEndpoint(url: URL(string: "https://nas.example.com:5006/")!, vendor: "other")),
        accountID: account
    )
    static let both = NASProfile(id: ProfileID(rawValue: "studio")!, displayName: "Studio", routes: [smb, webDAV], modePreference: .automatic)
    static let smbOnly = NASProfile(id: both.id, displayName: "Studio", routes: [smb], modePreference: .automatic)

    static func disk(_ profile: NASProfile) -> DiskPresentation {
        DiskPresentation(profile: profile, snapshot: Snapshot(configuredRoutes: profile.configuredRoutes))
    }
}

@MainActor
struct DiskEditorTests {
    typealias Fixture = DeletedRouteFixture

    @Test func deletedRouteIsGoneFromTheDraftAndTheSavedProfile() throws {
        var editor = DiskEditor(selection: Fixture.both.id, disks: [Fixture.disk(Fixture.both)])
        #expect(editor.draft.routes.map(\.id) == [.smb, .webDAV])

        editor.draft.removeRoute(.webDAV)
        let saved = try editor.draft.makeProfile(otherDisks: [], knownAccounts: [Fixture.account])

        #expect(saved.routes == [Fixture.smb])
        #expect(DiskDraft(saved).routes.map(\.id) == [.smb])
    }

    /// The bug: after saving, the editor re-read the disk list captured when Save was pressed,
    /// which still held the WebDAV route, and put it back into the draft.
    @Test func aSaveAdoptsTheStoredProfileEvenWhileTheListIsStale() {
        let staleList = [Fixture.disk(Fixture.both)]
        var editor = DiskEditor(selection: Fixture.both.id, disks: staleList)
        editor.draft.removeRoute(.webDAV)

        editor.didSave(Fixture.smbOnly)
        editor.disksChanged(staleList)
        editor.select(Fixture.both.id, in: staleList)

        #expect(editor.selection == Fixture.both.id)
        #expect(editor.draft == DiskDraft(Fixture.smbOnly))
        #expect(editor.draft.routes.map(\.id) == [.smb])
    }

    @Test func aNewDiskIsSelectedOnceSaved() {
        var editor = DiskEditor(selection: nil, disks: [])
        editor.draft.addRoute(.smb, accountID: Fixture.account)

        editor.didSave(Fixture.smbOnly)

        #expect(editor.selection == Fixture.smbOnly.id)
        #expect(editor.draft == DiskDraft(Fixture.smbOnly))
    }

    @Test func unsavedEditsSurviveListUpdatesAndReselectingTheSameDisk() {
        let disks = [Fixture.disk(Fixture.both)]
        var editor = DiskEditor(selection: Fixture.both.id, disks: disks)
        editor.draft.removeRoute(.webDAV)

        editor.disksChanged(disks + [Fixture.disk(PreviewFixtures.archive)])
        editor.select(Fixture.both.id, in: disks)

        #expect(editor.draft.routes.map(\.id) == [.smb])
    }

    @Test func pickingAnotherDiskLoadsItAndARemovedDiskFallsBackToTheFirst() {
        let archive = Fixture.disk(PreviewFixtures.archive)
        var editor = DiskEditor(selection: Fixture.both.id, disks: [archive, Fixture.disk(Fixture.both)])

        editor.select(archive.id, in: [archive, Fixture.disk(Fixture.both)])
        #expect(editor.draft == DiskDraft(PreviewFixtures.archive))

        editor.select(Fixture.both.id, in: [archive, Fixture.disk(Fixture.both)])
        editor.disksChanged([archive])
        #expect(editor.selection == archive.id)

        editor.disksChanged([])
        #expect(editor.selection == nil)
        #expect(editor.draft == DiskDraft())
    }

    @Test func removedRoutesAreTheStoredOnesTheSaveDropped() {
        #expect(LOFTViewModel.removedRoutes(from: Fixture.both, keeping: Fixture.smbOnly) == [.webDAV])
        #expect(LOFTViewModel.removedRoutes(from: Fixture.smbOnly, keeping: Fixture.both).isEmpty)
        #expect(LOFTViewModel.removedRoutes(from: nil, keeping: Fixture.both).isEmpty)
    }
}

/// Drives the real view model, profile store and vendored rclone against a throwaway home.
/// No NAS is contacted: both routes point at a closed local port, so nothing ever mounts.
@MainActor
@Suite(.enabled(if: VendoredRcloneBinary.url != nil, "vendor/rclone/rclone is not fetched"))
final class LOFTViewModelSaveTests {
    let home: URL
    let composition: AppComposition

    init() throws {
        home = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: "loft-v-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let helper = home.appending(path: "config-secret.sh")
        try Data("#!/bin/sh\n[ \"$1\" = config-secret ] || exit 64\necho test-only-config-secret\n".utf8).write(to: helper)
        chmod(helper.path(percentEncoded: false), 0o700)

        let credentials = KeychainCredentialStore(keychain: TestKeychain())
        let locator = RcloneLocator(candidates: [try #require(VendoredRcloneBinary.url)])
        composition = TestComposition.make(
            home: home,
            credentials: credentials,
            rcloneLocator: locator,
            secretHelper: helper,
            routeProber: RouteTester(rcloneLocator: locator)
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: home)
    }

    /// An absolute suite path keeps these defaults inside the throwaway home, out of `~/Library/Preferences`.
    private func makeModel() throws -> LOFTViewModel {
        let suite = home.appending(path: "defaults").path(percentEncoded: false)
        return LOFTViewModel(composition: composition, defaults: try #require(UserDefaults(suiteName: suite)))
    }

    private func remoteNames(of profile: NASProfile) async throws -> [String] {
        try await #require(composition.makeConfigWriter(for: profile)).remoteNames()
    }

    @Test func deletedWebDAVRouteNeverComesBack() async throws {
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
        let smb = draft.routes[0].id
        let webDAV = draft.routes[1].id
        let both = try #require(await model.saveDisk(draft))
        #expect(both.routes.map(\.id) == [smb, webDAV])
        #expect(try await remoteNames(of: both) == [smb.remoteName, webDAV.remoteName].sorted())

        var editor = DiskEditor(selection: both.id, disks: model.disks)
        let listWhenSavePressed = model.disks
        editor.draft.removeRoute(webDAV)
        let saved = try #require(await model.saveDisk(editor.draft))
        editor.didSave(saved)
        editor.disksChanged(listWhenSavePressed)

        #expect(saved.routes.map(\.id) == [smb])
        #expect(editor.draft.routes.map(\.id) == [smb])
        #expect(model.disks.map { $0.profile.routes.map(\.id) } == [[smb]])
        #expect(composition.store.loadAllProfiles().map { $0.routes.map(\.id) } == [[smb]])
        #expect(try await remoteNames(of: saved) == [smb.remoteName])
        #expect(DiskEditor(selection: saved.id, disks: model.disks).draft.routes.map(\.id) == [smb])
        await model.prepareForTermination()

        let relaunched = try makeModel()
        relaunched.launch()
        #expect(relaunched.disks.map { $0.profile.routes.map(\.id) } == [[smb]])
        #expect(DiskEditor(selection: saved.id, disks: relaunched.disks).draft.routes.map(\.id) == [smb])
        await relaunched.prepareForTermination()
    }

    private func savedAccount(in model: LOFTViewModel) async throws -> AccountID {
        var account = AccountDraft()
        account.username = "owner"
        return try #require(await model.saveAccount(account, password: Array("test-only".utf8)))
    }

    private func closedPortDraft(_ name: String, account: AccountID) -> DiskDraft {
        var draft = DiskDraft()
        draft.volumeName = name
        draft.addRoute(.smb, accountID: account)
        draft.routes[0].address = "127.0.0.1:1"
        return draft
    }

    private func intent(of id: ProfileID, in model: LOFTViewModel) async throws -> Intent {
        for _ in 0..<50 {
            if let disk = model.disks.first(where: { $0.id == id }), disk.snapshot.state != .connecting { return disk.snapshot.intent }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try #require(model.disks.first { $0.id == id }).snapshot.intent
    }

    @Test func aNewDiskSavedWithKeepConnectedOffStaysDisconnectedAcrossRelaunch() async throws {
        let model = try makeModel()
        var draft = closedPortDraft("Studio", account: try await savedAccount(in: model))
        draft.keepConnected = false
        let saved = try #require(await model.saveDisk(draft))

        #expect(!model.autoConnect(for: saved.id))
        #expect(model.disks.first { $0.id == saved.id }?.keepConnected == false)
        #expect(try await intent(of: saved.id, in: model) != .stayConnected)
        #expect(model.disks.first { $0.id == saved.id }?.snapshot.isMounted == false)
        #expect(model.setupState.feedback?.text.hasPrefix("Saved “Studio” (disconnected).") == true)
        #expect(!DiskEditor(selection: saved.id, disks: model.disks).draft.keepConnected)
        await model.prepareForTermination()

        let relaunched = try makeModel()
        relaunched.launch()
        #expect(!relaunched.autoConnect(for: saved.id))
        #expect(relaunched.disks.first { $0.id == saved.id }?.keepConnected == false)
        #expect(!DiskEditor(selection: saved.id, disks: relaunched.disks).draft.keepConnected)
        await relaunched.prepareForTermination()
    }

    @Test func savingADisconnectedDiskNeverReconnectsIt() async throws {
        let model = try makeModel()
        let saved = try #require(await model.saveDisk(closedPortDraft("Studio", account: try await savedAccount(in: model))))
        #expect(model.autoConnect(for: saved.id))
        #expect(model.disks.first { $0.id == saved.id }?.keepConnected == true)

        var editor = DiskEditor(selection: saved.id, disks: model.disks)
        #expect(editor.draft.keepConnected)
        editor.draft.keepConnected = false
        let disconnected = try #require(await model.saveDisk(editor.draft))
        #expect(!model.autoConnect(for: disconnected.id))
        #expect(try await intent(of: saved.id, in: model) != .stayConnected)

        var reopened = DiskEditor(selection: saved.id, disks: model.disks)
        #expect(!reopened.draft.keepConnected)
        reopened.draft.folder = "projects"
        let resaved = try #require(await model.saveDisk(reopened.draft))
        #expect(resaved.folder == "projects")
        #expect(!model.autoConnect(for: saved.id))
        #expect(try await intent(of: saved.id, in: model) != .stayConnected)
        await model.prepareForTermination()

        let relaunched = try makeModel()
        relaunched.launch()
        #expect(!relaunched.autoConnect(for: saved.id))
        await relaunched.prepareForTermination()
    }

    @Test func connectAndDisconnectAreRememberedForTheEditor() async throws {
        let model = try makeModel()
        var draft = closedPortDraft("Studio", account: try await savedAccount(in: model))
        draft.keepConnected = false
        let saved = try #require(await model.saveDisk(draft))
        _ = try await intent(of: saved.id, in: model)

        model.performPrimaryAction(for: saved.id)
        #expect(model.autoConnect(for: saved.id))
        #expect(DiskEditor(selection: saved.id, disks: model.disks).draft.keepConnected)
        await model.prepareForTermination()
    }
}

enum VendoredRcloneBinary {
    static let url: URL? = {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let binary = root.appending(path: "vendor/rclone/rclone")
        return FileManager.default.isExecutableFile(atPath: binary.path(percentEncoded: false)) ? binary : nil
    }()
}

/// Keeps test secrets in memory so the real keychain is never touched.
final class TestKeychain: KeychainAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var seals: [String: String] = [:]
    private var reads: [String: Int] = [:]
    private var failingAdds = 0

    func add(service: String, account: String, secret: Data, seal: String?) throws(KeychainError) {
        lock.lock()
        defer { lock.unlock() }
        if failingAdds > 0 {
            failingAdds -= 1
            throw .unexpectedStatus(errSecIO)
        }
        guard items["\(service)/\(account)"] == nil else { throw .unexpectedStatus(errSecDuplicateItem) }
        items["\(service)/\(account)"] = secret
        seals["\(service)/\(account)"] = seal
    }

    func copy(service: String, account: String) throws(KeychainError) -> Data {
        lock.lock()
        defer { lock.unlock() }
        reads[service, default: 0] += 1
        guard let secret = items["\(service)/\(account)"] else { throw .itemNotFound }
        return secret
    }

    func exists(service: String, account: String) -> Bool {
        lock.withLock { items["\(service)/\(account)"] != nil }
    }

    func delete(service: String, account: String) throws(KeychainError) {
        lock.withLock {
            items["\(service)/\(account)"] = nil
            seals["\(service)/\(account)"] = nil
        }
    }

    func seal(service: String, account: String) -> String? {
        lock.withLock { seals["\(service)/\(account)"] }
    }

    /// Stands in for an item written by another build.
    func plant(service: String, account: String, secret: Data, seal: String?) {
        lock.withLock {
            items["\(service)/\(account)"] = secret
            seals["\(service)/\(account)"] = seal
        }
    }

    func failNextAdds(_ count: Int) {
        lock.withLock { failingAdds = count }
    }

    func copies(service: String) -> Int {
        lock.withLock { reads[service, default: 0] }
    }
}
