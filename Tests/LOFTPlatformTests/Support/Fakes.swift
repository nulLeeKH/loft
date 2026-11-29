import Foundation
import Security
import LOFTCore
@testable import LOFTPlatform

/// Records invocations and replies from a script. Never launches a process.
final class ScriptedCommandRunner: CommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [(CommandInvocation) -> CommandResult?]
    private var recorded: [CommandInvocation] = []
    private let fallback: CommandResult

    init(fallback: CommandResult = CommandResult(exitCode: 0), replies: [(CommandInvocation) -> CommandResult?] = []) {
        self.fallback = fallback
        self.replies = replies
    }

    func whenArguments(contain argument: String, reply: CommandResult) {
        lock.withLock {
            replies.append { $0.arguments.contains(argument) ? reply : nil }
        }
    }

    var invocations: [CommandInvocation] { lock.withLock { recorded } }

    func run(_ invocation: CommandInvocation, timeout: Duration) async -> CommandResult {
        lock.withLock {
            recorded.append(invocation)
            for reply in replies.reversed() {
                if let result = reply(invocation) { return result }
            }
            return fallback
        }
    }
}

final class InMemoryKeychain: KeychainAccessing, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var seals: [String: String] = [:]
    private var reads: [String: Int] = [:]
    private var failingAdds = 0

    var storedSecrets: [Data] { lock.withLock { Array(items.values) } }

    func add(service: String, account: String, secret: Data, seal: String?) throws(KeychainError) {
        lock.lock()
        defer { lock.unlock() }
        if failingAdds > 0 {
            failingAdds -= 1
            throw .unexpectedStatus(errSecIO)
        }
        guard items["\(service)/\(account)"] == nil else { throw .unexpectedStatus(errSecDuplicateItem) }
        items["\(service)/\(account)"] = secret
        seals["\(service)/\(account)"] = seal
    }

    func copy(service: String, account: String) throws(KeychainError) -> Data {
        lock.lock()
        defer { lock.unlock() }
        reads[service, default: 0] += 1
        guard let secret = items["\(service)/\(account)"] else { throw .itemNotFound }
        return secret
    }

    func exists(service: String, account: String) -> Bool {
        lock.withLock { items["\(service)/\(account)"] != nil }
    }

    func delete(service: String, account: String) throws(KeychainError) {
        lock.withLock {
            items["\(service)/\(account)"] = nil
            seals["\(service)/\(account)"] = nil
        }
    }

    func seal(service: String, account: String) -> String? {
        lock.withLock { seals["\(service)/\(account)"] }
    }

    /// Stands in for an item written by another build.
    func plant(service: String, account: String, secret: Data, seal: String?) {
        lock.withLock {
            items["\(service)/\(account)"] = secret
            seals["\(service)/\(account)"] = seal
        }
    }

    func failNextAdds(_ count: Int) {
        lock.withLock { failingAdds = count }
    }

    func copies(service: String) -> Int {
        lock.withLock { reads[service, default: 0] }
    }
}

enum Sample {
    static let profileID = ProfileID(rawValue: "home-nas")!
    static let nasPassword = "correct-horse-SECRET-9f2c"
    static let configSecret = "config-unlock-SECRET-a81d"

    static let account = AccountID(rawValue: "account-owner")!
    static let smbRoute = RouteConfig(id: .smb, endpoint: .smb(SMBEndpoint(host: "nas.local", shareRoot: "/volume1/")), accountID: account)
    static let webDAVRoute = RouteConfig(
        id: .webDAV,
        endpoint: .webDAV(WebDAVEndpoint(url: URL(string: "https://nas.example.org:5006/")!, vendor: "other")),
        accountID: account
    )

    static func profile(
        displayName: String = "Home NAS",
        folder: String = "",
        routes: [RouteConfig] = [smbRoute, webDAVRoute]
    ) -> NASProfile {
        NASProfile(id: profileID, displayName: displayName, routes: routes, folder: folder, modePreference: .automatic)
    }
}

/// Answers redirect checks from a script and records which URLs were asked about. Never touches the network.
final class ScriptedRedirectChecker: WebDAVRedirectChecking, @unchecked Sendable {
    private let lock = NSLock()
    private let status: Int?
    private var urls: [URL] = []

    init(status: Int? = nil) {
        self.status = status
    }

    var checkedURLs: [URL] { lock.withLock { urls } }

    func redirectStatus(of url: URL, timeout: Duration) async -> Int? {
        lock.withLock { urls.append(url) }
        return status
    }
}
