import Foundation
import Synchronization
@testable import LOFTCore

final class FakeMountEngine: MountEngine {
    enum Call: Equatable, Sendable {
        case probe(RouteID)
        case mount(RouteID)
        case unmountIfIdle
    }

    private struct State: Sendable {
        var reachableRoutes: Set<RouteID> = [.smb, .webDAV]
        var rejections: [RouteID: ProbeRejection] = [:]
        var busyCause: BusyCause?
        var activity = TransferActivity.idle
        var pendingUploads: [RouteID: PendingUploads] = [:]
        var mountedRoute: RouteID?
        var calls: [Call] = []
        var probesInFlight = 0
        var maximumConcurrentProbes = 0
    }

    private let state = Mutex(State())
    let exits: AsyncStream<EngineExit>
    private let exitSink: AsyncStream<EngineExit>.Continuation

    init() {
        (exits, exitSink) = AsyncStream.makeStream()
    }

    var calls: [Call] { state.withLock { $0.calls } }
    var mountedRoute: RouteID? { state.withLock { $0.mountedRoute } }
    var maximumConcurrentProbes: Int { state.withLock { $0.maximumConcurrentProbes } }

    func setReachable(_ routes: Set<RouteID>) {
        state.withLock { $0.reachableRoutes = routes }
    }

    func setBusy(_ cause: BusyCause?) {
        state.withLock { $0.busyCause = cause }
    }

    func setActivity(_ activity: TransferActivity) {
        state.withLock { $0.activity = activity }
    }

    func setPendingUploads(_ pending: [RouteID: PendingUploads]) {
        state.withLock { $0.pendingUploads = pending }
    }

    func crash() {
        let crashedRoute = state.withLock { state -> RouteID? in
            defer { state.mountedRoute = nil }
            return state.mountedRoute
        }
        guard let crashedRoute else { return }
        exitSink.yield(EngineExit(route: crashedRoute, isAbnormal: true))
    }

    func probe(_ route: RouteID, profile: NASProfile) async -> ProbeResult {
        state.withLock { state in
            state.probesInFlight += 1
            state.maximumConcurrentProbes = max(state.maximumConcurrentProbes, state.probesInFlight)
        }
        await Task.yield()
        return state.withLock { state in
            state.probesInFlight -= 1
            state.calls.append(.probe(route))
            if let rejection = state.rejections[route] { return .rejected(rejection) }
            return state.reachableRoutes.contains(route) ? .ok : .unreachable
        }
    }

    func mount(_ route: RouteID, profile: NASProfile) async throws(MountFailure) {
        let failure = state.withLock { state -> MountFailure? in
            state.calls.append(.mount(route))
            guard state.reachableRoutes.contains(route) else { return .unreachable }
            state.mountedRoute = route
            return nil
        }
        if let failure { throw failure }
    }

    func unmountIfIdle(profile: NASProfile) async throws(UnmountRefusal) {
        let refusal = state.withLock { state -> BusyCause? in
            state.calls.append(.unmountIfIdle)
            if let busyCause = state.busyCause { return busyCause }
            if state.activity.hasPendingUploads { return .pendingUploads }
            state.mountedRoute = nil
            return nil
        }
        if let refusal { throw UnmountRefusal(cause: refusal) }
    }

    func activity(profile: NASProfile) async throws -> TransferActivity {
        state.withLock { $0.activity }
    }

    func pendingUploads(profile: NASProfile) async -> [RouteID: PendingUploads] {
        state.withLock { $0.pendingUploads }
    }
}

final class FakeNetworkMonitor: NetworkMonitor {
    let changes: AsyncStream<NetworkSnapshot>
    private let sink: AsyncStream<NetworkSnapshot>.Continuation

    init() {
        (changes, sink) = AsyncStream.makeStream()
    }

    func emit(_ network: NetworkSnapshot) {
        sink.yield(network)
    }
}

final class FakeCredentialStore: CredentialStore {
    private let storedSecrets: Mutex<Set<ProfileID>>

    init(storedSecrets: Set<ProfileID>) {
        self.storedSecrets = Mutex(storedSecrets)
    }

    func hasConfigSecret(for profile: ProfileID) async -> Bool {
        storedSecrets.withLock { $0.contains(profile) }
    }

    func createConfigSecret(for profile: ProfileID) async throws {
        _ = storedSecrets.withLock { $0.insert(profile) }
    }

    func deleteConfigSecret(for profile: ProfileID) async throws {
        _ = storedSecrets.withLock { $0.remove(profile) }
    }
}

final class FakeHealthProbe: HealthProbe {
    private let facts: Mutex<HealthFacts>

    init(facts: HealthFacts = .healthy) {
        self.facts = Mutex(facts)
    }

    func setFacts(_ newFacts: HealthFacts) {
        facts.withLock { $0 = newFacts }
    }

    func collectFacts(for profile: NASProfile) async -> HealthFacts {
        facts.withLock { $0 }
    }
}

final class Recorder<Value: Sendable>: Sendable {
    private let values = Mutex<[Value]>([])

    func append(_ value: Value) {
        values.withLock { $0.append(value) }
    }

    var all: [Value] { values.withLock { $0 } }
}
