import Foundation
@testable import LOFTCore

final class Harness: Sendable {
    let clock = ManualClock()
    let engine = FakeMountEngine()
    let network = FakeNetworkMonitor()
    let credentials = FakeCredentialStore(storedSecrets: [Fixture.profileID])
    let health = FakeHealthProbe()
    let persistedRoutes = Recorder<RouteID>()
    let machine: ConnectionStateMachine<ManualClock>

    init(
        profile: NASProfile = Fixture.profile(),
        lastGoodRoute: RouteID? = nil,
        unitJitter: Double = 0,
        timing: TimingPolicy = .standard
    ) {
        let persistedRoutes = persistedRoutes
        let dependencies = ConnectionDependencies(
            engine: engine,
            network: network,
            credentials: credentials,
            health: health,
            persistLastGoodRoute: { persistedRoutes.append($0) }
        )
        machine = ConnectionStateMachine(
            profile: profile,
            dependencies: dependencies,
            clock: clock,
            lastGoodRoute: lastGoodRoute,
            initialNetwork: Fixture.homeNetwork,
            policy: timing.retryPolicy,
            settleDelays: timing.settleDelays,
            unitJitter: { unitJitter }
        )
    }

    var snapshot: Snapshot {
        get async { await machine.snapshot }
    }

    func callsAfter(_ count: Int) -> [FakeMountEngine.Call] {
        Array(engine.calls.dropFirst(count))
    }

    func waitFor(_ condition: (Snapshot) -> Bool) async -> Bool {
        await eventually { condition(await machine.snapshot) }
    }

    func connectOverSMB() async {
        await machine.start(autoConnect: true)
    }
}
