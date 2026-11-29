import Foundation
import Testing
@testable import LOFTCore

/// The user's route list is the only source of priority: any protocol mix, any order, any count.
@Suite("User-ordered routes")
struct RoutePriorityTests {
    static let office = RouteID(rawValue: "smb-office")!
    static let vpn = RouteID(rawValue: "smb-vpn")!

    static func routes(_ list: [(RouteID, MountProtocol)]) -> [Route] {
        list.map { Route(id: $0.0, mountProtocol: $0.1) }
    }

    static let threeRoutes = routes([(office, .smb), (vpn, .smb), (.webDAV, .webDAV)])

    static func healthy(_ snapshot: Snapshot) -> (Snapshot, [Effect]) {
        transition(snapshot, event: .healthEvaluated(HealthReport(verdict: .healthy)))
    }

    // MARK: - Connecting

    @Test func webDAVOnlyDiskConnectsOverWebDAV() {
        var snapshot = Snapshot.connecting(.evaluatingHealth)
        snapshot.configuredRoutes = [.legacyWebDAV]
        let (probing, effects) = Self.healthy(snapshot)
        #expect(probing.candidates == [.webDAV])
        #expect(effects == [.probe(.webDAV)])

        let (mounted, _) = run(probing, .probeFinished(.webDAV, .ok), .mountFinished(.webDAV, .mounted))
        #expect(mounted.state == .connected(.webDAV))
        #expect(mounted.activeRoute == .webDAV)
    }

    @Test func webDAVFirstPriorityProbesWebDAVBeforeSMB() {
        var snapshot = Snapshot.connecting(.evaluatingHealth)
        snapshot.configuredRoutes = [.legacyWebDAV, .legacySMB]
        let (probing, effects) = Self.healthy(snapshot)
        #expect(probing.candidates == [.webDAV, .smb])
        #expect(effects == [.probe(.webDAV)])

        let (fallback, fallbackEffects) = transition(probing, event: .probeFinished(.webDAV, .unreachable))
        #expect(fallback.operation == .probing(.smb))
        #expect(fallbackEffects == [.probe(.smb)])
    }

    @Test func severalRoutesOfOneProtocolAreTriedInOrder() {
        var snapshot = Snapshot.connecting(.evaluatingHealth)
        snapshot.configuredRoutes = Self.threeRoutes
        let (probing, _) = Self.healthy(snapshot)
        #expect(probing.candidates == [Self.office, Self.vpn, .webDAV])

        let (second, _) = transition(probing, event: .probeFinished(Self.office, .unreachable))
        let (mounted, _) = run(second, .probeFinished(Self.vpn, .ok), .mountFinished(Self.vpn, .mounted))
        #expect(mounted.activeRoute == Self.vpn)
        #expect(mounted.state == .connected(.smb))
    }

    @Test func connectingAlwaysStartsFromTheTopOfTheUsersList() {
        var snapshot = Snapshot.connecting(.evaluatingHealth, lastGoodRoute: .webDAV)
        snapshot.configuredRoutes = Self.threeRoutes
        let (probing, effects) = Self.healthy(snapshot)
        #expect(probing.candidates == [Self.office, Self.vpn, .webDAV])
        #expect(effects == [.probe(Self.office)])
    }

    @Test func pinnedRouteIsTheOnlyCandidate() {
        var snapshot = Snapshot.connecting(.evaluatingHealth, mode: .pinned(Self.vpn), lastGoodRoute: Self.office)
        snapshot.configuredRoutes = Self.threeRoutes
        let (probing, effects) = Self.healthy(snapshot)
        #expect(probing.candidates == [Self.vpn])
        #expect(effects == [.probe(Self.vpn)])
    }

    @Test func profileModePinnedToARemovedRouteFallsBackToAutomatic() {
        let profile = Fixture.profile(routes: [Fixture.smbRoute], mode: .pinned(.webDAV))
        #expect(profile.effectiveModePreference == .automatic)
        #expect(Snapshot(profile: profile, lastGoodRoute: nil).mode == .automatic)
    }

    // MARK: - Promotion

    @Test func mountingBelowTheBestRouteSchedulesNoPeriodicCheck() {
        var snapshot = Snapshot.connecting(.mounting(.webDAV))
        snapshot.configuredRoutes = Self.threeRoutes
        let (mounted, effects) = transition(snapshot, event: .mountFinished(.webDAV, .mounted))
        #expect(mounted.state == .connected(.webDAV))
        #expect(effects.compactMap(\.scheduledDelay).isEmpty)
        #expect(!mounted.priorityCheckPending)
        #expect(mounted.retry.attempt == 0)
    }

    @Test func healthyMountedProbeWithoutATriggerStaysPut() {
        var mounted = Snapshot.mounted(.webDAV, operation: .probing(.webDAV))
        mounted.configuredRoutes = Self.threeRoutes
        let (next, effects) = transition(mounted, event: .probeFinished(.webDAV, .ok))
        #expect(next.operation == nil)
        #expect(!effects.contains { $0.isEngineWork })
        #expect(effects.compactMap(\.scheduledDelay).isEmpty)
    }

    @Test(arguments: [ConnectionEvent.networkSettled(Fixture.offsiteNetwork), .wakeSettled, .userRequestedRetry])
    func eachTriggerChecksTheMountedRouteThenOnlyBetterRoutes(trigger: ConnectionEvent) {
        var mounted = Snapshot.mounted(.webDAV)
        mounted.configuredRoutes = Self.threeRoutes + Self.routes([(RouteID(rawValue: "ftp-lower")!, .ftp)])
        if trigger == .wakeSettled { mounted.isSuspended = true }
        let (checking, checkEffects) = transition(mounted, event: trigger)
        #expect(checking.priorityCheckPending)
        #expect(checkEffects.last == .probe(.webDAV))

        let (probingBest, bestEffects) = transition(checking, event: .probeFinished(.webDAV, .ok))
        #expect(!probingBest.priorityCheckPending)
        #expect(probingBest.candidates == [Self.office, Self.vpn])
        #expect(bestEffects.last == .probe(Self.office))
    }

    @Test func promotionWalksDownTheBetterRoutesUntilOneAnswers() {
        var mounted = Snapshot.mounted(.webDAV, operation: .probing(.webDAV))
        mounted.configuredRoutes = Self.threeRoutes
        mounted.priorityCheckPending = true

        let (probingBest, bestEffects) = transition(mounted, event: .probeFinished(.webDAV, .ok))
        #expect(probingBest.candidates == [Self.office, Self.vpn])
        #expect(bestEffects.last == .probe(Self.office))

        let (probingNext, nextEffects) = transition(probingBest, event: .probeFinished(Self.office, .unreachable))
        #expect(nextEffects == [.probe(Self.vpn)])

        let (promoting, promoteEffects) = transition(probingNext, event: .probeFinished(Self.vpn, .ok))
        #expect(promoting.operation == .unmounting(.promotion(to: Self.vpn)))
        #expect(promoteEffects == [.unmountIfIdle])

        let (remounting, _) = transition(promoting, event: .unmountFinished(.unmounted))
        #expect(remounting.operation == .probing(Self.vpn))
    }

    @Test func noBetterRouteAnsweringStaysWithoutReArming() {
        var mounted = Snapshot.mounted(.webDAV, operation: .probing(Self.vpn))
        mounted.configuredRoutes = Self.threeRoutes
        mounted.candidates = [Self.vpn]
        let (stayed, effects) = transition(mounted, event: .probeFinished(Self.vpn, .unreachable))
        #expect(stayed.activeRoute == .webDAV)
        #expect(stayed.state == .connected(.webDAV))
        #expect(stayed.candidates.isEmpty)
        #expect(effects.isEmpty)
    }

    @Test func busyDiskDefersTheCheckUntilUploadsFinish() {
        var uploading = Snapshot.mounted(.webDAV, state: .uploading, drainOwner: .webDAV, pendingUploadCount: 4)
        uploading.configuredRoutes = [.legacySMB, .legacyWebDAV]

        let (checking, _) = transition(uploading, event: .networkSettled(Fixture.homeNetwork))
        let (waiting, waitEffects) = transition(checking, event: .probeFinished(.webDAV, .ok))
        #expect(waiting.state == .uploading)
        #expect(waiting.activeRoute == .webDAV)
        #expect(waiting.priorityCheckPending)
        #expect(!waitEffects.contains(.probe(.smb)))
        #expect(!waitEffects.contains(.unmountIfIdle))
        #expect(waitEffects.compactMap(\.scheduledDelay).isEmpty)

        let (firstIdle, firstIdleEffects) = transition(waiting, event: .transferActivityChanged(.idle))
        #expect(firstIdle.state == .uploading)
        #expect(!firstIdleEffects.contains(.probe(.smb)))

        let (idle, idleEffects) = transition(firstIdle, event: .transferActivityChanged(.idle))
        #expect(idle.state == .connected(.webDAV))
        #expect(!idle.priorityCheckPending)
        #expect(idle.operation == .probing(.smb))
        #expect(idleEffects.last == .probe(.smb))
    }

    @Test func uploadStartingDuringTheCheckAbandonsPromotion() {
        var probing = Snapshot.mounted(.webDAV, operation: .probing(.smb))
        probing.configuredRoutes = [.legacySMB, .legacyWebDAV]
        probing.candidates = [.smb]
        probing.drainOwner = .webDAV
        probing.state = .uploading
        let (next, effects) = transition(probing, event: .probeFinished(.smb, .ok))
        #expect(next.activeRoute == .webDAV)
        #expect(next.priorityCheckPending)
        #expect(!effects.contains(.unmountIfIdle))
    }

    @Test func idleWithoutAPendingCheckProbesNothing() {
        var uploading = Snapshot.mounted(.webDAV, state: .uploading, drainOwner: .webDAV, pendingUploadCount: 1)
        uploading.configuredRoutes = [.legacySMB, .legacyWebDAV]
        uploading.idleActivityStreak = 1
        let (idle, effects) = transition(uploading, event: .transferActivityChanged(.idle))
        #expect(idle.state == .connected(.webDAV))
        #expect(!effects.contains { $0.isEngineWork })
    }

    @Test func busyPromotionRefusalWaitsForIdle() {
        var promoting = Snapshot.mounted(.webDAV, operation: .unmounting(.promotion(to: .smb)))
        promoting.configuredRoutes = [.legacySMB, .legacyWebDAV]
        let (next, effects) = transition(promoting, event: .unmountFinished(.refused(UnmountRefusal(cause: .pendingUploads))))
        #expect(next.activeRoute == .webDAV)
        #expect(next.state == .uploading)
        #expect(next.priorityCheckPending)
        #expect(effects.compactMap(\.scheduledDelay).isEmpty)
    }

    @Test func connectionLossRetriesFromTheTopOfTheList() {
        var mounted = Snapshot.mounted(Self.vpn)
        mounted.configuredRoutes = Self.threeRoutes
        let (lost, _) = transition(mounted, event: .engineExited(EngineExit(route: Self.vpn, isAbnormal: true)))
        #expect(lost.activeRoute == nil)
        let (retrying, _) = transition(lost, event: .retryTimerFired(generation: lost.retry.generation))
        #expect(retrying.candidates == [Self.office, Self.vpn, .webDAV])
        #expect(retrying.operation == .probing(Self.office))
    }

    @Test func disconnectDropsAPendingCheck() {
        var mounted = Snapshot.mounted(.webDAV, state: .uploading, drainOwner: .webDAV)
        mounted.priorityCheckPending = true
        let (next, _) = transition(mounted, event: .userRequestedDisconnect)
        #expect(!next.priorityCheckPending)
    }

    @Test func mountedOnTheBestRouteSchedulesNothing() {
        var mounted = Snapshot.mounted(.smb, operation: .probing(.smb))
        mounted.priorityCheckPending = true
        let (_, effects) = transition(mounted, event: .probeFinished(.smb, .ok))
        #expect(effects.compactMap(\.scheduledDelay).isEmpty)
        #expect(!effects.contains { $0.isEngineWork })
    }

    @Test func pinnedModeNeverPromotes() {
        var mounted = Snapshot.mounted(.webDAV, mode: .webDAVOnly, operation: .probing(.webDAV))
        mounted.configuredRoutes = [.legacySMB, .legacyWebDAV]
        mounted.priorityCheckPending = true
        let (_, effects) = transition(mounted, event: .probeFinished(.webDAV, .ok))
        #expect(!effects.contains(.probe(.smb)))
        #expect(effects.compactMap(\.scheduledDelay).isEmpty)
    }

    @Test func switchingBackToAutomaticLooksForABetterRouteAtOnce() {
        let pinned = Snapshot.mounted(.webDAV, mode: .webDAVOnly)
        let (next, effects) = transition(pinned, event: .userChangedMode(.automatic))
        #expect(next.mode == .automatic)
        #expect(next.operation == .probing(.smb))
        #expect(effects.last == .probe(.smb))
    }

    @Test func retryTimerProbesTheMountedRouteFirst() {
        var mounted = Snapshot.mounted(.webDAV)
        mounted.retry.generation = 3
        let (next, effects) = transition(mounted, event: .retryTimerFired(generation: 3))
        #expect(next.operation == .probing(.webDAV))
        #expect(effects == [.probe(.webDAV)])
    }

    // MARK: - Unsent changes

    @Test func unsentChangesOfARemovedRouteStillPinRecovery() {
        let removed = RouteID(rawValue: "webdav-old")!
        let report = HealthReport(verdict: .healthy, pendingUploads: [removed: PendingUploads(dirtyFiles: 2)])
        let (next, effects) = transition(.connecting(.evaluatingHealth), event: .healthEvaluated(report))
        #expect(next.drainOwner == removed)
        #expect(next.candidates == [removed])
        #expect(effects == [.probe(removed)])
    }

    @Test func configuredRoutesWinWhenSeveralCachesAreDirty() {
        var snapshot = Snapshot.connecting(.evaluatingHealth)
        snapshot.configuredRoutes = [.legacyWebDAV, .legacySMB]
        let pending: [RouteID: PendingUploads] = [.smb: PendingUploads(dirtyFiles: 1), .webDAV: PendingUploads(dirtyFiles: 1)]
        let (next, _) = transition(snapshot, event: .healthEvaluated(HealthReport(verdict: .healthy, pendingUploads: pending)))
        #expect(next.drainOwner == .webDAV)
    }

    // MARK: - Actor

    @Test func machineNeverPollsForABetterRoute() async {
        let harness = Harness()
        harness.engine.setReachable([.webDAV])
        await harness.machine.start(autoConnect: true)
        #expect(await harness.snapshot.activeRoute == .webDAV)

        harness.engine.setReachable([.smb, .webDAV])
        harness.clock.advance(by: .seconds(3_600))
        await letBackgroundTasksRun()
        #expect(await harness.snapshot.activeRoute == .webDAV)
    }

    @Test func machineMovesUpOnANetworkChange() async {
        let harness = Harness()
        harness.engine.setReachable([.webDAV])
        await harness.machine.start(autoConnect: true)
        #expect(await harness.snapshot.activeRoute == .webDAV)

        harness.engine.setReachable([.smb, .webDAV])
        await harness.machine.networkChanged(Fixture.homeNetwork)
        harness.clock.advance(by: SettleDelays.standard.network)
        #expect(await harness.waitFor { $0.activeRoute == .smb && $0.state == .connected(.smb) })
    }

    @Test func machineStaysPutWhileUploadingAndMovesUpOnceIdle() async {
        let harness = Harness()
        harness.engine.setReachable([.webDAV])
        await harness.machine.start(autoConnect: true)
        #expect(await harness.snapshot.activeRoute == .webDAV)

        harness.engine.setActivity(TransferActivity(uploadsInProgress: 1))
        harness.clock.advance(by: ActivityPolling.idleInterval)
        #expect(await harness.waitFor { $0.state == .uploading })

        let callsBefore = harness.engine.calls.count
        harness.engine.setReachable([.smb, .webDAV])
        await harness.machine.networkChanged(Fixture.homeNetwork)
        harness.clock.advance(by: SettleDelays.standard.network)
        #expect(await harness.waitFor { $0.priorityCheckPending && $0.operation == nil })
        #expect(await harness.snapshot.activeRoute == .webDAV)
        #expect(Array(harness.engine.calls.dropFirst(callsBefore)) == [.probe(.webDAV)])

        harness.engine.setActivity(.idle)
        harness.clock.advance(by: ActivityPolling.uploadingInterval)
        #expect(await harness.waitFor { $0.idleActivityStreak == 1 })
        harness.clock.advance(by: ActivityPolling.uploadingInterval)
        #expect(await harness.waitFor { $0.activeRoute == .smb && $0.state == .connected(.smb) })
        #expect(harness.engine.maximumConcurrentProbes == 1)
    }

    @Test func machineProbesRoutesOneAtATime() async {
        let harness = Harness()
        harness.engine.setReachable([.webDAV])
        await harness.machine.start(autoConnect: true)
        #expect(await harness.snapshot.activeRoute == .webDAV)
        #expect(harness.engine.maximumConcurrentProbes == 1)
    }

    @Test func appliedTimingChangesTheNetworkDebounce() async {
        let harness = Harness()
        await harness.connectOverSMB()
        await harness.machine.apply(TimingPolicy(networkDebounceSeconds: 10))
        let callsBefore = harness.engine.calls.count

        await harness.machine.networkChanged(Fixture.offsiteNetwork)
        harness.clock.advance(by: .seconds(9))
        await letBackgroundTasksRun()
        #expect(harness.engine.calls.count == callsBefore)

        harness.clock.advance(by: .seconds(1))
        #expect(await eventually { harness.engine.calls.count > callsBefore })
    }
}

@Suite("TimingPolicy")
struct TimingPolicyTests {
    @Test func defaultsMatchTheFormerHardCodedValues() {
        let timing = TimingPolicy.standard
        #expect(timing.retryPolicy.initialDelay == RetryPolicy.standard.initialDelay)
        #expect(timing.retryPolicy.maximumDelay == RetryPolicy.standard.maximumDelay)
        #expect(timing.retryPolicy.maximumAttempts == RetryPolicy.standard.maximumAttempts)
        #expect(timing.settleDelays == SettleDelays.standard)
    }

    @Test func defaultsRetryAfterOneSecondAndSettleThreeSecondsAfterNetworkOrWake() {
        let timing = TimingPolicy.standard
        #expect(timing.retryInitialDelaySeconds == 1)
        #expect(timing.retryMaxDelaySeconds == 60)
        #expect(timing.maxRetryAttempts == 5)
        #expect(timing.networkDebounceSeconds == 3)
        #expect(timing.wakeDebounceSeconds == 3)
        #expect(RetryPolicy.standard.initialDelay == .seconds(1))
        #expect(SettleDelays.standard == SettleDelays(network: .seconds(3), wake: .seconds(3)))
    }

    @Test func fiveRetriesAreTheDefault() {
        #expect(TimingPolicy.standard.maxRetryAttempts == 5)
        #expect(TimingPolicy.standard.retryPolicy.maximumAttempts == 5)
        #expect(RetryPolicy.standard.maximumAttempts == 5)
    }

    @Test func initialiserClampsEveryValue() {
        let low = TimingPolicy(
            networkDebounceSeconds: 0, wakeDebounceSeconds: -5, retryInitialDelaySeconds: 0,
            retryMaxDelaySeconds: 1, maxRetryAttempts: 0
        )
        #expect(low == TimingPolicy(
            networkDebounceSeconds: 1, wakeDebounceSeconds: 1, retryInitialDelaySeconds: 1,
            retryMaxDelaySeconds: 10, maxRetryAttempts: 1
        ))

        let high = TimingPolicy(
            networkDebounceSeconds: 99, wakeDebounceSeconds: 99, retryInitialDelaySeconds: 999,
            retryMaxDelaySeconds: 9_999, maxRetryAttempts: 99
        )
        #expect(high.networkDebounceSeconds == 30)
        #expect(high.wakeDebounceSeconds == 30)
        #expect(high.retryInitialDelaySeconds == 60)
        #expect(high.retryMaxDelaySeconds == 600)
        #expect(high.maxRetryAttempts == 20)
    }

    @Test func assignmentClampsToo() {
        var timing = TimingPolicy()
        timing.retryInitialDelaySeconds = 0
        timing.maxRetryAttempts = 1_000
        #expect(timing.retryInitialDelaySeconds == 1)
        #expect(timing.maxRetryAttempts == 20)
    }

    @Test func decodingClampsAndFillsMissingValues() throws {
        let json = Data(#"{"retryInitialDelaySeconds":0,"maxRetryAttempts":100000}"#.utf8)
        let timing = try JSONDecoder().decode(TimingPolicy.self, from: json)
        #expect(timing.retryInitialDelaySeconds == 1)
        #expect(timing.maxRetryAttempts == 20)
        #expect(timing.wakeDebounceSeconds == TimingPolicy.standard.wakeDebounceSeconds)
    }

    @Test func maximumDelayNeverUndercutsTheInitialDelay() {
        let timing = TimingPolicy(retryInitialDelaySeconds: 60, retryMaxDelaySeconds: 10)
        #expect(timing.retryPolicy.maximumDelay == .seconds(60))
        #expect(timing.retryPolicy.delay(forAttempt: 3) == .seconds(60))
    }

    @Test func roundTripsThroughJSON() throws {
        let timing = TimingPolicy(networkDebounceSeconds: 5, maxRetryAttempts: 9)
        let encoded = try JSONEncoder().encode(timing)
        #expect(try JSONDecoder().decode(TimingPolicy.self, from: encoded) == timing)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("promotionCheck"))
    }

    @Test func settingsSavedWithThePeriodicCheckStillDecode() throws {
        let json = Data(#"{"networkDebounceSeconds":4,"promotionCheckIntervalSeconds":90}"#.utf8)
        let timing = try JSONDecoder().decode(TimingPolicy.self, from: json)
        #expect(timing == TimingPolicy(networkDebounceSeconds: 4))
    }
}

@Suite("Route model")
struct RouteModelTests {
    @Test func generatedRouteIDsAreUniqueSlugs() {
        var taken: Set<RouteID> = []
        for _ in 0..<50 {
            let id = RouteID.generate(for: .webDAV, avoiding: taken)
            #expect(id.rawValue.hasPrefix("webdav-"))
            #expect(id.rawValue.count <= RouteID.maximumLength)
            #expect(!taken.contains(id))
            taken.insert(id)
        }
    }

    @Test func generatedAccountIDsAreUniqueSlugs() {
        let first = AccountID.generate()
        #expect(AccountID.generate(avoiding: [first]) != first)
        #expect(first.rawValue.count <= AccountID.maximumLength)
    }

    @Test func profileWithPinnedModeRoundTrips() throws {
        let profile = Fixture.profile(routes: [Fixture.webDAVRoute, Fixture.smbRoute], mode: .pinned(.webDAV))
        let decoded = try JSONDecoder().decode(NASProfile.self, from: JSONEncoder().encode(profile))
        #expect(decoded == profile)
        #expect(decoded.configuredRoutes.map(\.id) == [.webDAV, .smb])
    }

    @Test func accountJSONNeverCarriesAPassword() throws {
        let account = StoredAccount(id: Fixture.account, label: "Owner", username: "owner")
        let json = String(decoding: try JSONEncoder().encode(account), as: UTF8.self).lowercased()
        #expect(!json.contains("pass"))
        #expect(json.contains("owner"))
    }
}
