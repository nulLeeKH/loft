import Darwin
import Foundation
import LOFTCore

/// Reads rclone's internal `vfsMeta` records. The format is rclone-private, so anything
/// unreadable, including a metadata folder that can't be inspected, is counted as dirty: failing safe keeps unsent data from being abandoned.
public struct DirtyCacheScanner: Sendable {
    public static let metadataFolderName = "vfsMeta"

    public let paths: ProfilePaths

    public init(paths: ProfilePaths) {
        self.paths = paths
    }

    /// Scans every route folder under the cache root, including routes the user has since removed,
    /// so unsent changes are never hidden by a configuration edit.
    public func pendingUploads() -> [RouteID: PendingUploads] {
        Dictionary(uniqueKeysWithValues: cachedRoutes().compactMap { route in
            let pending = pendingUploads(for: route)
            return pending.isEmpty ? nil : (route, pending)
        })
    }

    public func pendingUploads(for route: RouteID) -> PendingUploads {
        let metadataRoot = paths.cacheDirectory(for: route).appending(path: Self.metadataFolderName, directoryHint: .notDirectory)
        return PendingUploads(dirtyFiles: Self.dirtyEntryCount(under: metadataRoot))
    }

    func cachedRoutes() -> [RouteID] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: paths.cacheRoot.path(percentEncoded: false))) ?? []
        return names.compactMap(RouteID.init(rawValue:)).sorted { $0.rawValue < $1.rawValue }
    }

    static func dirtyEntryCount(under metadataRoot: URL) -> Int {
        var info = stat()
        guard lstat(metadataRoot.plainPath, &info) == 0 else { return errno == ENOENT ? 0 : 1 }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return 1 }

        var unreadableEntries = 0
        let enumerator = FileManager.default.enumerator(
            at: metadataRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [],
            errorHandler: { _, _ in
                unreadableEntries += 1
                return true
            }
        )
        guard let enumerator else { return 1 }

        var dirtyEntries = 0
        for case let entry as URL in enumerator {
            guard let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey]) else {
                dirtyEntries += 1
                continue
            }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true else {
                dirtyEntries += 1
                continue
            }
            if VFSMetadataDecoder.isDirty(try? Data(contentsOf: entry)) { dirtyEntries += 1 }
        }
        return dirtyEntries + unreadableEntries
    }
}

public enum VFSMetadataDecoder {
    /// `nil` data or an undecodable record counts as dirty.
    public static func isDirty(_ data: Data?) -> Bool {
        guard let data, let record = try? JSONDecoder().decode(Record.self, from: data) else { return true }
        return record.dirty
    }

    private struct Record: Decodable {
        let dirty: Bool

        enum CodingKeys: String, CodingKey {
            case dirty = "Dirty"
        }
    }
}
