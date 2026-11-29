import AppKit
import LOFTCore

/// Turns `NSWorkspace` power notifications into state machine events.
public struct SleepWakeObserver: Sendable {
    public init() {}

    public var events: AsyncStream<ConnectionEvent> {
        AsyncStream { continuation in
            let center = NSWorkspace.shared.notificationCenter
            let sleepToken = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in
                continuation.yield(.systemWillSleep)
            }
            let wakeToken = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in
                continuation.yield(.systemDidWake)
            }
            let tokens = ObserverTokens([sleepToken, wakeToken])
            continuation.onTermination = { _ in
                for token in tokens.values { center.removeObserver(token) }
            }
        }
    }

    private final class ObserverTokens: @unchecked Sendable {
        let values: [any NSObjectProtocol]

        init(_ values: [any NSObjectProtocol]) {
            self.values = values
        }
    }
}
