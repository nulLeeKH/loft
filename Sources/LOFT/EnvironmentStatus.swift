import Foundation
import LOFTPlatform

/// Whether the bundled rclone is in place. LOFT mounts with rclone's built-in NFS server and the macOS
/// NFS client, so rclone is the only requirement, and the setup window speaks up only when it is missing.
struct EnvironmentStatus: Equatable {
    var isRcloneAvailable: Bool

    var hasProblem: Bool { !isRcloneAvailable }

    static func inspect(rcloneLocator: RcloneLocator) -> EnvironmentStatus {
        EnvironmentStatus(isRcloneAvailable: rcloneLocator.locate() != nil)
    }
}
