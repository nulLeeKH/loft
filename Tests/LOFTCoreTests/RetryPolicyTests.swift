import Testing
@testable import LOFTCore

@Suite("RetryPolicy")
struct RetryPolicyTests {
    let policy = RetryPolicy.standard

    @Test func delaysDoubleFromOneSecondUpToTheCap() {
        let delays = (1...9).map(policy.delay(forAttempt:))
        #expect(delays == [1, 2, 4, 8, 16, 32, 60, 60, 60].map(Duration.seconds))
    }

    @Test func delayNeverExceedsSixtySeconds() {
        for attempt in 1...100 {
            #expect(policy.delay(forAttempt: attempt) <= .seconds(60))
        }
    }

    @Test func attemptsBelowOneUseTheInitialDelay() {
        #expect(policy.delay(forAttempt: 0) == .seconds(1))
        #expect(policy.delay(forAttempt: -3) == .seconds(1))
    }

    @Test(arguments: [
        (-1.0, Duration.milliseconds(1600)),
        (0.0, .seconds(2)),
        (1.0, .milliseconds(2400)),
        (-5.0, .milliseconds(1600)),
        (5.0, .milliseconds(2400)),
    ])
    func jitterStaysWithinTwentyPercent(unitJitter: Double, expected: Duration) {
        #expect(policy.jittered(.seconds(2), unitJitter: unitJitter) == expected)
    }

    @Test func jitteredCapIsSeventyTwoSeconds() {
        #expect(policy.jittered(policy.maximumDelay, unitJitter: 1) == .seconds(72))
        for sample in stride(from: -1.0, through: 1.0, by: 0.1) {
            #expect(policy.jittered(policy.delay(forAttempt: 9), unitJitter: sample) <= .seconds(72))
        }
    }

    @Test func allowsExactlyFiveRetriesPerIncident() {
        #expect((0..<5).allSatisfy(policy.allowsRetry(afterAttempts:)))
        #expect(!policy.allowsRetry(afterAttempts: 5))
        #expect(!policy.allowsRetry(afterAttempts: 6))
        #expect(!policy.allowsRetry(afterAttempts: 7))
    }

    @Test func customPolicyIsRespected() {
        let custom = RetryPolicy(initialDelay: .seconds(1), maximumDelay: .seconds(5), maximumAttempts: 2)
        #expect((1...4).map(custom.delay(forAttempt:)) == [1, 2, 4, 5].map(Duration.seconds))
        #expect(!custom.allowsRetry(afterAttempts: 2))
    }
}
