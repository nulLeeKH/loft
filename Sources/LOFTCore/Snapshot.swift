import Foundation

public enum Intent: Sendable, Equatable {
    case stayDisconnected
    case stayConnected
}

public struct RetryProgress: Sendable, Equatable {
    public var attempt: Int
    public var generation: Int

    public init(attempt: Int = 0, generation: Int = 0) {
        self.attempt = attempt
        self.generation = generation
    }
}

public enum UnmountPurpose: Sendable, Equatable {
    case disconnect
    case switchRoute(to: RouteID)
    case promotion(to: RouteID)
}

/// The single engine-facing task in flight. Invariant I8 allows at most one.
public enum EngineOperation: Sendable, Equatable {
    case evaluatingHealth
    case probing(RouteID)
    case mounting(RouteID)
    case unmounting(UnmountPurpose)
}

public struct Snapshot: Sendable, Equatable {
    public var state: ConnectionState
    public var intent: Intent
    public var mode: ModePreference
    /// Ordered by the user's priority.
    public var configuredRoutes: [Route]
    public var activeRoute: RouteID?
    public var lastGoodRoute: RouteID?
    public var drainOwner: RouteID?
    public var pendingUploadCount: Int
    public var isSuspended: Bool
    public var retry: RetryProgress
    public var network: NetworkSnapshot
    public var operation: EngineOperation?
    public var needsReevaluation: Bool
    /// A network change, wake-up or manual reconnect asked whether a better route is reachable.
    /// It waits while the disk is busy and is answered once the disk is idle.
    public var priorityCheckPending: Bool
    public var candidates: [RouteID]
    public var routeFailureStreak: Int
    public var idleActivityStreak: Int
    public var lastFailure: MountFailure?

    public init(
        state: ConnectionState = .disconnected,
        intent: Intent = .stayDisconnected,
        mode: ModePreference = .automatic,
        configuredRoutes: [Route] = [.legacySMB, .legacyWebDAV],
        activeRoute: RouteID? = nil,
        lastGoodRoute: RouteID? = nil,
        drainOwner: RouteID? = nil,
        pendingUploadCount: Int = 0,
        isSuspended: Bool = false,
        retry: RetryProgress = RetryProgress(),
        network: NetworkSnapshot = .assumedAvailable,
        operation: EngineOperation? = nil,
        needsReevaluation: Bool = false,
        priorityCheckPending: Bool = false,
        candidates: [RouteID] = [],
        routeFailureStreak: Int = 0,
        idleActivityStreak: Int = 0,
        lastFailure: MountFailure? = nil
    ) {
        self.state = state
        self.intent = intent
        self.mode = mode
        self.configuredRoutes = configuredRoutes
        self.activeRoute = activeRoute
        self.lastGoodRoute = lastGoodRoute
        self.drainOwner = drainOwner
        self.pendingUploadCount = pendingUploadCount
        self.isSuspended = isSuspended
        self.retry = retry
        self.network = network
        self.operation = operation
        self.needsReevaluation = needsReevaluation
        self.priorityCheckPending = priorityCheckPending
        self.candidates = candidates
        self.routeFailureStreak = routeFailureStreak
        self.idleActivityStreak = idleActivityStreak
        self.lastFailure = lastFailure
    }

    public init(profile: NASProfile, lastGoodRoute: RouteID?, network: NetworkSnapshot = .assumedAvailable) {
        self.init(
            mode: profile.effectiveModePreference,
            configuredRoutes: profile.configuredRoutes,
            lastGoodRoute: lastGoodRoute,
            network: network
        )
    }

    public var isMounted: Bool { activeRoute != nil }

    /// Unsent changes or transfers in flight: the disk must not be moved to another route.
    public var isBusy: Bool { drainOwner != nil || state == .uploading }

    public func mountProtocol(of route: RouteID) -> MountProtocol? {
        configuredRoutes.first { $0.id == route }?.mountProtocol
    }

    /// The connected state for `route`. Only configured routes are ever mounted; the SMB state is a fallback.
    public func connectedState(of route: RouteID) -> ConnectionState {
        (mountProtocol(of: route) ?? .smb).connectedState
    }
}
