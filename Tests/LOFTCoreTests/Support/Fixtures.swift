import Foundation
@testable import LOFTCore

enum Fixture {
    static let profileID = ProfileID(rawValue: "home-nas")!
    static let homeNetwork = NetworkSnapshot(isAvailable: true, pathSignature: "home-wifi")
    static let offsiteNetwork = NetworkSnapshot(isAvailable: true, pathSignature: "phone-tether")

    static let account = AccountID(rawValue: "account-owner")!
    static let smbRoute = RouteConfig(id: .smb, endpoint: .smb(SMBEndpoint(host: "nas.local", shareRoot: "data")), accountID: account)
    static let webDAVRoute = RouteConfig(
        id: .webDAV,
        endpoint: .webDAV(WebDAVEndpoint(url: URL(string: "https://nas.example.invalid/dav")!, vendor: "other")),
        accountID: account
    )

    static func profile(mode: ModePreference = .automatic, withWebDAV: Bool = true) -> NASProfile {
        profile(routes: withWebDAV ? [smbRoute, webDAVRoute] : [smbRoute], mode: mode)
    }

    static func profile(routes: [RouteConfig], mode: ModePreference = .automatic) -> NASProfile {
        NASProfile(id: profileID, displayName: "Home", routes: routes, folder: "Documents", modePreference: mode)
    }
}

extension ModePreference {
    static let smbOnly = ModePreference.pinned(.smb)
    static let webDAVOnly = ModePreference.pinned(.webDAV)
}

extension RouteID {
    static let legacyPair: [RouteID] = [.smb, .webDAV]

    /// Test shorthand: the legacy identifiers keep their protocol's connected state.
    var connectedState: ConnectionState {
        self == .webDAV ? .connected(.webDAV) : .connected(.smb)
    }
}

extension Snapshot {
    static func mounted(
        _ route: RouteID,
        state: ConnectionState? = nil,
        mode: ModePreference = .automatic,
        drainOwner: RouteID? = nil,
        pendingUploadCount: Int = 0,
        routeFailureStreak: Int = 0,
        operation: EngineOperation? = nil
    ) -> Snapshot {
        Snapshot(
            state: state ?? route.connectedState,
            intent: .stayConnected,
            mode: mode,
            activeRoute: route,
            lastGoodRoute: route,
            drainOwner: drainOwner,
            pendingUploadCount: pendingUploadCount,
            operation: operation,
            routeFailureStreak: routeFailureStreak
        )
    }

    static func connecting(
        _ operation: EngineOperation?,
        candidates: [RouteID] = [],
        mode: ModePreference = .automatic,
        lastGoodRoute: RouteID? = nil
    ) -> Snapshot {
        Snapshot(
            state: .connecting,
            intent: .stayConnected,
            mode: mode,
            lastGoodRoute: lastGoodRoute,
            operation: operation,
            candidates: candidates
        )
    }
}

extension Effect {
    var isEngineWork: Bool {
        switch self {
        case .evaluateHealth, .probe, .mount, .unmountIfIdle: true
        default: false
        }
    }

    var scheduledDelay: Duration? {
        if case .scheduleRetry(let delay, _) = self { delay } else { nil }
    }
}

extension ConnectionEvent {
    var isEngineCompletion: Bool {
        switch self {
        case .healthEvaluated, .probeFinished, .mountFinished, .unmountFinished: true
        default: false
        }
    }
}

func run(_ snapshot: Snapshot, _ events: ConnectionEvent...) -> (Snapshot, [Effect]) {
    var current = snapshot
    var lastEffects: [Effect] = []
    for event in events {
        (current, lastEffects) = transition(current, event: event)
    }
    return (current, lastEffects)
}

/// Polls a condition while background tasks make progress. Real waiting is a few milliseconds at most.
func eventually(timeout: Duration = .seconds(3), _ condition: () async -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return true }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(1))
    }
    return await condition()
}

func letBackgroundTasksRun() async {
    for _ in 0..<50 { await Task.yield() }
    try? await Task.sleep(for: .milliseconds(30))
}

struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
