import Foundation

public enum ConnectionEvent: Sendable, Equatable {
    case appLaunched(autoConnect: Bool)
    case userRequestedConnect
    case userRequestedDisconnect
    case userChangedMode(ModePreference)
    case userRequestedRetry
    case networkSettled(NetworkSnapshot)
    case systemWillSleep
    case systemDidWake
    case wakeSettled
    case engineExited(EngineExit)
    case healthEvaluated(HealthReport)
    case probeFinished(RouteID, ProbeResult)
    case mountFinished(RouteID, MountOutcome)
    case unmountFinished(UnmountOutcome)
    case transferActivityChanged(TransferActivity)
    case retryTimerFired(generation: Int)
}

/// The complete vocabulary of side effects. It deliberately has no forced unmount and no cache deletion.
public enum Effect: Sendable, Equatable {
    case evaluateHealth
    case probe(RouteID)
    case mount(RouteID)
    case unmountIfIdle
    case scheduleRetry(after: Duration, generation: Int)
    case cancelRetry
    case startActivityPolling(interval: Duration)
    case stopActivityPolling
    case persistLastGoodRoute(RouteID)
    case notifyUser(AttentionReason)
}
