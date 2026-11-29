import Foundation

/// Why a server answered, but not as the WebDAV share LOFT expects. Retrying never fixes these.
public enum EndpointProblem: Sendable, Equatable {
    /// The address answers with a 3xx redirect, usually HTTP to HTTPS or a login page.
    case redirected(status: Int)
    case tlsCertificateRejected
    /// HTTPS was used against a port that only speaks plain HTTP.
    case tlsNotSpoken
    /// Something answered, but not WebDAV: `405 Method Not Allowed` or a non-XML reply.
    case notWebDAV
    /// `403 Forbidden`: the login may be fine, but the server, a firewall or a proxy refuses access.
    case forbidden
}

public enum ProbeRejection: Sendable, Equatable {
    case authentication
    case expectedRootUnavailable(path: String)
    case configUnlockFailed
    case endpoint(EndpointProblem)

    func attentionReason(for route: RouteID) -> AttentionReason {
        switch self {
        case .authentication: .authenticationRejected(route)
        case .expectedRootUnavailable(let path): .expectedRootUnavailable(route, path: path)
        case .configUnlockFailed: .configUnlockFailed
        case .endpoint(let problem): .endpointRejected(route, problem)
        }
    }
}

public enum ProbeResult: Sendable, Equatable {
    case ok
    case unreachable
    case rejected(ProbeRejection)
}

public enum MountFailure: Error, Sendable, Equatable {
    case unreachable
    case timedOut
    case engineExited
    case authenticationRejected
    case expectedRootUnavailable(path: String)
    case mountPointNotEmpty(entryCount: Int)
    case mountPointOccupiedByForeignMount
    case mountPointUnsafe(MountPointDefect)
    case configUnlockFailed

    /// `nil` means the failure is transient and worth retrying with backoff.
    public func attentionReason(for route: RouteID) -> AttentionReason? {
        switch self {
        case .unreachable, .timedOut, .engineExited: nil
        case .authenticationRejected: .authenticationRejected(route)
        case .expectedRootUnavailable(let path): .expectedRootUnavailable(route, path: path)
        case .mountPointNotEmpty(let entryCount): .mountPointNotEmpty(entryCount: entryCount)
        case .mountPointOccupiedByForeignMount: .mountPointOccupiedByForeignMount
        case .mountPointUnsafe(let defect): .mountPointUnsafe(defect)
        case .configUnlockFailed: .configUnlockFailed
        }
    }
}

public enum MountOutcome: Sendable, Equatable {
    case mounted
    case failed(MountFailure)
}

public struct UnmountRefusal: Error, Sendable, Equatable {
    public let cause: BusyCause

    public init(cause: BusyCause) {
        self.cause = cause
    }
}

public enum UnmountOutcome: Sendable, Equatable {
    case unmounted
    case refused(UnmountRefusal)
}

public struct EngineExit: Sendable, Equatable {
    public let route: RouteID
    public let isAbnormal: Bool

    public init(route: RouteID, isAbnormal: Bool) {
        self.route = route
        self.isAbnormal = isAbnormal
    }
}

public struct TransferActivity: Sendable, Equatable {
    public var uploadsInProgress: Int
    public var uploadsQueued: Int
    public var erroredFiles: Int

    public init(uploadsInProgress: Int = 0, uploadsQueued: Int = 0, erroredFiles: Int = 0) {
        self.uploadsInProgress = uploadsInProgress
        self.uploadsQueued = uploadsQueued
        self.erroredFiles = erroredFiles
    }

    public static let idle = TransferActivity()

    public var pendingFiles: Int { uploadsInProgress + uploadsQueued }
    public var hasPendingUploads: Bool { pendingFiles > 0 }
}

public struct PendingUploads: Sendable, Equatable {
    public var dirtyFiles: Int
    public var erroredFiles: Int

    public init(dirtyFiles: Int = 0, erroredFiles: Int = 0) {
        self.dirtyFiles = dirtyFiles
        self.erroredFiles = erroredFiles
    }

    public static let none = PendingUploads()

    public var isEmpty: Bool { dirtyFiles == 0 && erroredFiles == 0 }
    public var unsentFiles: Int { dirtyFiles + erroredFiles }
}

public struct NetworkSnapshot: Sendable, Equatable {
    public var isAvailable: Bool
    /// An opaque label that changes when the path changes. Never a host address.
    public var pathSignature: String

    public init(isAvailable: Bool, pathSignature: String) {
        self.isAvailable = isAvailable
        self.pathSignature = pathSignature
    }

    public static let assumedAvailable = NetworkSnapshot(isAvailable: true, pathSignature: "assumed")
    public static let unavailable = NetworkSnapshot(isAvailable: false, pathSignature: "none")
}
