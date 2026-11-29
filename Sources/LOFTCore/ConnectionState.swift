import Foundation

public enum ConnectionState: Sendable, Equatable {
    case disconnected
    case connecting
    case connected(MountProtocol)
    case uploading
    case needsAttention(AttentionReason)

    public var isConnected: Bool {
        switch self {
        case .connected, .uploading:
            true
        case .disconnected, .connecting, .needsAttention:
            false
        }
    }

    public var connectedProtocol: MountProtocol? {
        if case .connected(let mountProtocol) = self { mountProtocol } else { nil }
    }

    public var attentionReason: AttentionReason? {
        if case .needsAttention(let reason) = self { reason } else { nil }
    }
}

public enum MountPointDefect: Sendable, Equatable {
    case ownerMismatch
    case symbolicLink
    case unlocked
}

public enum BusyCause: Sendable, Equatable {
    case openFiles
    case pendingUploads
    case volumeBusy
}

public enum AttentionReason: Sendable, Equatable {
    case rcloneMissing
    case rcloneLacksMountSupport

    case mountPointNotEmpty(entryCount: Int)
    case mountPointOccupiedByForeignMount
    case mountPointUnsafe(MountPointDefect)

    case credentialsMissing
    case configUnlockFailed
    case authenticationRejected(RouteID)
    case expectedRootUnavailable(RouteID, path: String)
    case endpointRejected(RouteID, EndpointProblem)

    case unsentChangesAwaitingOrigin(RouteID, pendingFiles: Int)
    case uploadErrors(RouteID, erroredFiles: Int)
    case unmountRefusedBusy(BusyCause)

    case retriesExhausted(lastFailure: MountFailure)

    /// Reasons that a network change or wake-up cannot resolve on its own.
    public var awaitsUserAction: Bool {
        switch self {
        case .rcloneMissing, .rcloneLacksMountSupport,
             .mountPointNotEmpty, .mountPointOccupiedByForeignMount, .mountPointUnsafe,
             .credentialsMissing, .configUnlockFailed,
             .authenticationRejected, .expectedRootUnavailable, .endpointRejected:
            true
        case .unsentChangesAwaitingOrigin, .uploadErrors, .unmountRefusedBusy, .retriesExhausted:
            false
        }
    }

    func hasSameCause(as other: AttentionReason) -> Bool {
        switch (self, other) {
        case (.unsentChangesAwaitingOrigin(let lhs, _), .unsentChangesAwaitingOrigin(let rhs, _)),
             (.uploadErrors(let lhs, _), .uploadErrors(let rhs, _)):
            lhs == rhs
        default:
            self == other
        }
    }
}
