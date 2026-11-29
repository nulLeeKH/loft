import Testing
@testable import LOFTCore

/// One or more tests per row of the transition table in design section 3.4.
@Suite("3.4 transition table")
struct TransitionTableTests {
    @Test(arguments: [ConnectionEvent.appLaunched(autoConnect: true), .userRequestedConnect])
    func row01_disconnectedStartsConnectingWithHealthCheck(event: ConnectionEvent) {
        let (next, effects) = transition(Snapshot(), event: event)
        #expect(next.state == .connecting)
        #expect(next.intent == .stayConnected)
        #expect(next.operation == .evaluatingHealth)
        #expect(effects == [.cancelRetry, .evaluateHealth])
    }

    @Test func row01_launchWithoutAutoConnectStaysDisconnected() {
        let (next, effects) = transition(Snapshot(), event: .appLaunched(autoConnect: false))
        #expect(next == Snapshot())
        #expect(effects.isEmpty)
    }

    @Test func row02_failedHealthCheckNeedsAttention() {
        let report = HealthReport(verdict: .needsAttention(.rcloneMissing))
        let (next, effects) = transition(.connecting(.evaluatingHealth), event: .healthEvaluated(report))
        #expect(next.state == .needsAttention(.rcloneMissing))
        #expect(next.operation == nil)
        #expect(effects == [.notifyUser(.rcloneMissing)])
    }

    @Test func row03_passedHealthCheckProbesFirstCandidate() {
        let (next, effects) = transition(.connecting(.evaluatingHealth), event: .healthEvaluated(HealthReport(verdict: .healthy)))
        #expect(next.state == .connecting)
        #expect(next.operation == .probing(.smb))
        #expect(next.candidates == [.smb, .webDAV])
        #expect(effects == [.probe(.smb)])
    }

    @Test func row04_successfulProbeMounts() {
        let (next, effects) = transition(.connecting(.probing(.smb), candidates: [.smb, .webDAV]), event: .probeFinished(.smb, .ok))
        #expect(next.operation == .mounting(.smb))
        #expect(effects == [.mount(.smb)])
    }

    @Test func row05_unreachableProbeTriesNextAllowedCandidate() {
        let (next, effects) = transition(.connecting(.probing(.smb), candidates: [.smb, .webDAV]), event: .probeFinished(.smb, .unreachable))
        #expect(next.operation == .probing(.webDAV))
        #expect(effects == [.probe(.webDAV)])
    }

    @Test func row06_noCandidateLeftSchedulesBackoff() {
        let (next, effects) = transition(.connecting(.probing(.webDAV), candidates: [.webDAV]), event: .probeFinished(.webDAV, .unreachable))
        #expect(next.state == .connecting)
        #expect(next.retry == RetryProgress(attempt: 1, generation: 1))
        #expect(effects == [.scheduleRetry(after: .seconds(1), generation: 1)])
    }

    @Test func row06_noNetworkWaitsDisconnectedWithoutRetrying() {
        var snapshot = Snapshot.connecting(.probing(.webDAV), candidates: [.webDAV])
        snapshot.network = .unavailable
        let (next, effects) = transition(snapshot, event: .probeFinished(.webDAV, .unreachable))
        #expect(next.state == .disconnected)
        #expect(next.intent == .stayConnected)
        #expect(effects.isEmpty)
    }

    @Test(arguments: [
        (ProbeRejection.authentication, AttentionReason.authenticationRejected(.smb)),
        (.expectedRootUnavailable(path: "Documents"), .expectedRootUnavailable(.smb, path: "Documents")),
    ])
    func row07_rejectedProbeNeedsAttentionWithoutRetry(rejection: ProbeRejection, reason: AttentionReason) {
        let (next, effects) = transition(.connecting(.probing(.smb), candidates: [.smb, .webDAV]), event: .probeFinished(.smb, .rejected(rejection)))
        #expect(next.state == .needsAttention(reason))
        #expect(effects == [.notifyUser(reason)])
    }

    @Test(arguments: RouteID.legacyPair)
    func row08_successfulMountConnectsAndPersistsRoute(route: RouteID) {
        let (next, effects) = transition(.connecting(.mounting(route)), event: .mountFinished(route, .mounted))
        #expect(next.state == route.connectedState)
        #expect(next.activeRoute == route)
        #expect(next.lastGoodRoute == route)
        let mountedEffects: [Effect] = [.persistLastGoodRoute(route), .startActivityPolling(interval: ActivityPolling.idleInterval)]
        #expect(effects == mountedEffects)
    }

    @Test func row08_transientMountFailureFallsBackToRetry() {
        let (next, effects) = transition(.connecting(.mounting(.smb), candidates: [.smb]), event: .mountFinished(.smb, .failed(.timedOut)))
        #expect(next.state == .connecting)
        #expect(next.lastFailure == .timedOut)
        #expect(effects == [.scheduleRetry(after: .seconds(1), generation: 1)])
    }

    @Test func row08_mountPointFailureNeedsAttention() {
        let (next, effects) = transition(.connecting(.mounting(.smb)), event: .mountFinished(.smb, .failed(.mountPointNotEmpty(entryCount: 1))))
        #expect(next.state == .needsAttention(.mountPointNotEmpty(entryCount: 1)))
        #expect(effects == [.notifyUser(.mountPointNotEmpty(entryCount: 1))])
    }

    @Test func row09_pendingUploadsSwitchToUploadingWithFasterPolling() {
        let (next, effects) = transition(.mounted(.smb), event: .transferActivityChanged(TransferActivity(uploadsQueued: 2)))
        #expect(next.state == .uploading)
        #expect(next.drainOwner == .smb)
        #expect(next.pendingUploadCount == 2)
        #expect(effects == [.startActivityPolling(interval: ActivityPolling.uploadingInterval)])
    }

    @Test func row10_twoIdleSamplesReturnToConnectedOnSameRoute() {
        let uploading = Snapshot.mounted(.webDAV, state: .uploading, drainOwner: .webDAV, pendingUploadCount: 1)
        let (afterOne, firstEffects) = transition(uploading, event: .transferActivityChanged(.idle))
        #expect(afterOne.state == .uploading)
        #expect(afterOne.drainOwner == .webDAV)
        #expect(firstEffects.isEmpty)

        let (afterTwo, secondEffects) = transition(afterOne, event: .transferActivityChanged(.idle))
        #expect(afterTwo.state == .connected(.webDAV))
        #expect(afterTwo.drainOwner == nil)
        #expect(secondEffects == [.startActivityPolling(interval: ActivityPolling.idleInterval)])
    }

    @Test(arguments: [ConnectionState.connected(.smb), .uploading])
    func row11_uploadErrorsNeedAttentionButKeepMount(state: ConnectionState) {
        let snapshot = Snapshot.mounted(.smb, state: state)
        let (next, effects) = transition(snapshot, event: .transferActivityChanged(TransferActivity(erroredFiles: 3)))
        #expect(next.state == .needsAttention(.uploadErrors(.smb, erroredFiles: 3)))
        #expect(next.activeRoute == .smb)
        #expect(next.drainOwner == .smb)
        #expect(effects == [.notifyUser(.uploadErrors(.smb, erroredFiles: 3))])
    }

    @Test func row12_abnormalEngineExitRetriesLastRoute() {
        let (next, effects) = transition(.mounted(.smb), event: .engineExited(EngineExit(route: .smb, isAbnormal: true)))
        #expect(next.state == .connecting)
        #expect(next.activeRoute == nil)
        #expect(next.lastGoodRoute == .smb)
        #expect(next.drainOwner == nil)
        #expect(effects == [.stopActivityPolling, .scheduleRetry(after: .seconds(1), generation: 1)])
    }

    @Test func row12_engineExitDuringUploadPinsDrainOwner() {
        let uploading = Snapshot.mounted(.webDAV, state: .uploading, pendingUploadCount: 4)
        let (next, _) = transition(uploading, event: .engineExited(EngineExit(route: .webDAV, isAbnormal: true)))
        #expect(next.drainOwner == .webDAV)
    }

    @Test func row12_requestedEngineExitIsIgnored() {
        let mounted = Snapshot.mounted(.smb)
        let (next, effects) = transition(mounted, event: .engineExited(EngineExit(route: .smb, isAbnormal: false)))
        #expect(next == mounted)
        #expect(effects.isEmpty)
    }

    @Test(arguments: [
        Snapshot(),
        .connecting(.evaluatingHealth),
        .mounted(.smb),
        .mounted(.webDAV, state: .uploading, drainOwner: .webDAV),
        Snapshot(state: .needsAttention(.rcloneMissing), intent: .stayConnected),
    ])
    func row13_willSleepSuspendsWithoutChangingState(snapshot: Snapshot) {
        let (next, effects) = transition(snapshot, event: .systemWillSleep)
        #expect(next.state == snapshot.state)
        #expect(next.activeRoute == snapshot.activeRoute)
        #expect(next.isSuspended)
        #expect(effects == [.cancelRetry, .stopActivityPolling])
    }

    @Test func row14_didWakeAloneChangesNothing() {
        var suspended = Snapshot.mounted(.smb)
        suspended.isSuspended = true
        let (next, effects) = transition(suspended, event: .systemDidWake)
        #expect(next == suspended)
        #expect(effects.isEmpty)
    }

    @Test func row15_wakeSettledChecksMountedRouteFirst() {
        var suspended = Snapshot.mounted(.smb)
        suspended.isSuspended = true
        let (awake, effects) = transition(suspended, event: .wakeSettled)
        #expect(!awake.isSuspended)
        #expect(awake.operation == .probing(.smb))
        #expect(effects == [.cancelRetry, .probe(.smb)])

        let (failing, failureEffects) = transition(awake, event: .probeFinished(.smb, .unreachable))
        #expect(failing.state == .connecting)
        #expect(failing.activeRoute == .smb)
        #expect(failureEffects == [.scheduleRetry(after: .seconds(1), generation: failing.retry.generation)])
    }

    @Test func row16_idleAutomaticMountLeavesUnreachableRouteViaIdleUnmount() {
        let probing = Snapshot.mounted(.smb, routeFailureStreak: 1, operation: .probing(.smb))
        let (unmounting, effects) = transition(probing, event: .probeFinished(.smb, .unreachable))
        #expect(unmounting.state == .connecting)
        #expect(unmounting.operation == .unmounting(.switchRoute(to: .webDAV)))
        #expect(effects == [.unmountIfIdle])

        let (switching, switchEffects) = transition(unmounting, event: .unmountFinished(.unmounted))
        #expect(switching.activeRoute == nil)
        #expect(switchEffects == [.stopActivityPolling, .probe(.webDAV)])
    }

    @Test func row17_unsentChangesKeepEngineAndWaitForOrigin() {
        let probing = Snapshot.mounted(.smb, state: .uploading, drainOwner: .smb, pendingUploadCount: 3, routeFailureStreak: 1, operation: .probing(.smb))
        let (next, effects) = transition(probing, event: .probeFinished(.smb, .unreachable))
        let reason = AttentionReason.unsentChangesAwaitingOrigin(.smb, pendingFiles: 3)
        #expect(next.state == .needsAttention(reason))
        #expect(next.activeRoute == .smb)
        #expect(effects == [.notifyUser(reason), .scheduleRetry(after: .seconds(300), generation: next.retry.generation)])
    }

    @Test func row18_disconnectRequestAsksForIdleUnmount() {
        let (next, effects) = transition(.mounted(.smb), event: .userRequestedDisconnect)
        #expect(next.intent == .stayDisconnected)
        #expect(next.operation == .unmounting(.disconnect))
        #expect(effects == [.cancelRetry, .unmountIfIdle])
    }

    @Test(arguments: [BusyCause.openFiles, .pendingUploads, .volumeBusy])
    func row19_refusedUnmountKeepsMountAndExplains(cause: BusyCause) {
        let (unmounting, _) = transition(.mounted(.smb), event: .userRequestedDisconnect)
        let (next, effects) = transition(unmounting, event: .unmountFinished(.refused(UnmountRefusal(cause: cause))))
        #expect(next.state == .needsAttention(.unmountRefusedBusy(cause)))
        #expect(next.activeRoute == .smb)
        #expect(effects == [.notifyUser(.unmountRefusedBusy(cause))])
    }

    @Test func row20_successfulUnmountDisconnects() {
        let (unmounting, _) = transition(.mounted(.smb), event: .userRequestedDisconnect)
        let (next, effects) = transition(unmounting, event: .unmountFinished(.unmounted))
        #expect(next.state == .disconnected)
        #expect(next.intent == .stayDisconnected)
        #expect(next.activeRoute == nil)
        #expect(effects == [.stopActivityPolling])
    }

    @Test func row21_networkReturnReconnectsWhenUserWantsConnection() {
        let waiting = Snapshot(intent: .stayConnected, network: .unavailable)
        let (next, effects) = transition(waiting, event: .networkSettled(Fixture.homeNetwork))
        #expect(next.state == .connecting)
        #expect(next.network == Fixture.homeNetwork)
        #expect(effects == [.cancelRetry, .evaluateHealth])
    }

    @Test func row21_networkChangeIgnoredAfterUserDisconnected() {
        let (next, effects) = transition(Snapshot(), event: .networkSettled(Fixture.homeNetwork))
        #expect(next.state == .disconnected)
        #expect(next.network == Fixture.homeNetwork)
        #expect(effects.isEmpty)
    }

    @Test func row21_networkLossKeepsWaitingDisconnected() {
        let (next, effects) = transition(Snapshot(intent: .stayConnected), event: .networkSettled(.unavailable))
        #expect(next.state == .disconnected)
        #expect(effects.filter(\.isEngineWork).isEmpty)
    }

    @Test func row22_retryBeyondLimitNeedsAttention() {
        let exhausted = Snapshot(state: .connecting, intent: .stayConnected, retry: RetryProgress(attempt: 7, generation: 4), lastFailure: .unreachable)
        let (next, effects) = transition(exhausted, event: .retryTimerFired(generation: 4))
        #expect(next.state == .needsAttention(.retriesExhausted(lastFailure: .unreachable)))
        #expect(effects == [.notifyUser(.retriesExhausted(lastFailure: .unreachable))])
    }

    @Test func row22_retryWithinLimitProbesAgain() {
        let waiting = Snapshot(state: .connecting, intent: .stayConnected, lastGoodRoute: .webDAV, retry: RetryProgress(attempt: 3, generation: 4))
        let (next, effects) = transition(waiting, event: .retryTimerFired(generation: 4))
        #expect(next.operation == .probing(.smb))
        #expect(next.candidates == [.smb, .webDAV])
        #expect(effects == [.probe(.smb)])
    }

    @Test func row22_staleGenerationIsDiscarded() {
        let waiting = Snapshot(state: .connecting, intent: .stayConnected, retry: RetryProgress(attempt: 1, generation: 4))
        let (next, effects) = transition(waiting, event: .retryTimerFired(generation: 3))
        #expect(next == waiting)
        #expect(effects.isEmpty)
    }

    @Test func row23_userRetryRestartsWithFreshAttempts() {
        let stuck = Snapshot(state: .needsAttention(.retriesExhausted(lastFailure: .unreachable)), intent: .stayConnected, retry: RetryProgress(attempt: 6, generation: 9))
        let (next, effects) = transition(stuck, event: .userRequestedRetry)
        #expect(next.state == .connecting)
        #expect(next.retry.attempt == 0)
        #expect(next.operation == .evaluatingHealth)
        #expect(effects == [.cancelRetry, .evaluateHealth])
    }

    @Test func row23_userRetryReverifiesAKeptMount() {
        let busy = Snapshot.mounted(.smb, state: .needsAttention(.unmountRefusedBusy(.openFiles)))
        let (next, effects) = transition(busy, event: .userRequestedRetry)
        #expect(effects == [.cancelRetry, .probe(.smb)])
        let (verified, _) = transition(next, event: .probeFinished(.smb, .ok))
        #expect(verified.state == .connected(.smb))
    }
}
