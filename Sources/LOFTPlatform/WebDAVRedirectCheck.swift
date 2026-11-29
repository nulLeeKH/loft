import Foundation
import LOFTCore

/// Finds out whether a WebDAV address answers with a redirect. rclone follows redirects silently and
/// turns `PROPFIND` into `GET`, so a redirect only ever shows up as a confusing listing error.
public protocol WebDAVRedirectChecking: Sendable {
    /// The 3xx status the address answers with, or `nil` when it does not redirect or can't be reached.
    func redirectStatus(of url: URL, timeout: Duration) async -> Int?
}

/// Sends one credential-free `PROPFIND` with `Depth: 0`, reads only the status line and never follows
/// the answer. The whole exchange is bounded by `timeout`, and no response body is downloaded.
public struct URLSessionRedirectChecker: WebDAVRedirectChecking {
    public init() {}

    public func redirectStatus(of url: URL, timeout: Duration) async -> Int? {
        guard let target = Self.withoutCredentials(url) else { return nil }
        var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout.timeInterval)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.httpShouldHandleCookies = false

        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = timeout.timeInterval
        configuration.timeoutIntervalForResource = timeout.timeInterval
        let session = URLSession(configuration: configuration, delegate: RedirectRefuser(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        guard let (_, response) = try? await session.bytes(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
        return Self.isRedirect(status) ? status : nil
    }

    /// Drops any user or password embedded in the address, so the check can never send them.
    static func withoutCredentials(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.user = nil
        components.password = nil
        return components.url
    }

    static func isRedirect(_ status: Int) -> Bool {
        [301, 302, 303, 307, 308].contains(status)
    }

    /// The URL the probe would list: the route's address plus the disk's folder.
    public static func target(_ endpoint: WebDAVEndpoint, folder: String) -> URL {
        let path = folder.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
        return path.isEmpty ? endpoint.url : endpoint.url.appending(path: path, directoryHint: .isDirectory)
    }

    private final class RedirectRefuser: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            nil
        }

        /// Only the server's TLS certificate is evaluated, the system's usual way. Any login challenge
        /// is declined: this check carries no credentials.
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didReceive challenge: URLAuthenticationChallenge
        ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            let isServerTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            return (isServerTrust ? .performDefaultHandling : .rejectProtectionSpace, nil)
        }
    }
}
