import Foundation
import LOFTCore
import Testing
@testable import LOFTPlatform

@Suite struct GitHubUpdateCheckerTests {
    static let current = SemanticVersion(major: 0, minor: 1, patch: 0)
    static let sequoia = OperatingSystemVersion(majorVersion: 15, minorVersion: 1, patchVersion: 0)

    private func checker(serving body: Data?, failure: UpdateFailure? = nil) -> (GitHubUpdateChecker, FixtureUpdateTransport) {
        let bodies = body.map { [GitHubUpdateChecker.defaultManifestURL: $0] } ?? [:]
        let transport = FixtureUpdateTransport(bodies: bodies, failure: failure)
        return (GitHubUpdateChecker(currentVersion: Self.current, transport: transport, systemVersion: Self.sequoia), transport)
    }

    private func encoded(_ manifest: UpdateManifest) throws -> Data {
        try JSONEncoder().encode(manifest)
    }

    @Test func readsTheLatestReleaseManifestFromGitHub() {
        #expect(GitHubUpdateChecker.defaultManifestURL.absoluteString == "https://github.com/nulLeeKH/loft/releases/latest/download/loft-update.json")
        #expect(GitHubUpdateChecker.requestTimeout == .seconds(15))
        #expect(GitHubUpdateChecker.maximumManifestBytes == 64 * 1024)
    }

    @Test func offersANewerRelease() async throws {
        let manifest = UpdateSample.manifest(version: "0.2.0", archive: Data("a".utf8))
        let (checker, transport) = checker(serving: try encoded(manifest))
        #expect(await checker.check() == .available(manifest))
        #expect(transport.requests == [GitHubUpdateChecker.defaultManifestURL])
    }

    @Test(arguments: ["0.1.0", "v0.0.9", "0.0.1"])
    func reportsUpToDateForTheSameOrAnOlderRelease(_ version: String) async throws {
        let manifest = UpdateSample.manifest(version: version, archive: Data("a".utf8))
        #expect(await checker(serving: try encoded(manifest)).0.check() == .upToDate)
    }

    @Test func aReleaseWithoutMetadataIsNotANetworkFailure() async {
        let (checker, _) = checker(serving: nil, failure: .noReleaseMetadata)
        let result = await checker.check()
        #expect(result == .failed(.noReleaseMetadata))
        #expect(result != .failed(.networkUnavailable))
        #expect(UpdateFailure.noReleaseMetadata.isInformational)
        #expect(!UpdateFailure.networkUnavailable.isInformational)
        #expect(!UpdateFailure.serverError(status: 500).isInformational)
    }

    @Test func comparesVersionsNumerically() async throws {
        let checker = GitHubUpdateChecker(
            currentVersion: SemanticVersion(major: 0, minor: 9, patch: 0),
            transport: FixtureUpdateTransport(bodies: [
                GitHubUpdateChecker.defaultManifestURL: try encoded(UpdateSample.manifest(version: "0.10.0", archive: Data()))
            ]),
            systemVersion: Self.sequoia
        )
        guard case .available = await checker.check() else {
            Issue.record("0.10.0 should be newer than 0.9.0")
            return
        }
    }

    @Test(arguments: [
        "not json",
        "{}",
        #"{"version":"0.2.0"}"#,
        #"{"version":"latest","archiveURL":"https://github.com/a","releaseNotesURL":"https://github.com/b","sha256":"\#(String(repeating: "a", count: 64))"}"#,
        #"{"version":"0.2.0","archiveURL":"https://github.com/a","releaseNotesURL":"https://github.com/b","sha256":"ABC"}"#,
    ])
    func rejectsMalformedManifests(_ body: String) async {
        #expect(await checker(serving: Data(body.utf8)).0.check() == .failed(.malformedManifest))
    }

    @Test func rejectsAManifestPointingOutsideGitHub() async throws {
        let manifest = UpdateSample.manifest(archive: Data(), archiveURL: URL(string: "https://example.com/LOFT.tar.gz")!)
        #expect(await checker(serving: try encoded(manifest)).0.check() == .failed(.untrustedDownloadHost))
    }

    @Test func rejectsAnOversizedManifest() async {
        let padded = Data(repeating: UInt8(ascii: " "), count: GitHubUpdateChecker.maximumManifestBytes + 1)
        #expect(await checker(serving: padded).0.check() == .failed(.malformedManifest))
    }

    @Test func passesOnNetworkFailures() async {
        #expect(await checker(serving: nil).0.check() == .failed(.networkUnavailable))
        #expect(await checker(serving: Data(), failure: .networkUnavailable).0.check() == .failed(.networkUnavailable))
    }

    @Test func refusesAPlainHTTPManifestAddress() async {
        let transport = FixtureUpdateTransport()
        let checker = GitHubUpdateChecker(currentVersion: Self.current, manifestURL: URL(string: "http://github.com/x.json")!, transport: transport)
        #expect(await checker.check() == .failed(.invalidURL))
        #expect(transport.requests.isEmpty)
    }

    @Test func automaticChecksStayQuietWhenUpdatesAreOff() async throws {
        let manifest = UpdateSample.manifest(archive: Data())
        let (checker, transport) = checker(serving: try encoded(manifest))
        #expect(await checker.checkAutomatically(mode: .off) == .failed(.disabled))
        #expect(transport.requests.isEmpty)
        #expect(await checker.checkAutomatically(mode: .notifyOnly) == .available(manifest))
    }

    @Test func doesNotOfferAReleaseThatNeedsANewerMacOS() async throws {
        var manifest = UpdateSample.manifest(archive: Data())
        for (minimum, offered) in [("15.0", true), ("15.1", true), ("15.1.1", false), ("16", false), ("fifteen", false)] {
            manifest.minimumMacOS = minimum
            let result = await checker(serving: try encoded(manifest)).0.check()
            #expect(result == (offered ? .available(manifest) : .upToDate), "minimum \(minimum)")
        }
    }
}

/// Drives the real `URLSessionUpdateTransport` against a `URLProtocol` stub, so nothing leaves the process.
@Suite(.serialized) struct URLSessionUpdateTransportTests {
    private func transport(_ handler: @escaping @Sendable (URLRequest) -> (Int, Data)) -> URLSessionUpdateTransport {
        StubURLProtocol.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSessionUpdateTransport(configuration: configuration)
    }

    @Test func fetchesASmallBody() async throws {
        let body = Data(#"{"version":"0.2.0"}"#.utf8)
        let transport = transport { _ in (200, body) }
        #expect(try await transport.fetch(GitHubUpdateChecker.defaultManifestURL, timeout: .seconds(5), maximumBytes: 1024) == body)
    }

    @Test func stopsReadingPastTheSizeLimit() async {
        let transport = transport { _ in (200, Data(repeating: 1, count: 2048)) }
        await #expect(throws: UpdateFailure.malformedManifest) {
            try await transport.fetch(GitHubUpdateChecker.defaultManifestURL, timeout: .seconds(5), maximumBytes: 1024)
        }
    }

    @Test func missingReleaseMetadataIsNotReportedAsUnreachable() async {
        let transport = transport { _ in (404, Data("Not Found".utf8)) }
        await #expect(throws: UpdateFailure.noReleaseMetadata) {
            try await transport.fetch(GitHubUpdateChecker.defaultManifestURL, timeout: .seconds(5), maximumBytes: 1024)
        }
    }

    @Test func otherErrorStatusesNameTheStatus() async {
        let transport = transport { _ in (503, Data()) }
        await #expect(throws: UpdateFailure.serverError(status: 503)) {
            try await transport.fetch(GitHubUpdateChecker.defaultManifestURL, timeout: .seconds(5), maximumBytes: 1024)
        }
    }

    @Test func aMissingArchiveIsAServerErrorNotMissingMetadata() async throws {
        let temporary = try TemporaryDirectory()
        let transport = transport { _ in (404, Data()) }
        await #expect(throws: UpdateFailure.serverError(status: 404)) {
            try await transport.download(
                UpdateSample.archiveURL,
                to: temporary.child("archive.tar.gz"),
                timeout: .seconds(5),
                maximumBytes: 1024
            )
        }
    }

    @Test(arguments: [(200, nil), (204, nil), (404, UpdateFailure.noReleaseMetadata), (403, .serverError(status: 403)), (500, .serverError(status: 500))])
    func statusCodesMapToDistinctFailures(status: Int, expected: UpdateFailure?) {
        #expect(URLSessionUpdateTransport.failure(forStatus: status, notFound: .noReleaseMetadata) == expected)
    }

    @Test func downloadsToTheDestination() async throws {
        let temporary = try TemporaryDirectory()
        let body = Data(repeating: 9, count: 4096)
        let transport = transport { _ in (200, body) }
        let destination = temporary.child("archive.tar.gz")
        try await transport.download(UpdateSample.archiveURL, to: destination, timeout: .seconds(5), maximumBytes: 1 << 20)
        #expect(try Data(contentsOf: destination) == body)
    }

    @Test func downloadProgressIsThrottledAndEndsAtTheFullSize() async throws {
        let temporary = try TemporaryDirectory()
        let size = Int(URLSessionUpdateTransport.progressReportInterval) * 3 + 1234
        let body = Data((0..<size).map { UInt8(truncatingIfNeeded: $0) })
        let transport = transport { _ in (200, body) }
        let destination = temporary.child("archive.tar.gz")
        let reports = ProgressLog()

        try await transport.download(UpdateSample.archiveURL, to: destination, timeout: .seconds(5), maximumBytes: 1 << 24) { reports.append($0) }

        #expect(try Data(contentsOf: destination) == body)
        let received = reports.all.map(\.receivedBytes)
        #expect(received.first == 0)
        #expect(received.last == Int64(size))
        #expect(received == received.sorted())
        #expect(received.count <= 6)
    }

    @Test func anOversizedDownloadLeavesNothingBehind() async throws {
        let temporary = try TemporaryDirectory()
        let transport = transport { _ in (200, Data(repeating: 7, count: 4096)) }
        let destination = temporary.child("archive.tar.gz")
        await #expect(throws: UpdateFailure.bundleInvalid) {
            try await transport.download(UpdateSample.archiveURL, to: destination, timeout: .seconds(5), maximumBytes: 1024)
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)))
    }
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [DownloadProgress] = []

    var all: [DownloadProgress] { lock.withLock { reports } }

    func append(_ progress: DownloadProgress) {
        lock.withLock { reports.append(progress) }
    }
}

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, body) = handler(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
