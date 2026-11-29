import Foundation
import LOFTCore

/// The network half of updating, swappable so tests never reach the internet.
public protocol UpdateTransport: Sendable {
    /// The body of a `GET`, refused once it would exceed `maximumBytes`.
    func fetch(_ url: URL, timeout: Duration, maximumBytes: Int) async throws(UpdateFailure) -> Data
    /// Saves the body of a `GET` at `destination`, which must not exist yet, reporting progress now and then.
    func download(
        _ url: URL,
        to destination: URL,
        timeout: Duration,
        maximumBytes: Int,
        progress: @escaping @Sendable (DownloadProgress) async -> Void
    ) async throws(UpdateFailure)
}

extension UpdateTransport {
    public func download(_ url: URL, to destination: URL, timeout: Duration, maximumBytes: Int) async throws(UpdateFailure) {
        try await download(url, to: destination, timeout: timeout, maximumBytes: maximumBytes, progress: { _ in })
    }
}

/// `URLSession` with an ephemeral, cookie-less, cache-less configuration. Redirects are followed only
/// to trusted GitHub release hosts, which is where `releases/latest/download/...` sends its answer.
public struct URLSessionUpdateTransport: UpdateTransport {
    private let configuration: URLSessionConfiguration

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        self.configuration = configuration
    }

    public func fetch(_ url: URL, timeout: Duration, maximumBytes: Int) async throws(UpdateFailure) -> Data {
        let session = makeSession(timeout: timeout)
        defer { session.invalidateAndCancel() }
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request(url, timeout: timeout))
        } catch {
            throw .networkUnavailable
        }
        try Self.requireSuccess(response, notFound: .noReleaseMetadata)
        if response.expectedContentLength > Int64(maximumBytes) { throw .malformedManifest }

        var body = Data()
        do {
            for try await byte in bytes {
                guard body.count < maximumBytes else { throw UpdateFailure.malformedManifest }
                body.append(byte)
            }
        } catch let failure as UpdateFailure {
            throw failure
        } catch {
            throw .networkUnavailable
        }
        return body
    }

    public static let progressReportInterval: Int64 = 512 * 1024
    static let writeChunkBytes = 64 * 1024

    /// Streams the body straight to disk, reporting progress every `progressReportInterval` bytes and at the end.
    public func download(
        _ url: URL,
        to destination: URL,
        timeout: Duration,
        maximumBytes: Int,
        progress: @escaping @Sendable (DownloadProgress) async -> Void
    ) async throws(UpdateFailure) {
        let session = makeSession(timeout: timeout)
        defer { session.invalidateAndCancel() }
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request(url, timeout: timeout))
        } catch {
            throw .networkUnavailable
        }
        try Self.requireSuccess(response, notFound: .serverError(status: 404))
        let limit = Int64(maximumBytes)
        let expected = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        if let expected, expected > limit { throw .bundleInvalid }

        guard !FileManager.default.fileExists(atPath: destination.plainPath),
              FileManager.default.createFile(atPath: destination.plainPath, contents: nil, attributes: [.posixPermissions: 0o600]),
              let file = try? FileHandle(forWritingTo: destination) else {
            throw .installFailed
        }
        var completed = false
        defer {
            try? file.close()
            if !completed { try? FileManager.default.removeItem(at: destination) }
        }

        var received: Int64 = 0
        var lastReported: Int64 = 0
        var chunk = Data()
        chunk.reserveCapacity(Self.writeChunkBytes)
        await progress(DownloadProgress(receivedBytes: 0, expectedBytes: expected))
        do {
            for try await byte in bytes {
                guard received < limit else { throw UpdateFailure.bundleInvalid }
                chunk.append(byte)
                received += 1
                guard chunk.count >= Self.writeChunkBytes else { continue }
                try Self.write(&chunk, to: file)
                if received - lastReported >= Self.progressReportInterval {
                    lastReported = received
                    await progress(DownloadProgress(receivedBytes: received, expectedBytes: expected))
                }
            }
            try Self.write(&chunk, to: file)
        } catch let failure as UpdateFailure {
            throw failure
        } catch {
            throw .networkUnavailable
        }
        await progress(DownloadProgress(receivedBytes: received, expectedBytes: expected))
        completed = true
    }

    private static func write(_ chunk: inout Data, to file: FileHandle) throws(UpdateFailure) {
        guard !chunk.isEmpty else { return }
        do {
            try file.write(contentsOf: chunk)
        } catch {
            throw .installFailed
        }
        chunk.removeAll(keepingCapacity: true)
    }

    private func makeSession(timeout: Duration) -> URLSession {
        let configured = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        configured.urlCredentialStorage = nil
        configured.httpCookieStorage = nil
        configured.urlCache = nil
        configured.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configured.timeoutIntervalForRequest = min(timeout.timeInterval, GitHubUpdateChecker.requestTimeout.timeInterval)
        configured.timeoutIntervalForResource = timeout.timeInterval
        return URLSession(configuration: configured, delegate: TrustedRedirectsOnly(), delegateQueue: nil)
    }

    private func request(_ url: URL, timeout: Duration) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout.timeInterval)
        request.httpShouldHandleCookies = false
        return request
    }

    /// A status code means GitHub was reached, so only a missing response counts as unreachable.
    static func requireSuccess(_ response: URLResponse, notFound: UpdateFailure) throws(UpdateFailure) {
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw .networkUnavailable }
        if let failure = failure(forStatus: status, notFound: notFound) { throw failure }
    }

    static func failure(forStatus status: Int, notFound: UpdateFailure) -> UpdateFailure? {
        switch status {
        case 200..<300: nil
        case 404: notFound
        default: .serverError(status: status)
        }
    }

    private final class TrustedRedirectsOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            guard let target = request.url, UpdateVerifier.isTrustedDownloadURL(target) else { return nil }
            return request
        }
    }
}

/// Reads `loft-update.json` from the latest GitHub release and compares it with the running version.
public struct GitHubUpdateChecker: Sendable {
    public static let defaultManifestURL = URL(string: "https://github.com/nulLeeKH/loft/releases/latest/download/loft-update.json")!
    public static let requestTimeout: Duration = .seconds(15)
    public static let maximumManifestBytes = 64 * 1024

    public let currentVersion: SemanticVersion
    public let manifestURL: URL
    private let transport: any UpdateTransport
    private let systemVersion: OperatingSystemVersion

    public init(
        currentVersion: SemanticVersion,
        manifestURL: URL = defaultManifestURL,
        transport: any UpdateTransport = URLSessionUpdateTransport(),
        systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) {
        self.currentVersion = currentVersion
        self.manifestURL = manifestURL
        self.transport = transport
        self.systemVersion = systemVersion
    }

    /// The check a timer runs. With updates set to off it does nothing.
    public func checkAutomatically(mode: UpdateMode) async -> UpdateCheckResult {
        guard mode.checksAutomatically else { return .failed(.disabled) }
        return await check()
    }

    /// The check behind **Check for Updates**, which works in every mode.
    public func check() async -> UpdateCheckResult {
        guard manifestURL.scheme?.lowercased() == "https", manifestURL.host() != nil else { return .failed(.invalidURL) }
        let body: Data
        do {
            body = try await transport.fetch(manifestURL, timeout: Self.requestTimeout, maximumBytes: Self.maximumManifestBytes)
        } catch {
            return .failed(error)
        }
        guard body.count <= Self.maximumManifestBytes else { return .failed(.malformedManifest) }

        let manifest: UpdateManifest
        do {
            manifest = try Self.decode(body)
        } catch {
            return .failed(error)
        }
        guard let offered = manifest.semanticVersion, offered > currentVersion, supportsThisMac(manifest) else {
            return .upToDate
        }
        return .available(manifest)
    }

    static func decode(_ body: Data) throws(UpdateFailure) -> UpdateManifest {
        guard let manifest = try? JSONDecoder().decode(UpdateManifest.self, from: body), manifest.isWellFormed else {
            throw .malformedManifest
        }
        try UpdateVerifier.validateDownloadURL(manifest.archiveURL)
        try UpdateVerifier.validateDownloadURL(manifest.releaseNotesURL)
        return manifest
    }

    /// A release that needs a newer macOS is not offered. An unreadable minimum is treated as unmet.
    func supportsThisMac(_ manifest: UpdateManifest) -> Bool {
        guard let minimum = manifest.minimumMacOS else { return true }
        let parts = minimum.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...3).contains(parts.count), !parts.contains(nil) else { return false }
        let required = parts.compactMap { $0 } + Array(repeating: 0, count: 3 - parts.count)
        let running = [systemVersion.majorVersion, systemVersion.minorVersion, systemVersion.patchVersion]
        return !running.lexicographicallyPrecedes(required)
    }
}
