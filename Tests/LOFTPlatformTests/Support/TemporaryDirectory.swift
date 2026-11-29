import Darwin
import Foundation

/// A throwaway directory under `/tmp` (short enough for Unix socket paths) that is fully
/// unlocked and removed on `remove()`, including folders locked with `0555` and `uchg`.
final class TemporaryDirectory {
    let url: URL

    init() throws {
        let name = "loft-t-\(UUID().uuidString.prefix(8).lowercased())"
        url = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    var path: String { url.path(percentEncoded: false) }

    func child(_ name: String) -> URL {
        url.appending(path: name)
    }

    func remove() {
        unlockRecursively(path)
        try? FileManager.default.removeItem(at: url)
    }

    deinit {
        remove()
    }

    private func unlockRecursively(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) != S_IFLNK else { return }
        chflags(path, 0)
        chmod(path, (info.st_mode & S_IFMT) == S_IFDIR ? 0o755 : 0o644)
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return }
        for entry in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
            unlockRecursively(path + "/" + entry)
        }
    }
}

func permissions(of path: String) -> mode_t {
    var info = stat()
    lstat(path, &info)
    return info.st_mode & 0o7777
}

func flags(of path: String) -> UInt32 {
    var info = stat()
    lstat(path, &info)
    return info.st_flags
}
