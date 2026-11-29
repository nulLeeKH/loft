import Testing
@testable import LOFTCore

struct HealthCase: Sendable, CustomTestStringConvertible {
    let name: String
    let facts: HealthFacts
    let expected: HealthVerdict

    var testDescription: String { name }

    static func adjusting(
        _ name: String,
        expected: HealthVerdict,
        _ adjust: (inout HealthFacts) -> Void
    ) -> HealthCase {
        var facts = HealthFacts.healthy
        adjust(&facts)
        return HealthCase(name: name, facts: facts, expected: expected)
    }
}

@Suite("HealthChecker")
struct HealthCheckerTests {
    static let cases: [HealthCase] = [
        .adjusting("all checks pass", expected: .healthy) { _ in },
        .adjusting("rclone missing", expected: .needsAttention(.rcloneMissing)) {
            $0.rcloneVersion = nil
        },
        .adjusting("rclone version unreadable", expected: .needsAttention(.rcloneLacksMountSupport)) {
            $0.rcloneVersion = "garbage"
        },
        .adjusting("rclone older than nfsmount", expected: .needsAttention(.rcloneLacksMountSupport)) {
            $0.rcloneVersion = "v1.64.2"
        },
        .adjusting("first rclone with nfsmount", expected: .healthy) {
            $0.rcloneVersion = "v1.65.0"
        },
        .adjusting("mount point not empty", expected: .needsAttention(.mountPointNotEmpty(entryCount: 2))) {
            $0.mountPoint = .notEmpty(entryCount: 2)
        },
        .adjusting("foreign mount", expected: .needsAttention(.mountPointOccupiedByForeignMount)) {
            $0.mountPoint = .occupiedByForeignMount
        },
        .adjusting("mount point is a symbolic link", expected: .needsAttention(.mountPointUnsafe(.symbolicLink))) {
            $0.mountPoint = .unsafe(.symbolicLink)
        },
        .adjusting("config secret missing", expected: .needsAttention(.credentialsMissing)) {
            $0.hasConfigSecret = false
        },
        .adjusting("config not encrypted", expected: .needsAttention(.configUnlockFailed)) {
            $0.isConfigEncrypted = false
        },
        .adjusting("earliest failing check wins", expected: .needsAttention(.rcloneMissing)) {
            $0.rcloneVersion = nil
            $0.mountPoint = .notEmpty(entryCount: 1)
            $0.hasConfigSecret = false
        },
        .adjusting("mount point checked before credentials", expected: .needsAttention(.mountPointOccupiedByForeignMount)) {
            $0.mountPoint = .occupiedByForeignMount
            $0.hasConfigSecret = false
        },
    ]

    @Test(arguments: cases)
    func verdict(for healthCase: HealthCase) {
        #expect(HealthChecker().verdict(for: healthCase.facts) == healthCase.expected)
    }

    @Test func minimumRcloneVersionIsConfigurable() {
        var facts = HealthFacts.healthy
        facts.rcloneVersion = "v1.70.0"
        let strict = HealthChecker(minimumRcloneVersion: SoftwareVersion(1, 74))
        #expect(strict.verdict(for: facts) == .needsAttention(.rcloneLacksMountSupport))
        #expect(HealthChecker().verdict(for: facts) == .healthy)
    }

    @Test(arguments: [
        ("5.2.0", [5, 2, 0]),
        ("v1.68.2", [1, 68, 2]),
        ("1.69.0-beta.8", [1, 69, 0]),
        (" 26.1 ", [26, 1]),
    ])
    func versionParsing(text: String, components: [Int]) {
        #expect(SoftwareVersion(parsing: text)?.components == components)
    }

    @Test func versionComparisonPadsMissingComponents() {
        #expect(SoftwareVersion(5, 0) == SoftwareVersion(5, 0, 0))
        #expect(SoftwareVersion(4, 99) < SoftwareVersion(5))
        #expect(SoftwareVersion(1, 65) < SoftwareVersion(1, 65, 1))
        #expect(SoftwareVersion(parsing: "beta") == nil)
    }
}
