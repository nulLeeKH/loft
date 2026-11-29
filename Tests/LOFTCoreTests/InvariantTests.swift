import Testing
@testable import LOFTCore

/// Invariants from design section 3.6. Test names carry the invariant number.
@Suite("3.6 invariants")
struct InvariantTests {
    // MARK: - I1

    @Test(arguments: [
        Snapshot(),
        .connecting(.probing(.smb), candidates: [.smb]),
        .mounted(.smb),
        .mounted(.webDAV, state: .uploading, drainOwner: .webDAV),
    ])
    func I1_rawWakeSignalDoesNotTransition(snapshot: Snapshot) {
        let (next, effects) = transition(snapshot, event: .systemDidWake)
        #expect(next == snapshot)
        #expect(effects.isEmpty)
    }

    @Test func I1_settledSignalsAreIgnoredWhileSuspended() {
        var suspended = Snapshot.mounted(.smb)
        suspended.isSuspended = true
        let (next, effects) = transition(suspended, event: .networkSettled(Fixture.offsiteNetwork))
        #expect(next.state == .connected(.smb))
        #expect(next.network == Fixture.offsiteNetwork)
        #expect(effects.isEmpty)
    }

    // MARK: - I2

    @Test func I2_retriesAreFiniteAndBounded() {
        var snapshot = Snapshot.connecting(.probing(.smb), candidates: [.smb], mode: .smbOnly)
        var scheduledDelays: [Duration] = []
        var probes = 1

        for _ in 0..<50 {
            let (afterProbe, effects) = transition(snapshot, event: .probeFinished(.smb, .unreachable))
            snapshot = afterProbe
            guard case .scheduleRetry(let delay, let generation)? = effects.first(where: { $0.scheduledDelay != nil }) else { break }
            scheduledDelays.append(delay)
            let (afterTimer, timerEffects) = transition(snapshot, event: .retryTimerFired(generation: generation))
            snapshot = afterTimer
            if timerEffects.contains(.probe(.smb)) { probes += 1 }
        }

        #expect(scheduledDelays == [2, 4, 8, 16, 32, 60].map(Duration.seconds))
        #expect(probes == 7)
        #expect(snapshot.state == .needsAttention(.retriesExhausted(lastFailure: .unreachable)))
        let jitteredWorstCase = scheduledDelays.map { RetryPolicy.standard.jittered($0, unitJitter: 1) }
        #expect(jitteredWorstCase.allSatisfy { $0 <= .seconds(72) })
    }

    @Test func I2_drainReprobeIsTheOnlyUnboundedRetry() {
        var snapshot = Snapshot.connecting(.probing(.smb), candidates: [.smb])
        snapshot.drainOwner = .smb
        snapshot.pendingUploadCount = 2
        for _ in 0..<20 {
            let (afterProbe, effects) = transition(snapshot, event: .probeFinished(.smb, .unreachable))
            #expect(effects.contains(.scheduleRetry(after: .seconds(300), generation: afterProbe.retry.generation)))
            let (afterTimer, _) = transition(afterProbe, event: .retryTimerFired(generation: afterProbe.retry.generation))
            #expect(afterTimer.operation == .probing(.smb))
            snapshot = afterTimer
        }
        #expect(snapshot.state == .needsAttention(.unsentChangesAwaitingOrigin(.smb, pendingFiles: 2)))
    }

    // MARK: - I3

    @Test func I3_connectProbesFromTheTopOfThePriorityListWhateverWorkedLast() {
        let health = Snapshot.connecting(.evaluatingHealth, lastGoodRoute: .webDAV)
        let (next, effects) = transition(health, event: .healthEvaluated(HealthReport(verdict: .healthy)))
        #expect(next.candidates == [.smb, .webDAV])
        #expect(effects == [.probe(.smb)])
    }

    @Test func I3_recoveryAfterEngineExitProbesTheBestRouteFirst() {
        let (crashed, crashEffects) = transition(.mounted(.webDAV), event: .engineExited(EngineExit(route: .webDAV, isAbnormal: true)))
        guard case .scheduleRetry(_, let generation)? = crashEffects.last else {
            Issue.record("expected a retry to be scheduled")
            return
        }
        let (_, effects) = transition(crashed, event: .retryTimerFired(generation: generation))
        #expect(effects == [.probe(.smb)])
    }

    @Test func I3_networkReturnProbesMountedRouteBeforeAnythingElse() {
        let (_, effects) = transition(.mounted(.webDAV), event: .networkSettled(Fixture.homeNetwork))
        #expect(effects == [.cancelRetry, .probe(.webDAV)])
    }

    // MARK: - I4

    @Test func I4_singleProbeFailureNeverStartsASwitch() {
        let probing = Snapshot.mounted(.smb, operation: .probing(.smb))
        let (next, effects) = transition(probing, event: .probeFinished(.smb, .unreachable))
        #expect(next.activeRoute == .smb)
        #expect(!effects.contains(.unmountIfIdle))
        #expect(next.routeFailureStreak == 1)
    }

    @Test(arguments: [BusyCause.openFiles, .volumeBusy])
    func I4_refusedIdleUnmountKeepsCurrentMount(cause: BusyCause) {
        let switching = Snapshot.mounted(.smb, state: .connecting, operation: .unmounting(.switchRoute(to: .webDAV)))
        let (next, effects) = transition(switching, event: .unmountFinished(.refused(UnmountRefusal(cause: cause))))
        #expect(next.activeRoute == .smb)
        #expect(next.state == .needsAttention(.unmountRefusedBusy(cause)))
        #expect(!effects.contains(.mount(.webDAV)))
    }

    @Test func I4_promotionNeedsSuccessfulTargetProbe() {
        var verifying = Snapshot.mounted(.webDAV, operation: .probing(.webDAV))
        verifying.priorityCheckPending = true
        let (promoting, effects) = transition(verifying, event: .probeFinished(.webDAV, .ok))
        #expect(effects.last == .probe(.smb))

        let (stayed, unreachableEffects) = transition(promoting, event: .probeFinished(.smb, .unreachable))
        #expect(stayed.state == .connected(.webDAV))
        #expect(stayed.operation == nil)
        #expect(unreachableEffects.isEmpty)

        let (unmounting, okEffects) = transition(promoting, event: .probeFinished(.smb, .ok))
        #expect(unmounting.operation == .unmounting(.promotion(to: .smb)))
        #expect(okEffects == [.unmountIfIdle])
    }

    @Test func I4_busyPromotionStaysQuietlyOnCurrentRoute() {
        let promoting = Snapshot.mounted(.webDAV, operation: .unmounting(.promotion(to: .smb)))
        let (next, effects) = transition(promoting, event: .unmountFinished(.refused(UnmountRefusal(cause: .openFiles))))
        #expect(next.state == .connected(.webDAV))
        #expect(next.activeRoute == .webDAV)
        #expect(effects.allSatisfy { !$0.isEngineWork })
        #expect(effects.compactMap(\.scheduledDelay).isEmpty)
    }

    // MARK: - I5

    @Test func I5_neverMountsOtherRouteWhileDrainOwnerIsSet() {
        for seed in UInt64(0)..<300 {
            var generator = SplitMix64(seed: seed)
            var snapshot = Snapshot.mounted(.smb, state: .uploading, drainOwner: .smb, pendingUploadCount: 5)
            for _ in 0..<80 {
                let event = RandomEvents.next(for: snapshot, using: &generator)
                let (next, effects) = transition(snapshot, event: event)
                for case .mount(let route) in effects {
                    #expect(snapshot.drainOwner == nil || snapshot.drainOwner == route, "seed \(seed): \(event)")
                    #expect(next.drainOwner == nil || next.drainOwner == route, "seed \(seed): \(event)")
                }
                snapshot = next
            }
        }
    }

    @Test func I5_leftoverDirtyCacheOverridesModeAtLaunch() {
        let launching = Snapshot.connecting(.evaluatingHealth, mode: .smbOnly, lastGoodRoute: .smb)
        let report = HealthReport(verdict: .healthy, pendingUploads: [.webDAV: PendingUploads(dirtyFiles: 4)])
        let (probing, effects) = transition(launching, event: .healthEvaluated(report))
        #expect(probing.drainOwner == .webDAV)
        #expect(effects == [.probe(.webDAV)])

        let (waiting, waitEffects) = transition(probing, event: .probeFinished(.webDAV, .unreachable))
        let reason = AttentionReason.unsentChangesAwaitingOrigin(.webDAV, pendingFiles: 4)
        #expect(waiting.state == .needsAttention(reason))
        #expect(waitEffects == [.notifyUser(reason), .scheduleRetry(after: .seconds(300), generation: waiting.retry.generation)])
    }

    @Test func I5_drainOwnerClearsOnlyAfterQueueStaysEmpty() {
        let uploading = Snapshot.mounted(.smb, state: .uploading, drainOwner: .smb, pendingUploadCount: 1)
        let (once, _) = transition(uploading, event: .transferActivityChanged(.idle))
        #expect(once.drainOwner == .smb)
        let (busyAgain, _) = transition(once, event: .transferActivityChanged(TransferActivity(uploadsInProgress: 1)))
        let (stillOnce, _) = transition(busyAgain, event: .transferActivityChanged(.idle))
        #expect(stillOnce.drainOwner == .smb)
        let (drained, _) = transition(stillOnce, event: .transferActivityChanged(.idle))
        #expect(drained.drainOwner == nil)
    }

    @Test func I5_modeChangeDoesNotLeaveRouteWithUnsentChanges() {
        let uploading = Snapshot.mounted(.smb, state: .uploading, drainOwner: .smb)
        let (next, effects) = transition(uploading, event: .userChangedMode(.webDAVOnly))
        #expect(next.mode == .webDAVOnly)
        #expect(next.activeRoute == .smb)
        #expect(effects.filter(\.isEngineWork).isEmpty)
    }

    // MARK: - I6

    @Test func I6_explicitModeWaitsInsteadOfFallingBack() {
        let probing = Snapshot.connecting(.probing(.smb), candidates: [.smb], mode: .smbOnly)
        let (next, effects) = transition(probing, event: .probeFinished(.smb, .unreachable))
        #expect(next.state == .connecting)
        #expect(effects == [.scheduleRetry(after: .seconds(2), generation: 1)])

        let (retrying, retryEffects) = transition(next, event: .retryTimerFired(generation: 1))
        #expect(retrying.candidates == [.smb])
        #expect(retryEffects == [.probe(.smb)])
    }

    @Test func I6_explicitModeKeepsBrokenMountInsteadOfSwitching() {
        let probing = Snapshot.mounted(.smb, mode: .smbOnly, routeFailureStreak: 1, operation: .probing(.smb))
        let (next, effects) = transition(probing, event: .probeFinished(.smb, .unreachable))
        #expect(next.activeRoute == .smb)
        #expect(!effects.contains(.unmountIfIdle))
        #expect(effects.contains { $0.scheduledDelay != nil })
    }

    @Test func I6_userModeChangeIsAnExplicitSwitchRequest() {
        let (next, effects) = transition(.mounted(.smb), event: .userChangedMode(.webDAVOnly))
        #expect(next.operation == .unmounting(.switchRoute(to: .webDAV)))
        #expect(effects == [.cancelRetry, .unmountIfIdle])
    }

    // MARK: - I7

    @Test func I7_effectVocabularyHasNoForcefulActions() {
        let everyEffect: [Effect] = [
            .evaluateHealth, .probe(.smb), .mount(.smb), .unmountIfIdle,
            .scheduleRetry(after: .seconds(1), generation: 0), .cancelRetry,
            .startActivityPolling(interval: .seconds(1)), .stopActivityPolling,
            .persistLastGoodRoute(.smb), .notifyUser(.rcloneMissing),
        ]
        #expect(everyEffect.allSatisfy(Self.isNonDestructive))
    }

    /// Exhaustive on purpose: adding a forceful effect breaks compilation here and forces a review.
    private static func isNonDestructive(_ effect: Effect) -> Bool {
        switch effect {
        case .evaluateHealth, .probe, .mount, .unmountIfIdle, .scheduleRetry, .cancelRetry,
             .startActivityPolling, .stopActivityPolling, .persistLastGoodRoute, .notifyUser:
            true
        }
    }

    // MARK: - I8

    @Test(arguments: [
        ConnectionEvent.networkSettled(Fixture.offsiteNetwork),
        .userRequestedDisconnect,
        .userRequestedConnect,
        .userRequestedRetry,
        .userChangedMode(.webDAVOnly),
        .retryTimerFired(generation: 0),
        .wakeSettled,
        .engineExited(EngineExit(route: .smb, isAbnormal: true)),
    ])
    func I8_noNewEngineWorkWhileOperationInFlight(event: ConnectionEvent) {
        let busy = Snapshot.mounted(.smb, operation: .probing(.smb))
        let (next, effects) = transition(busy, event: event)
        #expect(effects.filter(\.isEngineWork).isEmpty)
        #expect(next.operation == .probing(.smb))
    }

    @Test func I8_completionReevaluatesFromLatestSnapshot() {
        let probing = Snapshot.connecting(.probing(.smb), candidates: [.smb, .webDAV])
        let (disconnecting, _) = transition(probing, event: .userRequestedDisconnect)
        #expect(disconnecting.operation == .probing(.smb))

        let (next, effects) = transition(disconnecting, event: .probeFinished(.smb, .ok))
        #expect(next.state == .disconnected)
        #expect(!effects.contains(.mount(.smb)))
    }

    @Test func I8_mountCompletingAfterDisconnectRequestIsUnmountedIdly() {
        let mounting = Snapshot.connecting(.mounting(.smb))
        let (disconnecting, _) = transition(mounting, event: .userRequestedDisconnect)
        let (next, effects) = transition(disconnecting, event: .mountFinished(.smb, .mounted))
        #expect(next.activeRoute == .smb)
        #expect(next.operation == .unmounting(.disconnect))
        #expect(effects.last == .unmountIfIdle)
    }

    @Test func I8_randomSequencesNeverOverlapEngineWork() {
        for seed in UInt64(1_000)..<1_300 {
            var generator = SplitMix64(seed: seed)
            var snapshot = Snapshot()
            for _ in 0..<120 {
                let event = RandomEvents.next(for: snapshot, using: &generator)
                let (next, effects) = transition(snapshot, event: event)
                let engineWork = effects.filter(\.isEngineWork)
                #expect(engineWork.count <= 1, "seed \(seed): \(event)")
                if snapshot.operation != nil && !event.isEngineCompletion {
                    #expect(engineWork.isEmpty, "seed \(seed): \(event)")
                }
                #expect((next.operation != nil) == (!engineWork.isEmpty || (snapshot.operation != nil && !event.isEngineCompletion)), "seed \(seed): \(event)")
                #expect(next.retry.attempt <= RetryPolicy.standard.maximumAttempts, "seed \(seed): \(event)")
                for delay in effects.compactMap(\.scheduledDelay) {
                    #expect(delay <= RetryPolicy.standard.maximumDelay || delay == RetryPolicy.standard.drainReprobeInterval)
                }
                snapshot = next
            }
        }
    }
}

enum RandomEvents {
    static func next(for snapshot: Snapshot, using generator: inout SplitMix64) -> ConnectionEvent {
        if let operation = snapshot.operation, Int.random(in: 0..<10, using: &generator) < 6 {
            return completion(of: operation, using: &generator)
        }
        let route = RouteID.legacyPair.randomElement(using: &generator)!
        let candidates: [ConnectionEvent] = [
            .appLaunched(autoConnect: true),
            .userRequestedConnect,
            .userRequestedDisconnect,
            .userChangedMode([ModePreference.automatic, .smbOnly, .webDAVOnly].randomElement(using: &generator)!),
            .userRequestedRetry,
            .networkSettled([Fixture.homeNetwork, Fixture.offsiteNetwork, .unavailable].randomElement(using: &generator)!),
            .systemWillSleep,
            .systemDidWake,
            .wakeSettled,
            .engineExited(EngineExit(route: route, isAbnormal: Bool.random(using: &generator))),
            .transferActivityChanged(randomActivity(using: &generator)),
            .retryTimerFired(generation: snapshot.retry.generation - Int.random(in: 0...1, using: &generator)),
            .retryTimerFired(generation: snapshot.retry.generation),
        ]
        return candidates.randomElement(using: &generator)!
    }

    private static func completion(of operation: EngineOperation, using generator: inout SplitMix64) -> ConnectionEvent {
        switch operation {
        case .evaluatingHealth:
            let verdict: HealthVerdict = Int.random(in: 0..<10, using: &generator) < 8 ? .healthy : .needsAttention(.rcloneMissing)
            let dirtyRoute = RouteID.legacyPair.randomElement(using: &generator)!
            let pending: [RouteID: PendingUploads] = Bool.random(using: &generator) ? [dirtyRoute: PendingUploads(dirtyFiles: 2)] : [:]
            return .healthEvaluated(HealthReport(verdict: verdict, pendingUploads: pending))
        case .probing(let route):
            let results: [ProbeResult] = [.ok, .ok, .unreachable, .unreachable, .rejected(.authentication)]
            return .probeFinished(route, results.randomElement(using: &generator)!)
        case .mounting(let route):
            let outcomes: [MountOutcome] = [.mounted, .mounted, .failed(.unreachable), .failed(.mountPointNotEmpty(entryCount: 1))]
            return .mountFinished(route, outcomes.randomElement(using: &generator)!)
        case .unmounting:
            let outcomes: [UnmountOutcome] = [.unmounted, .refused(UnmountRefusal(cause: .openFiles)), .refused(UnmountRefusal(cause: .pendingUploads))]
            return .unmountFinished(outcomes.randomElement(using: &generator)!)
        }
    }

    private static func randomActivity(using generator: inout SplitMix64) -> TransferActivity {
        [.idle, .idle, TransferActivity(uploadsQueued: 3), TransferActivity(erroredFiles: 1)].randomElement(using: &generator)!
    }
}
