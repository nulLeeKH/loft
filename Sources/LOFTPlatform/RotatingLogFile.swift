import Darwin
import Foundation

/// Appends rclone stderr to an owner-only log, keeping at most one rotated predecessor.
public final class RotatingLogFile: @unchecked Sendable {
    public static let defaultByteLimit = 1024 * 1024

    public let file: URL
    public let byteLimit: Int
    private let lock = NSLock()

    public init(file: URL, byteLimit: Int = RotatingLogFile.defaultByteLimit) {
        self.file = file
        self.byteLimit = byteLimit
    }

    public var rotatedFile: URL {
        file.deletingLastPathComponent().appending(path: file.lastPathComponent + ".1")
    }

    public func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.withLock {
            let path = file.path(percentEncoded: false)
            if currentSize(of: path) + data.count > byteLimit { rotate() }
            let descriptor = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, LOFTPaths.privateFilePermissions)
            guard descriptor >= 0 else { return }
            defer { close(descriptor) }
            data.withUnsafeBytes { buffer in
                _ = write(descriptor, buffer.baseAddress, buffer.count)
            }
        }
    }

    private func currentSize(of path: String) -> Int {
        var info = stat()
        return stat(path, &info) == 0 ? Int(info.st_size) : 0
    }

    private func rotate() {
        let rotatedPath = rotatedFile.path(percentEncoded: false)
        unlink(rotatedPath)
        rename(file.path(percentEncoded: false), rotatedPath)
    }
}
