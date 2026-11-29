import Darwin
import Foundation
import LOFTCore

/// A NAS login whose password lives in a wipeable byte buffer, never in a `String`.
public struct NASLogin: Sendable {
    public var username: String
    public private(set) var password: [UInt8]

    public init(username: String, password: [UInt8]) {
        self.username = username
        self.password = password
    }

    public mutating func wipePassword() {
        for index in password.indices { password[index] = 0 }
        password.removeAll()
    }
}

/// Why `rclone config encryption set` left no encrypted config. Carries exit codes only, never output
/// that could hold a secret. rclone exits 0 even when `--password-command` fails, so the helper's status
/// is read from rclone's message (`password command failed: exit status 69`), which v1.76 prints to stdout.
public struct EncryptionFailure: Sendable, Equatable {
    public var rcloneExitCode: Int32
    public var timedOut: Bool
    public var helperExitCode: Int32?

    public init(rcloneExitCode: Int32, timedOut: Bool = false, helperExitCode: Int32? = nil) {
        self.rcloneExitCode = rcloneExitCode
        self.timedOut = timedOut
        self.helperExitCode = helperExitCode
    }

    init(_ result: CommandResult) {
        self.init(
            rcloneExitCode: result.exitCode,
            timedOut: result.timedOut,
            helperExitCode: Self.helperExitCode(in: result.standardError) ?? Self.helperExitCode(in: result.standardOutput)
        )
    }

    static func helperExitCode(in standardError: String) -> Int32? {
        let marker = "password command failed: exit status "
        guard let range = standardError.range(of: marker) else { return nil }
        return Int32(standardError[range.upperBound...].prefix(while: \.isNumber))
    }
}

public enum ConfigWriterError: Error, Sendable, Equatable {
    case layout
    case cannotCreateConfigFile
    case encryptionFailed(EncryptionFailure)
    case encryptionMarkerMissing
    /// The encrypted config exists but the secret rclone was given does not open it.
    case configLocked
    case controlDaemonUnavailable
    case controlDaemonAlreadyRunning
    case remoteRejected
}

/// Builds the encrypted `rclone.conf`. The NAS password only travels in an RC
/// request body over the private Unix socket; on any failure an unencrypted config is removed at once.
public struct RcloneConfigWriter: Sendable {
    public static let encryptionMarker = "RCLONE_ENCRYPT_V0:"
    static let headerScanLimit = 4096

    public let builder: RcloneCommandBuilder
    public let store: ProfileStore
    public let runner: any CommandRunning
    public let timeout: Duration
    /// Long enough for the user to answer a keychain prompt raised by the `config-secret` helper.
    public let encryptionTimeout: Duration

    public init(
        builder: RcloneCommandBuilder,
        store: ProfileStore,
        runner: any CommandRunning = ProcessCommandRunner(),
        timeout: Duration = .seconds(30),
        encryptionTimeout: Duration = .seconds(120)
    ) {
        self.builder = builder
        self.store = store
        self.runner = runner
        self.timeout = timeout
        self.encryptionTimeout = encryptionTimeout
    }

    private var configPath: String { builder.paths.rcloneConfig.path(percentEncoded: false) }

    /// Mirrors rclone's own test: the first line that is neither blank nor a `#`/`;` comment must be the
    /// marker. rclone writes `# Encrypted rclone configuration File` above it.
    public static func isEncrypted(configAt url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: headerScanLimit)) ?? Data()
        let lines = String(decoding: header, as: UTF8.self).split(whereSeparator: \.isNewline)
        let firstContentLine = lines
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix(";") }
        return firstContentLine == encryptionMarker
    }

    /// Creates or updates one remote. `login` is wiped before returning, success or not.
    public func write(_ route: RouteConfig, profile: NASProfile, login: inout NASLogin) async throws(ConfigWriterError) {
        defer { login.wipePassword() }
        do {
            try store.prepareLayout(for: profile.id, routes: profile.routes.map(\.id))
        } catch {
            throw .layout
        }

        try await ensureEncryptedConfig()
        let daemon = try await startControlDaemon()
        let client = configClient()
        try await ensureUnlocked(daemon, using: client)
        var body = RemoteRequestBody.make(route: route, login: login)
        defer { body.resetBytes(in: body.startIndex..<body.endIndex) }

        let accepted = (try? await client.call(.configCreate, body: body)) != nil
        await stop(daemon, using: client)

        guard Self.isEncrypted(configAt: builder.paths.rcloneConfig) else {
            removeConfig()
            throw .encryptionMarkerMissing
        }
        guard accepted else { throw .remoteRejected }
    }

    /// Deletes the remotes of routes the profile no longer has, so a removed route leaves no section
    /// behind in `rclone.conf`. Without a config there is nothing to delete; a plaintext one is removed.
    public func deleteRemotes(for routes: [RouteID]) async throws(ConfigWriterError) {
        guard !routes.isEmpty, FileManager.default.fileExists(atPath: configPath) else { return }
        guard Self.isEncrypted(configAt: builder.paths.rcloneConfig) else {
            removeConfig()
            return
        }

        let daemon = try await startControlDaemon()
        let client = configClient()
        try await ensureUnlocked(daemon, using: client)
        var allDeleted = true
        for route in routes {
            let body = RemoteRequestBody.name(route.remoteName)
            if (try? await client.call(.configDelete, body: body)) == nil { allDeleted = false }
        }
        await stop(daemon, using: client)

        guard Self.isEncrypted(configAt: builder.paths.rcloneConfig) else {
            removeConfig()
            throw .encryptionMarkerMissing
        }
        guard allDeleted else { throw .remoteRejected }
    }

    /// The remote names `rclone.conf` holds, sorted. Empty without a config.
    public func remoteNames() async throws(ConfigWriterError) -> [String] {
        guard Self.isEncrypted(configAt: builder.paths.rcloneConfig) else { return [] }
        let daemon = try await startControlDaemon()
        let client = configClient()
        let response = try? await client.call(.configListRemotes)
        await stop(daemon, using: client)
        guard let response,
              let decoded = try? JSONSerialization.jsonObject(with: response) as? [String: Any] else {
            throw .remoteRejected
        }
        return ((decoded["remotes"] as? [String]) ?? []).sorted()
    }

    /// rclone reads the config lazily, so a wrong secret only shows once the config is first read.
    /// Listing the remotes reads it without changing anything.
    private func ensureUnlocked(_ daemon: ChildProcess, using client: RcloneRCClient) async throws(ConfigWriterError) {
        guard (try? await client.call(.configListRemotes)) == nil else { return }
        await stop(daemon, using: client)
        throw .configLocked
    }

    private func configClient() -> RcloneRCClient {
        RcloneRCClient(
            socketPath: builder.paths.rcSocket.path(percentEncoded: false),
            allowedEndpoints: RCEndpoint.configSetup,
            timeout: timeout
        )
    }

    /// An existing encrypted config is kept as is; `config/create` then replaces only the one remote section.
    func ensureEncryptedConfig() async throws(ConfigWriterError) {
        if FileManager.default.fileExists(atPath: configPath) {
            if Self.isEncrypted(configAt: builder.paths.rcloneConfig) { return }
            removeConfig()
        }

        let descriptor = open(configPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, LOFTPaths.privateFilePermissions)
        guard descriptor >= 0 else { throw .cannotCreateConfigFile }
        close(descriptor)

        let result = await runner.run(builder.setConfigEncryption(), timeout: encryptionTimeout)
        guard result.exitCode == 0, !result.timedOut, Self.isEncrypted(configAt: builder.paths.rcloneConfig) else {
            removeConfig()
            throw .encryptionFailed(EncryptionFailure(result))
        }
    }

    private func startControlDaemon() async throws(ConfigWriterError) -> ChildProcess {
        let socketPath = builder.paths.rcSocket.path(percentEncoded: false)
        let probe = RcloneRCClient(socketPath: socketPath, allowedEndpoints: [.corePID], timeout: .seconds(2))
        if FileManager.default.fileExists(atPath: socketPath) {
            guard await !probe.isResponsive() else { throw .controlDaemonAlreadyRunning }
            unlink(socketPath)
        }

        let daemon: ChildProcess
        do {
            daemon = try ChildProcess(builder.configDaemon())
        } catch {
            throw .controlDaemonUnavailable
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline, daemon.isRunning {
            if await probe.isResponsive() { return daemon }
            try? await Task.sleep(for: .milliseconds(200))
        }
        daemon.terminate()
        await daemon.waitForExit(timeout: .seconds(5))
        unlink(socketPath)
        throw .controlDaemonUnavailable
    }

    private func stop(_ daemon: ChildProcess, using client: RcloneRCClient) async {
        _ = try? await client.call(.coreQuit)
        if await daemon.waitForExit(timeout: .seconds(5)) == nil {
            daemon.terminate()
            await daemon.waitForExit(timeout: .seconds(5))
        }
        unlink(builder.paths.rcSocket.path(percentEncoded: false))
    }

    private func removeConfig() {
        unlink(configPath)
    }
}

/// Hand-built JSON so the password goes from its byte buffer into the request without a `String` copy.
/// Every byte is escaped straight into one pre-sized buffer, which is wiped once the request is built.
enum RemoteRequestBody {
    static func name(_ remoteName: String) -> Data {
        var json = Array("{\"name\":".utf8)
        appendQuoted(Array(remoteName.utf8), to: &json)
        json.append(UInt8(ascii: "}"))
        return Data(json)
    }

    static func make(route: RouteConfig, login: NASLogin) -> Data {
        var parameters: [(String, String)] = []
        switch route.endpoint {
        case .smb(let endpoint):
            parameters.append(("host", endpoint.host))
            if let port = endpoint.port {
                parameters.append(("port", String(port)))
            }
        case .webDAV(let endpoint):
            parameters.append(("url", endpoint.url.absoluteString))
            parameters.append(("vendor", endpoint.vendor))
        case .ftp(let endpoint):
            parameters.append(("host", endpoint.host))
            parameters.append(("port", String(endpoint.effectivePort)))
            switch endpoint.security {
            case .explicitTLS: parameters.append(("explicit_tls", "true"))
            case .implicitTLS: parameters.append(("tls", "true"))
            case .plain: break
            }
        }
        parameters.append(("user", login.username))

        var json: [UInt8] = []
        let worstCaseEscapedBytes = 6 * (login.password.count + parameters.reduce(0) { $0 + $1.1.utf8.count })
        json.reserveCapacity(256 + worstCaseEscapedBytes)
        defer { for index in json.indices { json[index] = 0 } }
        json += Array("{\"name\":".utf8)
        appendQuoted(Array(route.id.remoteName.utf8), to: &json)
        json += Array(",\"type\":".utf8)
        appendQuoted(Array(route.mountProtocol.rcloneBackendType.utf8), to: &json)
        json += Array(",\"parameters\":{".utf8)
        for (name, value) in parameters {
            appendQuoted(Array(name.utf8), to: &json)
            json.append(UInt8(ascii: ":"))
            appendQuoted(Array(value.utf8), to: &json)
            json.append(UInt8(ascii: ","))
        }
        appendQuoted(Array("pass".utf8), to: &json)
        json.append(UInt8(ascii: ":"))
        appendQuoted(login.password, to: &json)
        json += Array("},\"opt\":{\"obscure\":true,\"nonInteractive\":true,\"noOutput\":true}}".utf8)
        return Data(json)
    }

    static func appendQuoted(_ bytes: [UInt8], to json: inout [UInt8]) {
        json.append(UInt8(ascii: "\""))
        for byte in bytes {
            switch byte {
            case UInt8(ascii: "\""): json += [UInt8(ascii: "\\"), UInt8(ascii: "\"")]
            case UInt8(ascii: "\\"): json += [UInt8(ascii: "\\"), UInt8(ascii: "\\")]
            case 0..<0x20: json += Array(String(format: "\\u%04x", byte).utf8)
            default: json.append(byte)
            }
        }
        json.append(UInt8(ascii: "\""))
    }
}

extension MountProtocol {
    var rcloneBackendType: String {
        switch self {
        case .smb: "smb"
        case .webDAV: "webdav"
        case .ftp: "ftp"
        }
    }
}
