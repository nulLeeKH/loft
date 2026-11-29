import Foundation

public func transition(
    _ snapshot: Snapshot,
    event: ConnectionEvent,
    policy: RetryPolicy = .standard
) -> (Snapshot, [Effect]) {
    var reducer = TransitionReducer(snapshot: snapshot, policy: policy)
    reducer.apply(event)
    return (reducer.snapshot, reducer.effects)
}

private struct TransitionReducer {
    var snapshot: Snapshot
    var effects: [Effect] = []
    let policy: RetryPolicy

    init(snapshot: Snapshot, policy: RetryPolicy) {
        self.snapshot = snapshot
        self.policy = policy
    }

    mutating func apply(_ event: ConnectionEvent) {
        switch event {
        case .appLaunched(let autoConnect):
            guard autoConnect else { return }
            requestConnection()
        case .userRequestedConnect:
            requestConnection()
        case .userRequestedDisconnect:
            snapshot.intent = .stayDisconnected
            snapshot.priorityCheckPending = false
            cancelRetry()
            reevaluate()
        case .userChangedMode(let mode):
            userChangedMode(to: mode)
        case .userRequestedRetry:
            snapshot.intent = .stayConnected
            requestPriorityCheck()
            restartRecovery()
        case .networkSettled(let network):
            networkSettled(network)
        case .systemWillSleep:
            snapshot.isSuspended = true
            cancelRetry()
            effects.append(.stopActivityPolling)
        case .systemDidWake:
            break
        case .wakeSettled:
            wakeSettled()
        case .engineExited(let exit):
            engineExited(exit)
        case .healthEvaluated(let report):
            healthEvaluated(report)
        case .probeFinished(let route, let result):
            probeFinished(route, result)
        case .mountFinished(let route, let outcome):
            mountFinished(route, outcome)
        case .unmountFinished(let outcome):
            unmountFinished(outcome)
        case .transferActivityChanged(let activity):
            transferActivityChanged(activity)
        case .retryTimerFired(let generation):
            retryTimerFired(generation)
        }
    }

    // MARK: - User and system events

    private mutating func requestConnection() {
        let wasHeadingToDisconnect = snapshot.intent == .stayDisconnected
        snapshot.intent = .stayConnected
        guard snapshot.operation == nil else {
            if wasHeadingToDisconnect { snapshot.needsReevaluation = true }
            return
        }
        guard !snapshot.isMounted else { return }
        resetRetry()
        beginConnect()
    }

    private mutating func userChangedMode(to mode: ModePreference) {
        snapshot.mode = mode
        guard snapshot.intent == .stayConnected else { return }
        resetRetry()
        guard snapshot.operation == nil else {
            snapshot.needsReevaluation = true
            return
        }
        guard let active = snapshot.activeRoute else {
            beginConnect()
            return
        }
        let canLeaveActiveRoute = !mode.allows(active) && snapshot.drainOwner == nil
        if canLeaveActiveRoute, let target = allowedRoutes().first {
            startUnmount(.switchRoute(to: target))
        } else {
            requestPriorityCheck()
            answerPriorityCheckIfIdle()
        }
    }

    private mutating func restartRecovery() {
        resetRetry()
        snapshot.routeFailureStreak = 0
        reevaluate()
    }

    private mutating func networkSettled(_ network: NetworkSnapshot) {
        snapshot.network = network
        guard !snapshot.isSuspended, snapshot.intent == .stayConnected else { return }
        if snapshot.state.attentionReason?.awaitsUserAction == true { return }
        requestPriorityCheck()
        restartRecovery()
    }

    private mutating func wakeSettled() {
        snapshot.isSuspended = false
        if snapshot.state.attentionReason?.awaitsUserAction == true {
            if snapshot.isMounted { effects.append(.startActivityPolling(interval: pollingInterval)) }
            return
        }
        requestPriorityCheck()
        restartRecovery()
    }

    private mutating func engineExited(_ exit: EngineExit) {
        guard exit.isAbnormal, exit.route == snapshot.activeRoute else { return }
        let hadUnsentChanges = snapshot.drainOwner == exit.route
            || snapshot.state == .uploading
            || snapshot.pendingUploadCount > 0
        if hadUnsentChanges { snapshot.drainOwner = exit.route }
        snapshot.activeRoute = nil
        snapshot.routeFailureStreak = 0
        snapshot.idleActivityStreak = 0
        effects.append(.stopActivityPolling)

        guard snapshot.intent == .stayConnected else {
            snapshot.state = .disconnected
            return
        }
        snapshot.state = .connecting
        guard snapshot.operation == nil else {
            snapshot.needsReevaluation = true
            return
        }
        scheduleBackoff(after: .engineExited)
    }

    // MARK: - Engine results

    private mutating func healthEvaluated(_ report: HealthReport) {
        guard snapshot.operation == .evaluatingHealth else { return }
        snapshot.operation = nil
        adoptUnsentChanges(from: report.pendingUploads)
        if reevaluateIfStale() { return }
        switch report.verdict {
        case .needsAttention(let reason):
            enterAttention(reason)
        case .healthy:
            snapshot.candidates = candidateRoutes()
            probeNextCandidate()
        }
    }

    private mutating func probeFinished(_ route: RouteID, _ result: ProbeResult) {
        guard snapshot.operation == .probing(route) else { return }
        snapshot.operation = nil
        if reevaluateIfStale() { return }
        if route == snapshot.activeRoute {
            mountedRouteProbeFinished(route, result)
        } else if snapshot.isMounted {
            promotionProbeFinished(route, result)
        } else {
            connectProbeFinished(route, result)
        }
    }

    private mutating func connectProbeFinished(_ route: RouteID, _ result: ProbeResult) {
        switch result {
        case .ok:
            startMount(route)
        case .unreachable:
            snapshot.lastFailure = .unreachable
            snapshot.candidates.removeAll { $0 == route }
            probeNextCandidate()
        case .rejected(let rejection):
            enterAttention(rejection.attentionReason(for: route))
        }
    }

    private mutating func mountedRouteProbeFinished(_ route: RouteID, _ result: ProbeResult) {
        switch result {
        case .ok:
            snapshot.routeFailureStreak = 0
            snapshot.retry.attempt = 0
            if !isShowingUploadErrors { settleIntoMountedState() }
            effects.append(.startActivityPolling(interval: pollingInterval))
            answerPriorityCheckIfIdle()
        case .unreachable:
            snapshot.lastFailure = .unreachable
            snapshot.routeFailureStreak += 1
            if snapshot.routeFailureStreak < policy.consecutiveFailuresBeforeSwitch {
                if snapshot.state.attentionReason == nil { snapshot.state = .connecting }
                scheduleBackoff(after: .unreachable)
            } else {
                mountedRouteConfirmedUnreachable(route)
            }
        case .rejected(let rejection):
            enterAttention(rejection.attentionReason(for: route))
        }
    }

    private mutating func mountedRouteConfirmedUnreachable(_ route: RouteID) {
        if snapshot.state == .uploading { snapshot.drainOwner = route }
        if snapshot.drainOwner != nil {
            enterAwaitingOrigin()
        } else if let target = failoverTarget(leaving: route) {
            snapshot.state = .connecting
            startUnmount(.switchRoute(to: target))
        } else {
            snapshot.state = .connecting
            scheduleBackoff(after: .unreachable)
        }
    }

    /// Better routes are tried one at a time, best first. When none answers, the disk simply stays put.
    private mutating func promotionProbeFinished(_ route: RouteID, _ result: ProbeResult) {
        let canPromote = result == .ok && snapshot.mode == .automatic && !snapshot.isBusy
        if canPromote {
            snapshot.candidates = []
            startUnmount(.promotion(to: route))
            return
        }
        snapshot.candidates.removeAll { $0 == route }
        if snapshot.isBusy {
            snapshot.candidates = []
            snapshot.priorityCheckPending = true
        } else if result != .ok, let next = snapshot.candidates.first {
            startProbe(next)
        } else {
            snapshot.candidates = []
        }
    }

    private mutating func mountFinished(_ route: RouteID, _ outcome: MountOutcome) {
        guard snapshot.operation == .mounting(route) else { return }
        snapshot.operation = nil
        switch outcome {
        case .mounted:
            snapshot.activeRoute = route
            snapshot.lastGoodRoute = route
            snapshot.candidates = []
            snapshot.routeFailureStreak = 0
            snapshot.idleActivityStreak = 0
            snapshot.retry.attempt = 0
            snapshot.priorityCheckPending = false
            settleIntoMountedState()
            effects.append(.persistLastGoodRoute(route))
            effects.append(.startActivityPolling(interval: pollingInterval))
            _ = reevaluateIfStale()
        case .failed(let failure):
            snapshot.lastFailure = failure
            if reevaluateIfStale() { return }
            if let reason = failure.attentionReason(for: route) {
                enterAttention(reason)
            } else {
                snapshot.candidates.removeAll { $0 == route }
                probeNextCandidate()
            }
        }
    }

    private mutating func unmountFinished(_ outcome: UnmountOutcome) {
        guard case .unmounting(let purpose) = snapshot.operation else { return }
        snapshot.operation = nil
        switch outcome {
        case .unmounted:
            unmounted(purpose: purpose)
        case .refused(let refusal):
            unmountRefused(refusal, purpose: purpose)
        }
    }

    private mutating func unmounted(purpose: UnmountPurpose) {
        snapshot.activeRoute = nil
        snapshot.routeFailureStreak = 0
        snapshot.idleActivityStreak = 0
        effects.append(.stopActivityPolling)
        if reevaluateIfStale() { return }
        switch purpose {
        case .disconnect:
            snapshot.state = .disconnected
        case .switchRoute(let target), .promotion(let target):
            snapshot.state = .connecting
            snapshot.candidates = [target]
            probeNextCandidate()
        }
    }

    private mutating func unmountRefused(_ refusal: UnmountRefusal, purpose: UnmountPurpose) {
        snapshot.needsReevaluation = false
        if refusal.cause == .pendingUploads { snapshot.drainOwner = snapshot.activeRoute }
        switch purpose {
        case .promotion:
            settleIntoMountedState()
            snapshot.priorityCheckPending = true
        case .switchRoute where snapshot.drainOwner != nil:
            enterAwaitingOrigin()
        case .switchRoute, .disconnect:
            enterAttention(.unmountRefusedBusy(refusal.cause))
        }
    }

    private mutating func transferActivityChanged(_ activity: TransferActivity) {
        guard let route = snapshot.activeRoute else { return }
        if activity.erroredFiles > 0 {
            snapshot.drainOwner = route
            snapshot.pendingUploadCount = activity.pendingFiles + activity.erroredFiles
            snapshot.idleActivityStreak = 0
            if isInMountedSteadyState { enterAttention(.uploadErrors(route, erroredFiles: activity.erroredFiles)) }
            return
        }
        if activity.hasPendingUploads {
            snapshot.drainOwner = route
            snapshot.pendingUploadCount = activity.pendingFiles
            snapshot.idleActivityStreak = 0
            guard isInMountedSteadyState, snapshot.state != .uploading else { return }
            snapshot.state = .uploading
            effects.append(.startActivityPolling(interval: ActivityPolling.uploadingInterval))
            return
        }
        snapshot.idleActivityStreak += 1
        let drainConfirmed = snapshot.idleActivityStreak >= 2
        guard drainConfirmed, isInMountedSteadyState, snapshot.state != snapshot.connectedState(of: route) else { return }
        snapshot.drainOwner = nil
        snapshot.pendingUploadCount = 0
        snapshot.state = snapshot.connectedState(of: route)
        effects.append(.startActivityPolling(interval: ActivityPolling.idleInterval))
        if snapshot.operation == nil { answerPriorityCheckIfIdle() }
    }

    private mutating func retryTimerFired(_ generation: Int) {
        guard generation == snapshot.retry.generation, !snapshot.isSuspended else { return }
        guard snapshot.operation == nil else {
            snapshot.needsReevaluation = true
            return
        }
        guard snapshot.intent == .stayConnected else { return }
        if let active = snapshot.activeRoute {
            startProbe(active)
            return
        }
        let retriesExceeded = snapshot.retry.attempt > policy.maximumAttempts
        if retriesExceeded && snapshot.drainOwner == nil {
            enterAttention(.retriesExhausted(lastFailure: snapshot.lastFailure ?? .unreachable))
            return
        }
        if snapshot.state.attentionReason == nil { snapshot.state = .connecting }
        snapshot.candidates = candidateRoutes()
        probeNextCandidate()
    }

    // MARK: - Decisions

    /// Re-decides from the latest facts. Used whenever an earlier plan may be stale (I8).
    private mutating func reevaluate() {
        guard snapshot.operation == nil else {
            snapshot.needsReevaluation = true
            return
        }
        guard !snapshot.isSuspended else { return }
        if snapshot.intent == .stayDisconnected {
            if snapshot.isMounted {
                startUnmount(.disconnect)
            } else {
                snapshot.state = .disconnected
            }
            return
        }
        guard snapshot.network.isAvailable else {
            waitForNetwork()
            return
        }
        if let active = snapshot.activeRoute {
            startProbe(active)
        } else {
            beginConnect()
        }
    }

    private mutating func reevaluateIfStale() -> Bool {
        guard snapshot.needsReevaluation || snapshot.intent == .stayDisconnected else { return false }
        snapshot.needsReevaluation = false
        reevaluate()
        return true
    }

    private mutating func waitForNetwork() {
        if snapshot.drainOwner != nil {
            enterAwaitingOrigin()
        } else {
            snapshot.state = snapshot.isMounted ? .connecting : .disconnected
        }
    }

    private mutating func beginConnect() {
        snapshot.state = .connecting
        snapshot.candidates = []
        snapshot.operation = .evaluatingHealth
        effects.append(.evaluateHealth)
    }

    private mutating func probeNextCandidate() {
        guard let next = snapshot.candidates.first else {
            connectAttemptFailed()
            return
        }
        startProbe(next)
    }

    private mutating func connectAttemptFailed() {
        let failure = snapshot.lastFailure ?? .unreachable
        if snapshot.drainOwner != nil {
            enterAwaitingOrigin()
        } else if !snapshot.network.isAvailable {
            snapshot.state = .disconnected
        } else {
            if snapshot.state.attentionReason == nil { snapshot.state = .connecting }
            scheduleBackoff(after: failure)
        }
    }

    private mutating func scheduleBackoff(after failure: MountFailure) {
        snapshot.lastFailure = failure
        guard policy.allowsRetry(afterAttempts: snapshot.retry.attempt) else {
            if snapshot.drainOwner != nil {
                enterAwaitingOrigin()
            } else {
                enterAttention(.retriesExhausted(lastFailure: failure))
            }
            return
        }
        snapshot.retry.attempt += 1
        scheduleTimer(after: policy.delay(forAttempt: snapshot.retry.attempt))
    }

    private mutating func enterAwaitingOrigin() {
        guard let origin = snapshot.drainOwner else { return }
        enterAttention(.unsentChangesAwaitingOrigin(origin, pendingFiles: snapshot.pendingUploadCount))
        scheduleTimer(after: policy.drainReprobeInterval)
    }

    private mutating func enterAttention(_ reason: AttentionReason) {
        let alreadyAnnounced = snapshot.state.attentionReason?.hasSameCause(as: reason) == true
        snapshot.state = .needsAttention(reason)
        if !alreadyAnnounced { effects.append(.notifyUser(reason)) }
    }

    private mutating func settleIntoMountedState() {
        guard let active = snapshot.activeRoute else { return }
        snapshot.state = snapshot.drainOwner == active ? .uploading : snapshot.connectedState(of: active)
    }

    /// Only a mounted disk asks; a disk that is not mounted already starts from the top of the list.
    private mutating func requestPriorityCheck() {
        guard snapshot.isMounted else { return }
        snapshot.priorityCheckPending = true
    }

    /// Probes the better routes one by one from the top of the user's list. A busy disk keeps the
    /// request until it is idle: promotion never interrupts transfers or leaves unsent changes behind (I5).
    private mutating func answerPriorityCheckIfIdle() {
        guard snapshot.priorityCheckPending, !snapshot.isBusy else { return }
        snapshot.priorityCheckPending = false
        let betterRoutes = promotionCandidates()
        guard let best = betterRoutes.first, snapshot.intent == .stayConnected else { return }
        snapshot.candidates = betterRoutes
        startProbe(best)
    }

    private mutating func adoptUnsentChanges(from pendingUploads: [RouteID: PendingUploads]) {
        guard snapshot.drainOwner == nil else { return }
        let configured = snapshot.configuredRoutes.map(\.id)
        let unconfigured = pendingUploads.keys.filter { !configured.contains($0) }.sorted { $0.rawValue < $1.rawValue }
        for route in configured + unconfigured {
            guard let pending = pendingUploads[route], !pending.isEmpty else { continue }
            snapshot.drainOwner = route
            snapshot.pendingUploadCount = pending.unsentFiles
            return
        }
    }

    // MARK: - Effect emitters

    private mutating func startProbe(_ route: RouteID) {
        snapshot.operation = .probing(route)
        effects.append(.probe(route))
    }

    private mutating func startMount(_ route: RouteID) {
        let leavesDrainOwner = snapshot.drainOwner.map { $0 != route } ?? false
        guard !leavesDrainOwner else {
            enterAwaitingOrigin()
            return
        }
        snapshot.operation = .mounting(route)
        effects.append(.mount(route))
    }

    private mutating func startUnmount(_ purpose: UnmountPurpose) {
        snapshot.operation = .unmounting(purpose)
        effects.append(.unmountIfIdle)
    }

    private mutating func scheduleTimer(after delay: Duration) {
        snapshot.retry.generation += 1
        effects.append(.scheduleRetry(after: delay, generation: snapshot.retry.generation))
    }

    private mutating func cancelRetry() {
        snapshot.retry.generation += 1
        effects.append(.cancelRetry)
    }

    private mutating func resetRetry() {
        snapshot.retry.attempt = 0
        cancelRetry()
    }

    // MARK: - Route selection

    private func allowedRoutes() -> [RouteID] {
        snapshot.configuredRoutes.map(\.id).filter(snapshot.mode.allows)
    }

    /// I5 pins recovery to the drain owner; otherwise every allowed route is tried in the user's order.
    private func candidateRoutes() -> [RouteID] {
        if let owner = snapshot.drainOwner { return [owner] }
        return allowedRoutes()
    }

    /// Allowed routes the user ranked above the mounted one, best first.
    private func promotionCandidates() -> [RouteID] {
        guard snapshot.mode == .automatic, let active = snapshot.activeRoute else { return [] }
        let allowed = allowedRoutes()
        guard let activeRank = allowed.firstIndex(of: active) else { return allowed }
        return Array(allowed[..<activeRank])
    }

    private func failoverTarget(leaving route: RouteID) -> RouteID? {
        guard snapshot.mode == .automatic else { return nil }
        return allowedRoutes().first { $0 != route }
    }

    private var isInMountedSteadyState: Bool {
        switch snapshot.state {
        case .connected, .uploading, .needsAttention(.uploadErrors):
            snapshot.isMounted
        default:
            false
        }
    }

    private var isShowingUploadErrors: Bool {
        if case .needsAttention(.uploadErrors) = snapshot.state { true } else { false }
    }

    private var pollingInterval: Duration {
        snapshot.state == .uploading ? ActivityPolling.uploadingInterval : ActivityPolling.idleInterval
    }
}
