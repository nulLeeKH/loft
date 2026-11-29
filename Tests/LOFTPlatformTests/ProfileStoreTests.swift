import Darwin
import Foundation
import LOFTCore
import Testing
@testable import LOFTPlatform

@Suite struct ProfileStoreTests {
    @Test func profileRoundTripsThroughOwnerOnlyJSON() throws {
        let temporary = try TemporaryDirectory()
        let store = ProfileStore(paths: LOFTPaths(home: temporary.url))
        let profile = Sample.profile()

        try store.save(profile)

        let file = store.paths.profile(profile.id).profileFile.path(percentEncoded: false)
        #expect(try store.loadProfile(profile.id) == profile)
        #expect(permissions(of: file) == 0o600)
    }

    @Test func layoutDirectoriesArePrivate() throws {
        let temporary = try TemporaryDirectory()
        let store = ProfileStore(paths: LOFTPaths(home: temporary.url))

        let routes: [RouteID] = [.smb, .webDAV, RouteID(rawValue: "webdav-2a9f")!]
        let profilePaths = try store.prepareLayout(for: Sample.profileID, routes: routes)

        let expectedPrivate = [store.paths.applicationSupport, store.paths.profilesDirectory, store.paths.logsRoot]
            + profilePaths.privateDirectories(for: routes)
        for directory in expectedPrivate {
            #expect(permissions(of: directory.path(percentEncoded: false)) == 0o700, "\(directory.lastPathComponent)")
        }
        #expect(profilePaths.cacheDirectory(for: .smb) != profilePaths.cacheDirectory(for: .webDAV))
        #expect(profilePaths.cacheDirectory(for: .smb).lastPathComponent == "smb")
        #expect(profilePaths.cacheDirectory(for: .webDAV).lastPathComponent == "webdav")
    }

    @Test func aSymbolicLinkInPlaceOfAPrivateFolderIsRefusedAndItsTargetUntouched() throws {
        let temporary = try TemporaryDirectory()
        let store = ProfileStore(paths: LOFTPaths(home: temporary.url))
        let target = temporary.child("elsewhere")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        chmod(target.path(percentEncoded: false), 0o755)
        try FileManager.default.createDirectory(at: store.paths.applicationSupport.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: store.paths.applicationSupport, withDestinationURL: target)

        #expect(throws: ProfileStoreError.self) {
            try store.prepareLayout(for: Sample.profileID)
        }
        #expect(permissions(of: target.path(percentEncoded: false)) == 0o755)
    }

    @Test func savedProfileHoldsNoSecretFields() throws {
        let temporary = try TemporaryDirectory()
        let store = ProfileStore(paths: LOFTPaths(home: temporary.url))
        try store.save(Sample.profile())

        let json = try String(contentsOf: store.paths.profile(Sample.profileID).profileFile, encoding: .utf8).lowercased()

        #expect(!json.contains("pass"))
        #expect(!json.contains("secret"))
    }

    @Test func missingProfileIsReported() throws {
        let temporary = try TemporaryDirectory()
        let store = ProfileStore(paths: LOFTPaths(home: temporary.url))

        #expect(throws: ProfileStoreError.profileNotFound(Sample.profileID)) {
            try store.loadProfile(Sample.profileID)
        }
    }

    @Test func allProfilesLoadSortedAndSkipStrayFolders() throws {
        let temporary = try TemporaryDirectory()
        let store = ProfileStore(paths: LOFTPaths(home: temporary.url))
        let officeRoute = RouteConfig(
            id: .smb, endpoint: .smb(SMBEndpoint(host: "office.local", shareRoot: "data")), accountID: Sample.account
        )
        let second = NASProfile(
            id: ProfileID(rawValue: "a-office")!, displayName: "Office", routes: [officeRoute],
            modePreference: .pinned(.smb)
        )
        try store.save(Sample.profile())
        try store.save(second)
        try FileManager.default.createDirectory(at: store.paths.profilesDirectory.appending(path: "Not A Slug"), withIntermediateDirectories: false)

        #expect(store.loadAllProfiles().map(\.displayName) == ["Home NAS", "Office"])
    }

    @Test func stateRoundTripsAndDefaultsWhenMissing() throws {
        let temporary = try TemporaryDirectory()
        let store = ProfileStore(paths: LOFTPaths(home: temporary.url))
        #expect(store.loadState(for: Sample.profileID) == ProfileState())

        try store.saveState(ProfileState(lastGoodRoute: .webDAV), for: Sample.profileID)

        #expect(store.loadState(for: Sample.profileID).lastGoodRoute == .webDAV)
    }

    @Test func removingADiskKeepsItsCacheAndConfig() throws {
        let temporary = try TemporaryDirectory()
        let store = ProfileStore(paths: LOFTPaths(home: temporary.url))
        let profile = Sample.profile()
        try store.save(profile)
        try store.saveState(ProfileState(lastGoodRoute: .smb), for: profile.id)
        let profilePaths = store.paths.profile(profile.id)
        let cachedFile = profilePaths.cacheDirectory(for: .smb).appending(path: "unsent.txt")
        try Data("draft".utf8).write(to: cachedFile)
        try Data("RCLONE_ENCRYPT_V0:".utf8).write(to: profilePaths.rcloneConfig)

        try store.removeProfile(profile.id)

        #expect(store.loadAllProfiles().isEmpty)
        #expect(FileManager.default.fileExists(atPath: cachedFile.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: profilePaths.rcloneConfig.path(percentEncoded: false)))
        #expect(store.loadState(for: profile.id) == ProfileState())
    }

    @Test func legacyProfileFilesKeepTheirRoutesCachesAndRemotes() throws {
        let temporary = try TemporaryDirectory()
        let store = ProfileStore(paths: LOFTPaths(home: temporary.url))
        let legacy = """
            {"displayName":"Home NAS","expectedRoots":["photos"],"id":"home-nas","modePreference":"webDAVOnly",
             "smb":{"host":"nas.local","shareRoot":"home"},
             "webDAV":{"url":"https://nas.example.org/dav","vendor":"other"}}
            """
        try store.prepareLayout(for: Sample.profileID)
        try Data(legacy.utf8).write(to: store.paths.profile(Sample.profileID).profileFile)
        try Data(#"{"lastGoodRoute":"webDAV"}"#.utf8).write(to: store.paths.profile(Sample.profileID).stateFile)

        let profile = try store.loadProfile(Sample.profileID)

        #expect(profile.routes.map(\.id) == [.smb, .webDAV])
        #expect(profile.routes.map(\.mountProtocol) == [.smb, .webDAV])
        #expect(profile.modePreference == .pinned(.webDAV))
        #expect(profile.routes.map(\.id.remoteName) == ["loft_smb", "loft_webdav"])
        #expect(profile.folder.isEmpty)
        #expect(store.paths.profile(profile.id).cacheDirectory(for: .webDAV).lastPathComponent == "webdav")
        #expect(store.loadState(for: profile.id).lastGoodRoute == .webDAV)
    }

    @Test func routeListProfilesWithoutAFolderStillLoad() throws {
        let temporary = try TemporaryDirectory()
        let store = ProfileStore(paths: LOFTPaths(home: temporary.url))
        let saved = """
            {"displayName":"Home NAS","expectedRoots":["photos","docs"],"id":"home-nas","modePreference":{"automatic":{}},
             "routes":[{"id":"smb-0a1b2c","accountID":"account-owner",
                        "endpoint":{"smb":{"_0":{"host":"nas.local","shareRoot":"home"}}}}]}
            """
        try store.prepareLayout(for: Sample.profileID)
        try Data(saved.utf8).write(to: store.paths.profile(Sample.profileID).profileFile)

        let profile = try store.loadProfile(Sample.profileID)

        #expect(profile.folder.isEmpty)
        #expect(profile.routes.count == 1)
        #expect(RcloneCommandBuilder.remotePath(for: profile.routes[0], profile: profile) == "loft_smb-0a1b2c:home")
    }

    @Test func theDiskFolderRoundTrips() throws {
        let temporary = try TemporaryDirectory()
        let store = ProfileStore(paths: LOFTPaths(home: temporary.url))
        try store.save(Sample.profile(folder: "home/photos"))

        #expect(try store.loadProfile(Sample.profileID).folder == "home/photos")
        let json = try String(contentsOf: store.paths.profile(Sample.profileID).profileFile, encoding: .utf8)
        #expect(json.contains(#""folder":"home\/photos""#) || json.contains(#""folder" : "home\/photos""#) || json.contains("home/photos"))
        #expect(!json.contains("expectedRoots"))
    }

    @Test func accountVaultStoresLabelsAndUsernamesOnly() throws {
        let temporary = try TemporaryDirectory()
        let accounts = AccountStore(paths: LOFTPaths(home: temporary.url))
        let owner = StoredAccount(id: Sample.account, label: "Owner", username: "owner")
        let family = StoredAccount(id: AccountID(rawValue: "account-family")!, label: "Family", username: "family")

        try accounts.upsert(owner)
        try accounts.upsert(family)
        try accounts.upsert(StoredAccount(id: owner.id, label: "Renamed", username: "owner"))
        try accounts.remove(family.id)

        #expect(accounts.loadAll() == [StoredAccount(id: owner.id, label: "Renamed", username: "owner")])
        #expect(permissions(of: accounts.paths.accountsFile.path(percentEncoded: false)) == 0o600)
        let json = try String(contentsOf: accounts.paths.accountsFile, encoding: .utf8).lowercased()
        #expect(!json.contains("pass"))
    }

    @Test func settingsRoundTripAndClampHandEditedValues() throws {
        let temporary = try TemporaryDirectory()
        let settings = AppSettingsStore(paths: LOFTPaths(home: temporary.url))
        #expect(settings.load() == AppSettings())

        let custom = AppSettings(timing: TimingPolicy(retryMaxDelaySeconds: 120, maxRetryAttempts: 9))
        try settings.save(custom)
        #expect(settings.load() == custom)

        try Data(#"{"timing":{"networkDebounceSeconds":0,"maxRetryAttempts":999}}"#.utf8).write(to: settings.paths.settingsFile)
        let clamped = settings.load().timing
        #expect(clamped.networkDebounceSeconds == 1)
        #expect(clamped.maxRetryAttempts == 20)
    }

    @Test func settingsFromBeforeEventDrivenHoppingStillLoad() throws {
        let temporary = try TemporaryDirectory()
        let settings = AppSettingsStore(paths: LOFTPaths(home: temporary.url))
        try settings.save(AppSettings())
        let saved = #"{"timing":{"retryMaxDelaySeconds":120,"promotionCheckIntervalSeconds":90},"updateMode":"off"}"#
        try Data(saved.utf8).write(to: settings.paths.settingsFile)
        let loaded = settings.load()
        #expect(loaded.timing == TimingPolicy(retryMaxDelaySeconds: 120))
        #expect(loaded.updateMode == .off)
    }

    @Test func mountPointLivesUnderHomeMounts() throws {
        let paths = LOFTPaths(home: URL(filePath: "/Users/someone"))
        let mountPoint = try paths.mountPoint(for: Sample.profile(displayName: "  Home NAS "))

        #expect(mountPoint.path(percentEncoded: false).hasPrefix("/Users/someone/Mounts/Home NAS"))
    }

    @Test(arguments: ["", "   ", "a/b", "nas:1", ".hidden"])
    func unsafeDisplayNamesAreRejected(name: String) {
        #expect(throws: LOFTPathError.invalidDisplayName) {
            try LOFTPaths.mountDirectoryName(for: name)
        }
    }

    @Test func socketPathLengthIsBounded() {
        let shortHome = LOFTPaths(home: URL(filePath: "/Users/someone"))
        let longHome = LOFTPaths(home: URL(filePath: "/Users/" + String(repeating: "x", count: 60)))

        #expect((try? shortHome.profile(Sample.profileID).validatedSocketPath()) != nil)
        #expect(throws: LOFTPathError.self) {
            try longHome.profile(Sample.profileID).validatedSocketPath()
        }
    }
}
