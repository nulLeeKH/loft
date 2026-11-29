import Foundation

public struct RetryPolicy: Sendable, Equatable {
    public var initialDelay: Duration
    public var maximumDelay: Duration
    public var maximumAttempts: Int
    public var jitterRatio: Double
    public var drainReprobeInterval: Duration
    public var consecutiveFailuresBeforeSwitch: Int

    public init(
        initialDelay: Duration = .seconds(1),
        maximumDelay: Duration = .seconds(60),
        maximumAttempts: Int = 5,
        jitterRatio: Double = 0.2,
        drainReprobeInterval: Duration = .seconds(300),
        consecutiveFailuresBeforeSwitch: Int = 2
    ) {
        self.initialDelay = initialDelay
        self.maximumDelay = maximumDelay
        self.maximumAttempts = maximumAttempts
        self.jitterRatio = jitterRatio
        self.drainReprobeInterval = drainReprobeInterval
        self.consecutiveFailuresBeforeSwitch = consecutiveFailuresBeforeSwitch
    }

    public static let standard = RetryPolicy()

    /// Attempts are counted from 1: 1s, 2s, 4s, 8s, 16s, 32s, then capped at 60s.
    public func delay(forAttempt attempt: Int) -> Duration {
        var delay = initialDelay
        for _ in 1..<max(attempt, 1) {
            delay *= 2
            if delay >= maximumDelay { return maximumDelay }
        }
        return min(delay, maximumDelay)
    }

    /// `unitJitter` is a sample in `-1...1`; out-of-range samples are clamped.
    public func jittered(_ delay: Duration, unitJitter: Double) -> Duration {
        let clampedJitter = min(max(unitJitter, -1), 1)
        return delay * (1 + jitterRatio * clampedJitter)
    }

    public func allowsRetry(afterAttempts attempts: Int) -> Bool {
        attempts < maximumAttempts
    }
}

public enum ActivityPolling {
    public static let idleInterval: Duration = .seconds(5)
    public static let uploadingInterval: Duration = .seconds(2)
}
