import Darwin
import Foundation
import LOFTCore

public struct MountedFileSystem: Sendable, Equatable {
    public var source: String
    public var mountedOn: String
    public var typeName: String

    /// `rclone nfsmount` always mounts its loopback server's export root. Which route it serves is
    /// asked of rclone over the profile's RC socket (`RcloneRCClient.mountedRoute()`).
    public var isLoopbackNFS: Bool {
        typeName == "nfs" && source.hasPrefix("localhost:/")
    }
}

/// Answers what is mounted exactly on a path. Swappable so tests can stage mounts without mounting anything.
public struct MountTable: Sendable {
    public static let system = MountTable { MountPointGuard.mountedFileSystem(at: $0) }

    private let lookup: @Sendable (String) -> MountedFileSystem?

    public init(lookup: @escaping @Sendable (String) -> MountedFileSystem?) {
        self.lookup = lookup
    }

    public func mountedFileSystem(at path: String) -> MountedFileSystem? {
        lookup(path)
    }
}

/// Keeps a mount point locked while unmounted and verifies it right before every mount.
public struct MountPointGuard: Sendable {
    public static let lockedPermissions: mode_t = 0o555
    static let initialPermissions: mode_t = 0o755

    public let mountPoint: URL
    public let usesImmutableFlag: Bool
    public let mountTable: MountTable

    public init(mountPoint: URL, usesImmutableFlag: Bool = true, mountTable: MountTable = .system) {
        self.mountPoint = mountPoint.standardizedFileURL
        self.usesImmutableFlag = usesImmutableFlag
        self.mountTable = mountTable
    }

    var path: String { mountPoint.plainPath }

    /// Creates the directory when missing and locks it. Never touches existing contents.
    public func prepare() -> MountPointStatus {
        if !FileManager.default.fileExists(atPath: path) {
            let created = (try? FileManager.default.createDirectory(
                at: mountPoint,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: Int(Self.initialPermissions)]
            )) != nil
            guard created else { return .unsafe(.ownerMismatch) }
        }
        return inspect()
    }

    /// Runs the pre-mount checks in order and re-applies the lock when it has drifted.
    public func inspect() -> MountPointStatus {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .unsafe(.ownerMismatch) }
        if (info.st_mode & S_IFMT) == S_IFLNK { return .unsafe(.symbolicLink) }
        guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else { return .unsafe(.ownerMismatch) }
        if mountedFileSystem() != nil { return .occupiedByForeignMount }

        let entryCount = (try? FileManager.default.contentsOfDirectory(atPath: path).count) ?? Int.max
        guard entryCount == 0 else { return .notEmpty(entryCount: entryCount) }

        guard isLocked || lock() else { return .unsafe(.unlocked) }
        return .ready
    }

    public var isLocked: Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        let hasLockedPermissions = (info.st_mode & 0o7777) == Self.lockedPermissions
        let hasImmutableFlag = (info.st_flags & UInt32(UF_IMMUTABLE)) != 0
        return hasLockedPermissions && (hasImmutableFlag || !usesImmutableFlag)
    }

    /// Only call while the directory is not a live mount; the lock belongs to the underlying folder.
    @discardableResult
    public func lock() -> Bool {
        guard mountedFileSystem() == nil else { return false }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else { return false }
        if (info.st_flags & UInt32(UF_IMMUTABLE)) != 0 {
            guard chflags(path, info.st_flags & ~UInt32(UF_IMMUTABLE)) == 0 else { return false }
        }
        guard chmod(path, Self.lockedPermissions) == 0 else { return false }
        if usesImmutableFlag {
            guard chflags(path, info.st_flags | UInt32(UF_IMMUTABLE)) == 0 else { return false }
        }
        return isLocked
    }

    /// `nil` unless something is mounted exactly on this directory (compared after `realpath`).
    public func mountedFileSystem() -> MountedFileSystem? {
        mountTable.mountedFileSystem(at: path)
    }

    public static func mountedFileSystem(at path: String) -> MountedFileSystem? {
        guard let resolvedPath = resolvedPath(path) else { return nil }
        var info = statfs()
        guard statfs(resolvedPath, &info) == 0 else { return nil }
        let mountedOn = fixedCString(&info.f_mntonname)
        guard mountedOn == resolvedPath else { return nil }
        return MountedFileSystem(
            source: fixedCString(&info.f_mntfromname),
            mountedOn: mountedOn,
            typeName: fixedCString(&info.f_fstypename)
        )
    }

    static func resolvedPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func fixedCString<Storage>(_ storage: inout Storage) -> String {
        withUnsafeBytes(of: &storage) { buffer in
            let bytes = buffer.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}
