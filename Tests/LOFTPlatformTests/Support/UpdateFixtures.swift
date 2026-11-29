import CryptoKit
import Foundation
import LOFTCore
@testable import LOFTPlatform

enum UpdateSample {
    static let archiveURL = URL(string: "https://github.com/nulLeeKH/loft/releases/download/v0.2.0/LOFT-0.2.0.tar.gz")!
    static let notesURL = URL(string: "https://github.com/nulLeeKH/loft/releases/tag/v0.2.0")!

    static func manifest(
        version: String = "0.2.0",
        archive: Data,
        archiveURL: URL = archiveURL,
        releaseNotesURL: URL = notesURL
    ) -> UpdateManifest {
        UpdateManifest(
            version: version,
            archiveURL: archiveURL,
            releaseNotesURL: releaseNotesURL,
            sha256: SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        )
    }
}

/// Serves canned bodies by URL and records every request. Never touches the network.
final class FixtureUpdateTransport: UpdateTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [URL: Data]
    private let failure: UpdateFailure?
    private var requested: [URL] = []

    init(bodies: [URL: Data] = [:], failure: UpdateFailure? = nil) {
        self.bodies = bodies
        self.failure = failure
    }

    var requests: [URL] { lock.withLock { requested } }

    func fetch(_ url: URL, timeout: Duration, maximumBytes: Int) async throws(UpdateFailure) -> Data {
        let body = try reply(for: url)
        guard body.count <= maximumBytes else { throw .malformedManifest }
        return body
    }

    func download(
        _ url: URL,
        to destination: URL,
        timeout: Duration,
        maximumBytes: Int,
        progress: @escaping @Sendable (DownloadProgress) async -> Void
    ) async throws(UpdateFailure) {
        let body = try reply(for: url)
        guard body.count <= maximumBytes else { throw .bundleInvalid }
        guard (try? body.write(to: destination, options: .withoutOverwriting)) != nil else { throw .installFailed }
        await progress(DownloadProgress(receivedBytes: Int64(body.count), expectedBytes: Int64(body.count)))
    }

    private func reply(for url: URL) throws(UpdateFailure) -> Data {
        let body: Data? = lock.withLock {
            requested.append(url)
            return bodies[url]
        }
        if let failure { throw failure }
        guard let body else { throw .networkUnavailable }
        return body
    }
}
