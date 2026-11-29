import CryptoKit
import Foundation
import LOFTCore
import Testing
@testable import LOFTPlatform

@Suite struct UpdateVerifierTests {
    static let archive = Data("LOFT update archive bytes".utf8)

    private func writeArchive(_ data: Data, in temporary: TemporaryDirectory) throws -> URL {
        let file = temporary.child("update.tar.gz")
        try data.write(to: file)
        return file
    }

    @Test func acceptsAnArchiveMatchingItsChecksum() throws {
        let temporary = try TemporaryDirectory()
        let manifest = UpdateSample.manifest(archive: Self.archive)
        try UpdateVerifier().verify(archiveAt: writeArchive(Self.archive, in: temporary), against: manifest)
    }

    @Test func rejectsAManifestWhoseChecksumBelongsToAnotherArchive() throws {
        let temporary = try TemporaryDirectory()
        var manifest = UpdateSample.manifest(archive: Self.archive)
        manifest.sha256 = String(repeating: "0", count: 64)
        #expect(throws: UpdateFailure.checksumMismatch) {
            try UpdateVerifier().verify(archiveAt: writeArchive(Self.archive, in: temporary), against: manifest)
        }
    }

    @Test func rejectsMalformedFieldsBeforeDownloading() {
        var badVersion = UpdateSample.manifest(archive: Self.archive)
        badVersion.version = "latest"
        var uppercaseChecksum = UpdateSample.manifest(archive: Self.archive)
        uppercaseChecksum.sha256 = uppercaseChecksum.sha256.uppercased()
        var shortChecksum = UpdateSample.manifest(archive: Self.archive)
        shortChecksum.sha256 = "abc"
        for malformed in [badVersion, uppercaseChecksum, shortChecksum] {
            #expect(throws: UpdateFailure.malformedManifest) { try UpdateVerifier().verifyManifest(malformed) }
        }
    }

    @Test func rejectsATamperedArchiveEvenWithAGenuineManifest() throws {
        let temporary = try TemporaryDirectory()
        let manifest = UpdateSample.manifest(archive: Self.archive)
        var tampered = Self.archive
        tampered[0] ^= 0xFF
        #expect(throws: UpdateFailure.checksumMismatch) {
            try UpdateVerifier().verify(archiveAt: writeArchive(tampered, in: temporary), against: manifest)
        }
    }

    @Test(arguments: [
        "http://github.com/nulLeeKH/loft/releases/download/v0.2.0/LOFT.tar.gz",
        "https://example.com/LOFT.tar.gz",
        "https://github.com.example.com/LOFT.tar.gz",
        "https://evil-github.com/LOFT.tar.gz",
        "https://user:pass@github.com/LOFT.tar.gz",
        "https://github.com:8443/LOFT.tar.gz",
        "file:///tmp/LOFT.tar.gz",
    ])
    func refusesDownloadsFromAnywhereButGitHubOverHTTPS(_ address: String) throws {
        let url = try #require(URL(string: address))
        #expect(!UpdateVerifier.isTrustedDownloadURL(url))
        let archiveElsewhere = UpdateSample.manifest(archive: Self.archive, archiveURL: url)
        let notesElsewhere = UpdateSample.manifest(archive: Self.archive, releaseNotesURL: url)
        for manifest in [archiveElsewhere, notesElsewhere] {
            #expect(throws: UpdateFailure.untrustedDownloadHost) { try UpdateVerifier().verifyManifest(manifest) }
        }
    }

    @Test(arguments: [
        "https://github.com/a",
        "https://objects.githubusercontent.com/a",
        "https://release-assets.githubusercontent.com/a",
        "https://GitHub.com/a",
    ])
    func trustsTheGitHubReleaseHosts(_ address: String) throws {
        #expect(UpdateVerifier.isTrustedDownloadURL(try #require(URL(string: address))))
    }

    @Test func streamsLargeFilesToTheSameDigestAsAOneShotHash() throws {
        let temporary = try TemporaryDirectory()
        var large = Data(count: UpdateVerifier.hashChunkBytes * 3 + 12345)
        for index in stride(from: 0, to: large.count, by: 4093) { large[index] = UInt8(truncatingIfNeeded: index) }
        let file = try writeArchive(large, in: temporary)
        let expected = SHA256.hash(data: large).map { String(format: "%02x", $0) }.joined()
        #expect(try UpdateVerifier.sha256Hex(ofFileAt: file) == expected)
        #expect(throws: UpdateFailure.checksumMismatch) { try UpdateVerifier.sha256Hex(ofFileAt: temporary.child("missing")) }
    }
}

@Suite struct AppSettingsUpdateModeTests {
    @Test func settingsWithoutUpdateModeDecodeAsNotifyOnly() throws {
        let legacy = Data(#"{"timing":{"maxRetryAttempts":9}}"#.utf8)
        let settings = try JSONDecoder().decode(AppSettings.self, from: legacy)
        #expect(settings.updateMode == .notifyOnly)
        #expect(settings.timing.maxRetryAttempts == 9)
    }

    @Test func anUnknownUpdateModeFallsBackToTheDefault() throws {
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"updateMode":"sometimes"}"#.utf8))
        #expect(settings.updateMode == .notifyOnly)
        #expect(settings.timing == .standard)
    }

    @Test func updateModeIsSavedAndLoadedWithTheTimings() throws {
        let temporary = try TemporaryDirectory()
        let store = AppSettingsStore(paths: LOFTPaths(home: temporary.url))
        for mode in UpdateMode.allCases {
            let settings = AppSettings(timing: TimingPolicy(maxRetryAttempts: 4), updateMode: mode)
            try store.save(settings)
            #expect(store.load() == settings)
        }
    }
}
