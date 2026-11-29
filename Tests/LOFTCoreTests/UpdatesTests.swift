import Foundation
import Testing
@testable import LOFTCore

@Suite struct SemanticVersionTests {
    @Test(arguments: ["0.2.0", "v0.2.0", "V0.2.0", " 0.2.0 "])
    func parsesWithOrWithoutLeadingV(_ text: String) {
        #expect(SemanticVersion(text) == SemanticVersion(major: 0, minor: 2, patch: 0))
    }

    @Test(arguments: ["", "0.2", "0.2.0.1", "0..1", "a.b.c", "0.2.0-beta", "-1.0.0", "1.0.0x", "vv1.0.0", "1.+2.0", "1234567890.0.0"])
    func rejectsAnythingButThreeNumbers(_ text: String) {
        #expect(SemanticVersion(text) == nil)
    }

    @Test func comparesNumericallyNotAlphabetically() throws {
        let ordered = try ["0.1.9", "0.2.0", "0.2.1", "0.10.0", "1.0.0", "1.0.10", "10.0.0"].map { try #require(SemanticVersion($0)) }
        #expect(ordered == ordered.sorted())
        #expect(try #require(SemanticVersion("0.10.0")) > #require(SemanticVersion("0.9.99")))
        #expect(SemanticVersion("v1.2.3") == SemanticVersion("1.2.3"))
    }

    @Test func roundTripsThroughJSONAsAString() throws {
        let version = SemanticVersion(major: 1, minor: 20, patch: 3)
        let data = try JSONEncoder().encode([version])
        #expect(String(decoding: data, as: UTF8.self) == #"["1.20.3"]"#)
        #expect(try JSONDecoder().decode([SemanticVersion].self, from: data) == [version])
        #expect(throws: DecodingError.self) { try JSONDecoder().decode([SemanticVersion].self, from: Data(#"["1.2"]"#.utf8)) }
    }
}

@Suite struct UpdateModeTests {
    @Test func defaultsToNotifyOnly() {
        #expect(UpdateMode.standard == .notifyOnly)
        #expect(UpdateMode.allCases == [.off, .notifyOnly, .downloadAndAsk, .autoInstall])
    }

    @Test func eachModeGoesOnlyAsFarAsItSays() {
        #expect(UpdateMode.allCases.filter(\.checksAutomatically) == [.notifyOnly, .downloadAndAsk, .autoInstall])
        #expect(UpdateMode.allCases.filter(\.downloadsInBackground) == [.downloadAndAsk, .autoInstall])
        #expect(UpdateMode.allCases.filter(\.installsAutomatically) == [.autoInstall])
    }

    @Test func encodesAsItsRawName() throws {
        let data = try JSONEncoder().encode(UpdateMode.allCases)
        #expect(String(decoding: data, as: UTF8.self) == #"["off","notifyOnly","downloadAndAsk","autoInstall"]"#)
    }
}

@Suite struct UpdateManifestTests {
    static let manifest = UpdateManifest(
        version: "0.2.0",
        archiveURL: URL(string: "https://github.com/nulLeeKH/loft/releases/download/v0.2.0/LOFT-0.2.0.tar.gz")!,
        releaseNotesURL: URL(string: "https://github.com/nulLeeKH/loft/releases/tag/v0.2.0")!,
        sha256: String(repeating: "ab", count: 32)
    )

    @Test func checksumMustBeSixtyFourLowercaseHexDigits() {
        #expect(UpdateManifest.isWellFormedSHA256(String(repeating: "0f", count: 32)))
        #expect(!UpdateManifest.isWellFormedSHA256(String(repeating: "0F", count: 32)))
        #expect(!UpdateManifest.isWellFormedSHA256(String(repeating: "0f", count: 31)))
        #expect(!UpdateManifest.isWellFormedSHA256(String(repeating: "0g", count: 32)))
    }

    @Test func wellFormedNeedsVersionAndChecksum() {
        #expect(Self.manifest.isWellFormed)
        var badVersion = Self.manifest
        badVersion.version = "latest"
        var badChecksum = Self.manifest
        badChecksum.sha256 = "ABC"
        #expect(!badVersion.isWellFormed)
        #expect(!badChecksum.isWellFormed)
    }

    @Test func decodesWithoutTheOptionalMinimumMacOS() throws {
        let data = try JSONEncoder().encode(Self.manifest)
        let decoded = try JSONDecoder().decode(UpdateManifest.self, from: data)
        #expect(decoded == Self.manifest)
        #expect(decoded.minimumMacOS == nil)
    }
}
