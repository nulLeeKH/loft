import Darwin
import Foundation
import LOFTCore

public enum LOFTPathError: Error, Sendable, Equatable {
    case invalidDisplayName
    case socketPathTooLong(byteCount: Int)
    case directoryNotPrivate(path: String)
    case cannotCreateDirectory(path: String)
}

/// Every LOFT location derived from one home directory. Nothing here is machine-specific.
public struct LOFTPaths: Sendable, Equatable {
    public static let privateDirectoryPermissions: mode_t = 0o700
    public static let privateFilePermissions: mode_t = 0o600
    /// `sun_path` holds 104 bytes including the terminating NUL.
    public static let maximumSocketPathBytes = 103

    public let home: URL

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home.standardizedFileURL
    }

    public var applicationSupport: URL {
        home.appending(path: "Library/Application Support/LOFT", directoryHint: .isDirectory)
    }

    public var profilesDirectory: URL {
        applicationSupport.appending(path: "profiles", directoryHint: .isDirectory)
    }

    public var accountsFile: URL {
        applicationSupport.appending(path: "accounts.json", directoryHint: .notDirectory)
    }

    public var settingsFile: URL {
        applicationSupport.appending(path: "settings.json", directoryHint: .notDirectory)
    }

    public var logsRoot: URL {
        home.appending(path: "Library/Logs/LOFT", directoryHint: .isDirectory)
    }

    public var mountsRoot: URL {
        home.appending(path: "Mounts", directoryHint: .isDirectory)
    }

    public func profile(_ id: ProfileID) -> ProfilePaths {
        ProfilePaths(
            directory: profilesDirectory.appending(path: id.rawValue, directoryHint: .isDirectory),
            logs: logsRoot.appending(path: id.rawValue, directoryHint: .isDirectory)
        )
    }

    public func mountPoint(for profile: NASProfile) throws(LOFTPathError) -> URL {
        let name = try Self.mountDirectoryName(for: profile.displayName)
        return mountsRoot.appending(path: name, directoryHint: .isDirectory)
    }

    public static func mountDirectoryName(for displayName: String) throws(LOFTPathError) -> String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasForbiddenCharacter = trimmed.contains { $0 == "/" || $0 == ":" || $0 == "\0" }
        let isReserved = trimmed.isEmpty || trimmed.hasPrefix(".")
        guard !hasForbiddenCharacter, !isReserved else { throw .invalidDisplayName }
        return trimmed
    }
}

public struct ProfilePaths: Sendable, Equatable {
    public let directory: URL
    public let logs: URL

    public var profileFile: URL { directory.appending(path: "profile.json") }
    public var stateFile: URL { directory.appending(path: "state.json") }
    public var rcloneConfig: URL { directory.appending(path: "rclone.conf") }
    public var runDirectory: URL { directory.appending(path: "run", directoryHint: .isDirectory) }
    public var rcSocket: URL { runDirectory.appending(path: "rc.sock") }
    public var cacheRoot: URL { directory.appending(path: "cache", directoryHint: .isDirectory) }
    public var rcloneLog: URL { logs.appending(path: "rclone.log") }

    public func cacheDirectory(for route: RouteID) -> URL {
        cacheRoot.appending(path: route.cacheFolderName, directoryHint: .isDirectory)
    }

    public func privateDirectories(for routes: [RouteID]) -> [URL] {
        [directory, runDirectory, cacheRoot, logs] + routes.map(cacheDirectory(for:))
    }

    public func validatedSocketPath() throws(LOFTPathError) -> String {
        let path = rcSocket.path(percentEncoded: false)
        let byteCount = path.utf8.count
        guard byteCount <= LOFTPaths.maximumSocketPathBytes else { throw .socketPathTooLong(byteCount: byteCount) }
        return path
    }
}

extension RouteID {
    public static let remotePrefix = "loft_"

    public var cacheFolderName: String { rawValue }

    /// Legacy routes keep their original remotes: `loft_smb` and `loft_webdav`.
    public var remoteName: String { Self.remotePrefix + rawValue }

    /// Reads an rclone remote string such as `loft_smb:volume1`. rclone appends `{hash}` to the name
    /// when per-remote options were overridden, e.g. `loft_smb{a1b2c}:volume1`.
    public init?(mountSource: String) {
        guard mountSource.hasPrefix(Self.remotePrefix), let colon = mountSource.firstIndex(of: ":") else { return nil }
        let qualifiedName = mountSource[mountSource.index(mountSource.startIndex, offsetBy: Self.remotePrefix.count)..<colon]
        let name = qualifiedName.split(separator: "{", maxSplits: 1, omittingEmptySubsequences: false).first ?? qualifiedName
        self.init(rawValue: String(name))
    }
}

extension URL {
    /// The path without a trailing slash, so `lstat` inspects a symbolic link itself instead of its target.
    var plainPath: String {
        let path = standardizedFileURL.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

enum PrivateDirectory {
    /// A symbolic link in place of the directory is refused before any permission change reaches its target.
    static func ensure(_ url: URL) throws(LOFTPathError) {
        let path = url.plainPath
        do {
            try FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: Int(LOFTPaths.privateDirectoryPermissions)]
            )
        } catch {
            throw .cannotCreateDirectory(path: path)
        }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              chmod(path, LOFTPaths.privateDirectoryPermissions) == 0 else { throw .directoryNotPrivate(path: path) }
        try verify(url)
    }

    static func verify(_ url: URL) throws(LOFTPathError) {
        let path = url.plainPath
        var info = stat()
        let isPrivate = lstat(path, &info) == 0
            && (info.st_mode & S_IFMT) == S_IFDIR
            && info.st_uid == getuid()
            && (info.st_mode & 0o777) == LOFTPaths.privateDirectoryPermissions
        guard isPrivate else { throw .directoryNotPrivate(path: path) }
    }

    static func excludeFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }
}
