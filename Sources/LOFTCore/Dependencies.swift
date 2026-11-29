import Foundation

/// Mount lifecycle for one backend. There is intentionally no forced unmount and no cache deletion (I7).
public protocol MountEngine: Sendable {
    func probe(_ route: RouteID, profile: NASProfile) async -> ProbeResult
    func mount(_ route: RouteID, profile: NASProfile) async throws(MountFailure)
    func unmountIfIdle(profile: NASProfile) async throws(UnmountRefusal)
    func activity(profile: NASProfile) async throws -> TransferActivity
    func pendingUploads(profile: NASProfile) async -> [RouteID: PendingUploads]
    var exits: AsyncStream<EngineExit> { get }
}

public protocol NetworkMonitor: Sendable {
    var changes: AsyncStream<NetworkSnapshot> { get }
}

/// Manages the config unlock secret without ever exposing its value.
public protocol CredentialStore: Sendable {
    func hasConfigSecret(for profile: ProfileID) async -> Bool
    func createConfigSecret(for profile: ProfileID) async throws
    func deleteConfigSecret(for profile: ProfileID) async throws
}

/// Collects system facts; `HealthChecker` judges them.
public protocol HealthProbe: Sendable {
    func collectFacts(for profile: NASProfile) async -> HealthFacts
}

public struct ConnectionDependencies: Sendable {
    public var engine: any MountEngine
    public var network: any NetworkMonitor
    public var credentials: any CredentialStore
    public var health: any HealthProbe
    public var healthChecker: HealthChecker
    public var persistLastGoodRoute: @Sendable (RouteID) async -> Void

    public init(
        engine: any MountEngine,
        network: any NetworkMonitor,
        credentials: any CredentialStore,
        health: any HealthProbe,
        healthChecker: HealthChecker = HealthChecker(),
        persistLastGoodRoute: @escaping @Sendable (RouteID) async -> Void = { _ in }
    ) {
        self.engine = engine
        self.network = network
        self.credentials = credentials
        self.health = health
        self.healthChecker = healthChecker
        self.persistLastGoodRoute = persistLastGoodRoute
    }
}

public struct SettleDelays: Sendable, Equatable {
    public var network: Duration
    public var wake: Duration

    public init(network: Duration = .seconds(3), wake: Duration = .seconds(3)) {
        self.network = network
        self.wake = wake
    }

    public static let standard = SettleDelays()
}
