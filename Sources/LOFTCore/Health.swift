import Foundation

public struct SoftwareVersion: Comparable, Sendable, CustomStringConvertible {
    public let components: [Int]

    public init(_ components: Int...) {
        self.components = components
    }

    /// Accepts forms such as `5.2.0`, `v1.68.2` and `1.69.0-beta.1`.
    public init?(parsing text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let withoutPrefix = trimmed.hasPrefix("v") ? trimmed.dropFirst() : Substring(trimmed)
        let numericPart = withoutPrefix.prefix { $0.isNumber || $0 == "." }
        let parsed = numericPart.split(separator: ".").compactMap { Int($0) }
        guard !parsed.isEmpty else { return nil }
        components = parsed
    }

    public var description: String {
        components.map(String.init).joined(separator: ".")
    }

    public static func < (lhs: SoftwareVersion, rhs: SoftwareVersion) -> Bool {
        let width = max(lhs.components.count, rhs.components.count)
        for index in 0..<width {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    public static func == (lhs: SoftwareVersion, rhs: SoftwareVersion) -> Bool {
        !(lhs < rhs) && !(rhs < lhs)
    }
}

public enum MountPointStatus: Sendable, Equatable {
    case ready
    case notEmpty(entryCount: Int)
    case occupiedByForeignMount
    case unsafe(MountPointDefect)
}

public struct HealthFacts: Sendable, Equatable {
    public var rcloneVersion: String?
    public var mountPoint: MountPointStatus
    public var hasConfigSecret: Bool
    public var isConfigEncrypted: Bool

    public init(
        rcloneVersion: String?,
        mountPoint: MountPointStatus,
        hasConfigSecret: Bool,
        isConfigEncrypted: Bool
    ) {
        self.rcloneVersion = rcloneVersion
        self.mountPoint = mountPoint
        self.hasConfigSecret = hasConfigSecret
        self.isConfigEncrypted = isConfigEncrypted
    }

    public static let healthy = HealthFacts(
        rcloneVersion: "v1.76.0",
        mountPoint: .ready,
        hasConfigSecret: true,
        isConfigEncrypted: true
    )
}

public enum HealthVerdict: Sendable, Equatable {
    case healthy
    case needsAttention(AttentionReason)
}

public struct HealthReport: Sendable, Equatable {
    public var verdict: HealthVerdict
    public var pendingUploads: [RouteID: PendingUploads]

    public init(verdict: HealthVerdict, pendingUploads: [RouteID: PendingUploads] = [:]) {
        self.verdict = verdict
        self.pendingUploads = pendingUploads
    }
}

/// LOFT mounts through rclone's built-in NFS server and the macOS NFS client, so the environment
/// only needs the bundled rclone and a safe mount point.
public struct HealthChecker: Sendable {
    /// The first release with `rclone nfsmount`.
    public var minimumRcloneVersion: SoftwareVersion

    public init(minimumRcloneVersion: SoftwareVersion = SoftwareVersion(1, 65)) {
        self.minimumRcloneVersion = minimumRcloneVersion
    }

    public func verdict(for facts: HealthFacts) -> HealthVerdict {
        guard let reason = firstFailure(in: facts) else { return .healthy }
        return .needsAttention(reason)
    }

    private func firstFailure(in facts: HealthFacts) -> AttentionReason? {
        guard let rcloneVersion = facts.rcloneVersion else { return .rcloneMissing }
        guard supportsNFSMount(rcloneVersion) else { return .rcloneLacksMountSupport }
        if let mountPointReason = attentionReason(for: facts.mountPoint) { return mountPointReason }
        guard facts.hasConfigSecret else { return .credentialsMissing }
        guard facts.isConfigEncrypted else { return .configUnlockFailed }
        return nil
    }

    private func supportsNFSMount(_ version: String) -> Bool {
        guard let parsed = SoftwareVersion(parsing: version) else { return false }
        return parsed >= minimumRcloneVersion
    }

    private func attentionReason(for mountPoint: MountPointStatus) -> AttentionReason? {
        switch mountPoint {
        case .ready: nil
        case .notEmpty(let entryCount): .mountPointNotEmpty(entryCount: entryCount)
        case .occupiedByForeignMount: .mountPointOccupiedByForeignMount
        case .unsafe(let defect): .mountPointUnsafe(defect)
        }
    }
}
