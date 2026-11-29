import Testing
@testable import LOFTCore

@Suite("ConnectionStateMachine actor")
struct ConnectionStateMachineTests {
    // MARK: - Launch

    @Test func launchConnectsOverPreferredRouteAndPersistsIt() async {
        let harness = Harness()
        await harness.connectOverSMB()

        let snapshot = await harness.snapshot
        #expect(snapshot.state == .connected(.smb))
        #expect(harness.engine.calls == [.probe(.smb), .mount(.smb)])
        #expect(harness.persistedRoutes.all == [.smb])
    }

    @Test func launchReportsHealthProblemsWithoutTouchingTheEngine() async {
        let harness = Harness()
        var facts = HealthFacts.healthy
        facts.rcloneVersion = nil
        harness.health.setFacts(facts)

        await harness.machine.start(autoConnect: true)

        #expect(await harness.snapshot.state == .needsAttention(.rcloneMissing))
        #expect(harness.engine.calls.isEmpty)
        var notifications = harness.machine.notifications.makeAsyncIterator()
        #expect(await notifications.next() == .rcloneMissing)
    }

    @Test func missingKeychainSecretIsReportedFromCredentialStore() async throws {
        let harness = Harness()
        try await harness.credentials.deleteConfigSecret(for: Fixture.profileID)
        await harness.machine.start(autoConnect: true)
        #expect(await harness.snapshot.state == .needsAttention(.credentialsMissing))
    }

    @Test func snapshotStreamPublishesLatestState() async {
        let harness = Harness()
        await harness.connectOverSMB()
        var updates = harness.machine.snapshots.makeAsyncIterator()
        #expect(await updates.next()?.state == .connected(.smb))
    }

    // MARK: - Debounce (I1)

    @Test func I1_fiveRapidNetworkChangesSettleOnce() async {
        let harness = Harness()
        await harness.connectOverSMB()
        let probesBefore = harness.engine.calls.count

        for index in 1...5 {
            let change = NetworkSnapshot(isAvailable: true, pathSignature: "flap-\(index)")
            harness.network.emit(change)
            #expect(await eventually { await harness.machine.latestNetwork == change })
            if index < 5 { harness.clock.advance(by: .seconds(1)) }
        }
        await letBackgroundTasksRun()
        #expect(harness.callsAfter(probesBefore).isEmpty)

        harness.clock.advance(by: .milliseconds(2_999))
        await letBackgroundTasksRun()
        #expect(harness.callsAfter(probesBefore).isEmpty)

        harness.clock.advance(by: .milliseconds(1))
        #expect(await harness.waitFor { $0.network.pathSignature == "flap-5" })
        await letBackgroundTasksRun()
        #expect(harness.callsAfter(probesBefore) == [.probe(.smb)])
    }

    // MARK: - Sleep and stale timers

    @Test func willSleepCancelsPendingTimersAndWakeRecovers() async {
        let harness = Harness()
        await harness.connectOverSMB()
        harness.engine.crash()
        #expect(await harness.waitFor { $0.state == .connecting && $0.retry.attempt == 1 })
        await harness.machine.networkChanged(Fixture.offsiteNetwork)
        let callsBeforeSleep = harness.engine.calls.count

        await harness.machine.systemWillSleep()
        harness.clock.advance(by: .seconds(600))
        await letBackgroundTasksRun()

        #expect(harness.callsAfter(callsBeforeSleep).isEmpty)
        #expect(await harness.snapshot.isSuspended)
        #expect(await harness.snapshot.network == Fixture.homeNetwork)

        await harness.machine.systemDidWake()
        harness.clock.advance(by: .seconds(2))
        await letBackgroundTasksRun()
        #expect(harness.callsAfter(callsBeforeSleep).isEmpty)

        harness.clock.advance(by: .seconds(1))
        #expect(await harness.waitFor { $0.state == .connected(.smb) })
        #expect(await harness.snapshot.isSuspended == false)

        harness.clock.advance(by: .seconds(3))
        #expect(await harness.waitFor { $0.network == Fixture.offsiteNetwork })
    }

    @Test func cancelledGenerationTimerIsIgnored() async {
        let harness = Harness()
        await harness.connectOverSMB()
        harness.engine.crash()
        #expect(await harness.waitFor { $0.retry.attempt == 1 })
        let waiting = await harness.snapshot
        let callsBefore = harness.engine.calls.count

        await harness.machine.send(.retryTimerFired(generation: waiting.retry.generation - 1))

        #expect(await harness.snapshot == waiting)
        #expect(harness.callsAfter(callsBefore).isEmpty)
    }

    @Test func injectedJitterStretchesRetryDelay() async {
        let harness = Harness(unitJitter: 1)
        await harness.connectOverSMB()
        harness.engine.crash()
        #expect(await harness.waitFor { $0.retry.attempt == 1 })
        let callsBefore = harness.engine.calls.count

        harness.clock.advance(by: .seconds(1))
        await letBackgroundTasksRun()
        #expect(harness.callsAfter(callsBefore).isEmpty)

        harness.clock.advance(by: .milliseconds(200))
        #expect(await harness.waitFor { $0.state == .connected(.smb) })
    }

    // MARK: - Acceptance scenarios

    @Test func A3_idleMoveOffsiteSwitchesToWebDAVAfterConfirmedFailure() async {
        let harness = Harness()
        await harness.connectOverSMB()
        let callsBefore = harness.engine.calls.count

        harness.engine.setReachable([.webDAV])
        await harness.machine.networkChanged(Fixture.offsiteNetwork)
        harness.clock.advance(by: .seconds(3))
        #expect(await harness.waitFor { $0.routeFailureStreak == 1 && $0.operation == nil })
        #expect(await harness.snapshot.activeRoute == .smb)

        harness.clock.advance(by: .seconds(2))
        #expect(await harness.waitFor { $0.state == .connected(.webDAV) })

        #expect(harness.callsAfter(callsBefore) == [
            .probe(.smb), .probe(.smb), .unmountIfIdle, .probe(.webDAV), .mount(.webDAV),
        ])
        #expect(harness.persistedRoutes.all == [.smb, .webDAV])
        #expect(await harness.snapshot.lastGoodRoute == .webDAV)
    }

    @Test func A4_idleReturnHomePromotesBackToSMB() async {
        let harness = Harness(lastGoodRoute: .webDAV)
        harness.engine.setReachable([.webDAV])
        await harness.machine.start(autoConnect: true)
        #expect(await harness.snapshot.state == .connected(.webDAV))

        harness.engine.setReachable([.smb, .webDAV])
        await harness.machine.networkChanged(Fixture.homeNetwork)
        harness.clock.advance(by: .seconds(3))

        #expect(await harness.waitFor { $0.state == .connected(.smb) })
        #expect(harness.engine.mountedRoute == .smb)
    }

    @Test func A5_openFileBlocksSwitchAndRecoversOnReturn() async {
        let harness = Harness()
        await harness.connectOverSMB()
        harness.engine.setBusy(.openFiles)
        harness.engine.setReachable([.webDAV])

        await harness.machine.networkChanged(Fixture.offsiteNetwork)
        harness.clock.advance(by: .seconds(3))
        #expect(await harness.waitFor { $0.routeFailureStreak == 1 && $0.operation == nil })
        harness.clock.advance(by: .seconds(2))
        #expect(await harness.waitFor { $0.state == .needsAttention(.unmountRefusedBusy(.openFiles)) })

        #expect(harness.engine.mountedRoute == .smb)
        #expect(!harness.engine.calls.contains(.mount(.webDAV)))

        harness.engine.setBusy(nil)
        harness.engine.setReachable([.smb, .webDAV])
        await harness.machine.networkChanged(Fixture.homeNetwork)
        harness.clock.advance(by: .seconds(3))

        #expect(await harness.waitFor { $0.state == .connected(.smb) })
        #expect(!harness.engine.calls.contains(.mount(.webDAV)))
        #expect(harness.engine.mountedRoute == .smb)
    }

    @Test func A6_A7_uploadInterruptedWaitsForOriginThenDrainsThere() async {
        let harness = Harness()
        await harness.connectOverSMB()

        harness.engine.setActivity(TransferActivity(uploadsInProgress: 1, uploadsQueued: 2))
        harness.clock.advance(by: ActivityPolling.idleInterval)
        #expect(await harness.waitFor { $0.state == .uploading && $0.drainOwner == .smb })

        harness.engine.setReachable([.webDAV])
        await harness.machine.networkChanged(Fixture.offsiteNetwork)
        harness.clock.advance(by: .seconds(3))
        #expect(await harness.waitFor { $0.routeFailureStreak == 1 && $0.operation == nil })
        harness.clock.advance(by: .seconds(2))

        let awaiting = AttentionReason.unsentChangesAwaitingOrigin(.smb, pendingFiles: 3)
        #expect(await harness.waitFor { $0.state == .needsAttention(awaiting) })
        #expect(!harness.engine.calls.contains(.mount(.webDAV)))
        #expect(!harness.engine.calls.contains(.unmountIfIdle))
        #expect(harness.engine.mountedRoute == .smb)

        harness.engine.setReachable([.smb, .webDAV])
        await harness.machine.networkChanged(Fixture.homeNetwork)
        harness.clock.advance(by: .seconds(3))
        #expect(await harness.waitFor { $0.state == .uploading && $0.drainOwner == .smb })

        harness.engine.setActivity(.idle)
        harness.clock.advance(by: ActivityPolling.uploadingInterval)
        #expect(await harness.waitFor { $0.idleActivityStreak == 1 })
        #expect(await harness.snapshot.drainOwner == .smb)
        harness.clock.advance(by: ActivityPolling.uploadingInterval)
        #expect(await harness.waitFor { $0.state == .connected(.smb) && $0.drainOwner == nil })

        #expect(!harness.engine.calls.contains(.mount(.webDAV)))
        #expect(harness.engine.mountedRoute == .smb)
    }

    @Test func A9_engineCrashRecoversLastRouteAfterBackoff() async {
        let harness = Harness()
        await harness.connectOverSMB()
        let callsBefore = harness.engine.calls.count

        harness.engine.crash()
        #expect(await harness.waitFor { $0.state == .connecting && $0.retry.attempt == 1 })

        harness.clock.advance(by: .seconds(2))
        #expect(await harness.waitFor { $0.state == .connected(.smb) })
        #expect(harness.callsAfter(callsBefore) == [.probe(.smb), .mount(.smb)])
        #expect(await harness.snapshot.retry.attempt == 0)
    }

    @Test func A9_fiveFailedRetriesExhaustRecovery() async {
        let harness = Harness(profile: Fixture.profile(mode: .smbOnly))
        await harness.connectOverSMB()
        let callsBefore = harness.engine.calls.count
        harness.engine.setReachable([])

        harness.engine.crash()
        for attempt in 1...RetryPolicy.standard.maximumAttempts {
            #expect(await harness.waitFor { $0.retry.attempt == attempt && $0.operation == nil })
            harness.clock.advance(by: RetryPolicy.standard.delay(forAttempt: attempt))
        }

        let exhausted = AttentionReason.retriesExhausted(lastFailure: .unreachable)
        #expect(await harness.waitFor { $0.state == .needsAttention(exhausted) })
        #expect(harness.callsAfter(callsBefore) == Array(repeating: .probe(.smb), count: 5))

        harness.clock.advance(by: .seconds(3_600))
        await letBackgroundTasksRun()
        #expect(harness.callsAfter(callsBefore).count == 5)
    }
}
