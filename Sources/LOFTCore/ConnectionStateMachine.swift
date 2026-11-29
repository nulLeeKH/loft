import Foundation

/// One instance per NAS profile. Serializes every event through the pure `transition` function
/// and executes the resulting effects. Raw network and wake signals are debounced here (I1).
public actor ConnectionStateMachine<SystemClock: Clock> where SystemClock.Duration == Duration {
    public nonisolated let snapshots: AsyncStream<Snapshot>
    public nonisolated let notifications: AsyncStream<AttentionReason>

    public private(set) var snapshot: Snapshot
    private(set) var latestNetwork: NetworkSnapshot

    private let profile: NASProfile
    private let dependencies: ConnectionDependencies
    private let clock: SystemClock
    private var policy: RetryPolicy
    private var settleDelays: SettleDelays
    private let unitJitter: @Sendable () -> Double
    private let snapshotSink: AsyncStream<Snapshot>.Continuation
    private let notificationSink: AsyncStream<AttentionReason>.Continuation

    private var retryTimer: Task<Void, Never>?
    private var networkDebounce: Task<Void, Never>?
    private var networkDebounceGeneration = 0
    private var wakeDebounce: Task<Void, Never>?
    private var wakeDebounceGeneration = 0
    private var activityPolling: Task<Void, Never>?
    private var subscriptions: [Task<Void, Never>] = []

    public init(
        profile: NASProfile,
        dependencies: ConnectionDependencies,
        clock: SystemClock,
        lastGoodRoute: RouteID? = nil,
        initialNetwork: NetworkSnapshot = .assumedAvailable,
        policy: RetryPolicy = .standard,
        settleDelays: SettleDelays = .standard,
        unitJitter: @escaping @Sendable () -> Double = { Double.random(in: -1...1) }
    ) {
        self.profile = profile
        self.dependencies = dependencies
        self.clock = clock
        self.policy = policy
        self.settleDelays = settleDelays
        self.unitJitter = unitJitter
        self.snapshot = Snapshot(profile: profile, lastGoodRoute: lastGoodRoute, network: initialNetwork)
        self.latestNetwork = initialNetwork
        (snapshots, snapshotSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        (notifications, notificationSink) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(16))
    }

    deinit {
        retryTimer?.cancel()
        networkDebounce?.cancel()
        wakeDebounce?.cancel()
        activityPolling?.cancel()
        subscriptions.forEach { $0.cancel() }
        snapshotSink.finish()
        notificationSink.finish()
    }

    // MARK: - Public entry points

    public func start(autoConnect: Bool) async {
        subscribeToSystemStreams()
        await send(.appLaunched(autoConnect: autoConnect))
    }

    public func stop() {
        retryTimer?.cancel()
        networkDebounce?.cancel()
        wakeDebounce?.cancel()
        activityPolling?.cancel()
        subscriptions.forEach { $0.cancel() }
        subscriptions = []
    }

    /// Feeds one event and every follow-up event its effects produce.
    public func send(_ event: ConnectionEvent) async {
        var pendingEvents = [event]
        while !pendingEvents.isEmpty {
            let next = pendingEvents.removeFirst()
            let (updated, effects) = transition(snapshot, event: next, policy: policy)
            publish(updated)
            for effect in effects {
                if let followUp = await perform(effect) { pendingEvents.append(followUp) }
            }
        }
    }

    /// New timings apply from the next decision; a timer already running keeps its deadline.
    public func apply(_ timing: TimingPolicy) {
        policy = timing.retryPolicy
        settleDelays = timing.settleDelays
    }

    public func networkChanged(_ network: NetworkSnapshot) {
        latestNetwork = network
        networkDebounce?.cancel()
        networkDebounceGeneration += 1
        guard !snapshot.isSuspended else { return }
        let generation = networkDebounceGeneration
        networkDebounce = makeTimer(after: settleDelays.network) { machine in
            await machine.networkDebounceElapsed(generation: generation)
        }
    }

    public func systemWillSleep() async {
        networkDebounce?.cancel()
        networkDebounceGeneration += 1
        wakeDebounce?.cancel()
        wakeDebounceGeneration += 1
        await send(.systemWillSleep)
    }

    public func systemDidWake() async {
        await send(.systemDidWake)
        wakeDebounce?.cancel()
        wakeDebounceGeneration += 1
        let generation = wakeDebounceGeneration
        wakeDebounce = makeTimer(after: settleDelays.wake) { machine in
            await machine.wakeDebounceElapsed(generation: generation)
        }
    }

    // MARK: - Debounce and timers

    private func networkDebounceElapsed(generation: Int) async {
        guard generation == networkDebounceGeneration, !snapshot.isSuspended else { return }
        networkDebounce = nil
        await send(.networkSettled(latestNetwork))
    }

    private func wakeDebounceElapsed(generation: Int) async {
        guard generation == wakeDebounceGeneration else { return }
        wakeDebounce = nil
        await send(.wakeSettled)
        if latestNetwork != snapshot.network {
            networkChanged(latestNetwork)
        }
    }

    private func retryTimerElapsed(generation: Int) async {
        retryTimer = nil
        await send(.retryTimerFired(generation: generation))
    }

    /// The deadline is fixed before the task starts so that a virtual clock advanced
    /// in the meantime still fires the timer.
    private func makeTimer(
        after delay: Duration,
        _ action: @escaping @Sendable (ConnectionStateMachine) async -> Void
    ) -> Task<Void, Never> {
        let deadline = clock.now.advanced(by: delay)
        let clock = clock
        return Task { [weak self] in
            do {
                try await clock.sleep(until: deadline, tolerance: nil)
            } catch {
                return
            }
            guard let self else { return }
            await action(self)
        }
    }

    private func startActivityPolling(every interval: Duration) {
        activityPolling?.cancel()
        let engine = dependencies.engine
        let profile = profile
        let clock = clock
        var deadline = clock.now.advanced(by: interval)
        activityPolling = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await clock.sleep(until: deadline, tolerance: nil)
                } catch {
                    return
                }
                deadline = deadline.advanced(by: interval)
                guard let activity = try? await engine.activity(profile: profile) else { continue }
                guard !Task.isCancelled, let self else { return }
                await self.send(.transferActivityChanged(activity))
            }
        }
    }

    private func subscribeToSystemStreams() {
        guard subscriptions.isEmpty else { return }
        let networkChanges = dependencies.network.changes
        let engineExits = dependencies.engine.exits
        subscriptions = [
            Task { [weak self] in
                for await change in networkChanges {
                    guard let self else { return }
                    await self.networkChanged(change)
                }
            },
            Task { [weak self] in
                for await exit in engineExits {
                    guard let self else { return }
                    await self.send(.engineExited(exit))
                }
            },
        ]
    }

    // MARK: - Effects

    private func publish(_ updated: Snapshot) {
        guard updated != snapshot else { return }
        snapshot = updated
        snapshotSink.yield(updated)
    }

    private func perform(_ effect: Effect) async -> ConnectionEvent? {
        switch effect {
        case .evaluateHealth:
            return .healthEvaluated(await evaluateHealth())
        case .probe(let route):
            return .probeFinished(route, await dependencies.engine.probe(route, profile: profile))
        case .mount(let route):
            return .mountFinished(route, await mount(route))
        case .unmountIfIdle:
            return .unmountFinished(await unmountIfIdle())
        case .scheduleRetry(let delay, let generation):
            retryTimer?.cancel()
            let jitteredDelay = policy.jittered(delay, unitJitter: unitJitter())
            retryTimer = makeTimer(after: jitteredDelay) { machine in
                await machine.retryTimerElapsed(generation: generation)
            }
        case .cancelRetry:
            retryTimer?.cancel()
            retryTimer = nil
        case .startActivityPolling(let interval):
            startActivityPolling(every: interval)
        case .stopActivityPolling:
            activityPolling?.cancel()
            activityPolling = nil
        case .persistLastGoodRoute(let route):
            await dependencies.persistLastGoodRoute(route)
        case .notifyUser(let reason):
            notificationSink.yield(reason)
        }
        return nil
    }

    private func evaluateHealth() async -> HealthReport {
        var facts = await dependencies.health.collectFacts(for: profile)
        facts.hasConfigSecret = await dependencies.credentials.hasConfigSecret(for: profile.id)
        let verdict = dependencies.healthChecker.verdict(for: facts)
        let pendingUploads = await dependencies.engine.pendingUploads(profile: profile)
        return HealthReport(verdict: verdict, pendingUploads: pendingUploads)
    }

    private func mount(_ route: RouteID) async -> MountOutcome {
        do {
            try await dependencies.engine.mount(route, profile: profile)
            return .mounted
        } catch {
            return .failed(error)
        }
    }

    private func unmountIfIdle() async -> UnmountOutcome {
        do {
            try await dependencies.engine.unmountIfIdle(profile: profile)
            return .unmounted
        } catch {
            return .refused(error)
        }
    }
}
