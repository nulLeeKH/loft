import Foundation

/// The user-adjustable timings. Every value is clamped to a safe range on creation, on assignment
/// and when decoded, so a hand-edited settings file can never produce a hot loop or a stalled retry.
/// Moving back to a better route is driven by events, not a timer, so a `promotionCheckIntervalSeconds`
/// left in settings saved by an older version is ignored.
public struct TimingPolicy: Sendable, Equatable, Codable {
    public static let networkDebounceRange = 1...30
    public static let wakeDebounceRange = 1...30
    public static let retryInitialDelayRange = 1...60
    public static let retryMaxDelayRange = 10...600
    public static let maxRetryAttemptsRange = 1...20

    public var networkDebounceSeconds: Int {
        didSet { networkDebounceSeconds = networkDebounceSeconds.clamped(to: Self.networkDebounceRange) }
    }
    public var wakeDebounceSeconds: Int {
        didSet { wakeDebounceSeconds = wakeDebounceSeconds.clamped(to: Self.wakeDebounceRange) }
    }
    public var retryInitialDelaySeconds: Int {
        didSet { retryInitialDelaySeconds = retryInitialDelaySeconds.clamped(to: Self.retryInitialDelayRange) }
    }
    public var retryMaxDelaySeconds: Int {
        didSet { retryMaxDelaySeconds = retryMaxDelaySeconds.clamped(to: Self.retryMaxDelayRange) }
    }
    public var maxRetryAttempts: Int {
        didSet { maxRetryAttempts = maxRetryAttempts.clamped(to: Self.maxRetryAttemptsRange) }
    }

    public init(
        networkDebounceSeconds: Int = 2,
        wakeDebounceSeconds: Int = 3,
        retryInitialDelaySeconds: Int = 2,
        retryMaxDelaySeconds: Int = 60,
        maxRetryAttempts: Int = 5
    ) {
        self.networkDebounceSeconds = networkDebounceSeconds.clamped(to: Self.networkDebounceRange)
        self.wakeDebounceSeconds = wakeDebounceSeconds.clamped(to: Self.wakeDebounceRange)
        self.retryInitialDelaySeconds = retryInitialDelaySeconds.clamped(to: Self.retryInitialDelayRange)
        self.retryMaxDelaySeconds = retryMaxDelaySeconds.clamped(to: Self.retryMaxDelayRange)
        self.maxRetryAttempts = maxRetryAttempts.clamped(to: Self.maxRetryAttemptsRange)
    }

    public static let standard = TimingPolicy()

    private enum CodingKeys: String, CodingKey {
        case networkDebounceSeconds, wakeDebounceSeconds, retryInitialDelaySeconds
        case retryMaxDelaySeconds, maxRetryAttempts
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let standard = Self.standard
        func value(_ key: CodingKeys, _ fallback: Int) throws -> Int {
            try container.decodeIfPresent(Int.self, forKey: key) ?? fallback
        }
        self.init(
            networkDebounceSeconds: try value(.networkDebounceSeconds, standard.networkDebounceSeconds),
            wakeDebounceSeconds: try value(.wakeDebounceSeconds, standard.wakeDebounceSeconds),
            retryInitialDelaySeconds: try value(.retryInitialDelaySeconds, standard.retryInitialDelaySeconds),
            retryMaxDelaySeconds: try value(.retryMaxDelaySeconds, standard.retryMaxDelaySeconds),
            maxRetryAttempts: try value(.maxRetryAttempts, standard.maxRetryAttempts)
        )
    }

    public var retryPolicy: RetryPolicy {
        RetryPolicy(
            initialDelay: .seconds(retryInitialDelaySeconds),
            maximumDelay: .seconds(max(retryMaxDelaySeconds, retryInitialDelaySeconds)),
            maximumAttempts: maxRetryAttempts
        )
    }

    public var settleDelays: SettleDelays {
        SettleDelays(network: .seconds(networkDebounceSeconds), wake: .seconds(wakeDebounceSeconds))
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
