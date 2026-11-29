import Darwin
import Foundation
import LOFTCore

public enum ProfileStoreError: Error, Sendable, Equatable {
    case layout(LOFTPathError)
    case profileNotFound(ProfileID)
    case unreadable(path: String)
    case unwritable(path: String)
}

/// Non-secret per-profile state. Secrets never pass through this file.
public struct ProfileState: Codable, Sendable, Equatable {
    public var lastGoodRoute: RouteID?

    public init(lastGoodRoute: RouteID? = nil) {
        self.lastGoodRoute = lastGoodRoute
    }

    private enum CodingKeys: String, CodingKey {
        case lastGoodRoute
    }

    /// Older files stored a protocol name; `webDAV` maps to the legacy WebDAV route. Anything else is a hint lost.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let stored = try? container.decodeIfPresent(String.self, forKey: .lastGoodRoute)
        lastGoodRoute = stored.flatMap { $0 == "webDAV" ? .webDAV : RouteID(rawValue: $0) }
    }
}

/// Stores every disk's `NASProfile` and `ProfileState` as JSON with atomic, owner-only writes.
/// Removing a disk deletes only its profile and state files: caches, logs and the encrypted
/// config stay, because a cache may still hold unsent changes (I7).
public struct ProfileStore: Sendable {
    public let paths: LOFTPaths

    public init(paths: LOFTPaths = LOFTPaths()) {
        self.paths = paths
    }

    @discardableResult
    public func prepareLayout(for id: ProfileID, routes: [RouteID] = []) throws(ProfileStoreError) -> ProfilePaths {
        let profilePaths = paths.profile(id)
        do {
            try PrivateDirectory.ensure(paths.applicationSupport)
            try PrivateDirectory.ensure(paths.profilesDirectory)
            try PrivateDirectory.ensure(paths.logsRoot)
            for directory in profilePaths.privateDirectories(for: routes) {
                try PrivateDirectory.ensure(directory)
            }
        } catch {
            throw .layout(error)
        }
        PrivateDirectory.excludeFromBackup(profilePaths.cacheRoot)
        return profilePaths
    }

    public func save(_ profile: NASProfile) throws(ProfileStoreError) {
        let profilePaths = try prepareLayout(for: profile.id, routes: profile.routes.map(\.id))
        try PrivateJSONFile.write(profile, to: profilePaths.profileFile)
    }

    public func loadProfile(_ id: ProfileID) throws(ProfileStoreError) -> NASProfile {
        let file = paths.profile(id).profileFile
        guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else {
            throw .profileNotFound(id)
        }
        return try PrivateJSONFile.read(NASProfile.self, from: file)
    }

    /// Every stored disk, ordered by name so the menu stays stable.
    public func loadAllProfiles() -> [NASProfile] {
        let directoryNames = (try? FileManager.default.contentsOfDirectory(
            atPath: paths.profilesDirectory.path(percentEncoded: false)
        )) ?? []
        return directoryNames
            .compactMap(ProfileID.init(rawValue:))
            .compactMap { try? loadProfile($0) }
            .sorted { ($0.displayName.localizedLowercase, $0.id.rawValue) < ($1.displayName.localizedLowercase, $1.id.rawValue) }
    }

    public func removeProfile(_ id: ProfileID) throws(ProfileStoreError) {
        let profilePaths = paths.profile(id)
        for file in [profilePaths.profileFile, profilePaths.stateFile] {
            let path = file.path(percentEncoded: false)
            guard unlink(path) == 0 || errno == ENOENT else { throw .unwritable(path: path) }
        }
    }

    public func saveState(_ state: ProfileState, for id: ProfileID) throws(ProfileStoreError) {
        let profilePaths = try prepareLayout(for: id)
        try PrivateJSONFile.write(state, to: profilePaths.stateFile)
    }

    public func loadState(for id: ProfileID) -> ProfileState {
        (try? PrivateJSONFile.read(ProfileState.self, from: paths.profile(id).stateFile)) ?? ProfileState()
    }
}

/// The account vault's non-secret half: labels and usernames. Passwords live in the keychain.
public struct AccountStore: Sendable {
    public let paths: LOFTPaths

    public init(paths: LOFTPaths = LOFTPaths()) {
        self.paths = paths
    }

    public func loadAll() -> [StoredAccount] {
        (try? PrivateJSONFile.read([StoredAccount].self, from: paths.accountsFile)) ?? []
    }

    public func saveAll(_ accounts: [StoredAccount]) throws(ProfileStoreError) {
        try ensureApplicationSupport()
        try PrivateJSONFile.write(accounts, to: paths.accountsFile)
    }

    public func upsert(_ account: StoredAccount) throws(ProfileStoreError) {
        var accounts = loadAll()
        if let index = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[index] = account
        } else {
            accounts.append(account)
        }
        try saveAll(accounts)
    }

    public func remove(_ id: AccountID) throws(ProfileStoreError) {
        try saveAll(loadAll().filter { $0.id != id })
    }

    private func ensureApplicationSupport() throws(ProfileStoreError) {
        do {
            try PrivateDirectory.ensure(paths.applicationSupport)
        } catch {
            throw .layout(error)
        }
    }
}

public struct AppSettings: Codable, Sendable, Equatable {
    public var timing: TimingPolicy
    public var updateMode: UpdateMode

    public init(timing: TimingPolicy = .standard, updateMode: UpdateMode = .standard) {
        self.timing = timing
        self.updateMode = updateMode
    }

    private enum CodingKeys: String, CodingKey {
        case timing, updateMode
    }

    /// Settings written before a key existed, or holding a value this build does not know, fall back to the default.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        timing = (try? container.decodeIfPresent(TimingPolicy.self, forKey: .timing)) ?? .standard
        updateMode = (try? container.decodeIfPresent(UpdateMode.self, forKey: .updateMode)) ?? .standard
    }
}

/// App-wide preferences shared by every disk.
public struct AppSettingsStore: Sendable {
    public let paths: LOFTPaths

    public init(paths: LOFTPaths = LOFTPaths()) {
        self.paths = paths
    }

    public func load() -> AppSettings {
        (try? PrivateJSONFile.read(AppSettings.self, from: paths.settingsFile)) ?? AppSettings()
    }

    public func save(_ settings: AppSettings) throws(ProfileStoreError) {
        do {
            try PrivateDirectory.ensure(paths.applicationSupport)
        } catch {
            throw .layout(error)
        }
        try PrivateJSONFile.write(settings, to: paths.settingsFile)
    }
}

enum PrivateJSONFile {
    static func write<Value: Encodable>(_ value: Value, to file: URL) throws(ProfileStoreError) {
        let path = file.path(percentEncoded: false)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(value)
            try data.write(to: file, options: [.atomic])
        } catch {
            throw .unwritable(path: path)
        }
        guard chmod(path, LOFTPaths.privateFilePermissions) == 0 else { throw .unwritable(path: path) }
    }

    static func read<Value: Decodable>(_ type: Value.Type, from file: URL) throws(ProfileStoreError) -> Value {
        do {
            return try JSONDecoder().decode(type, from: Data(contentsOf: file))
        } catch {
            throw .unreadable(path: file.path(percentEncoded: false))
        }
    }
}
