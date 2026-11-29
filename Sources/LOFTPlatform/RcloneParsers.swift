import Foundation
import LOFTCore

/// Decodes `vfs/stats`. Anything unreadable becomes `nil`, which callers treat as busy.
public enum VFSStatsDecoder {
    public static func activity(from data: Data) -> TransferActivity? {
        guard let stats = try? JSONDecoder().decode(Stats.self, from: data), let cache = stats.diskCache else {
            return nil
        }
        return TransferActivity(
            uploadsInProgress: cache.uploadsInProgress,
            uploadsQueued: cache.uploadsQueued,
            erroredFiles: cache.erroredFiles
        )
    }

    private struct Stats: Decodable {
        let diskCache: DiskCache?
    }

    private struct DiskCache: Decodable {
        let uploadsInProgress: Int
        let uploadsQueued: Int
        let erroredFiles: Int
    }
}

public enum VFSQueueState: Sendable, Equatable {
    case empty
    case pending(count: Int)
    case indeterminate

    public var isProvablyEmpty: Bool { self == .empty }
}

public enum VFSQueueDecoder {
    public static func state(from data: Data) -> VFSQueueState {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return .indeterminate }
        return reply.queue.isEmpty ? .empty : .pending(count: reply.queue.count)
    }

    private struct Reply: Decodable {
        let queue: [Item]
    }

    private struct Item: Decodable {
        let name: String?
    }
}

public enum OpenFileScan: Sendable, Equatable {
    case idle
    case openFiles(count: Int)
    /// The scan could not prove the volume idle. Treated as busy.
    case indeterminate
}

/// Parses `lsof -nP +f -- <mountpoint>`. Only the exit code and stdout matter; stderr warnings are ignored.
public enum LsofOutputParser {
    public static func scan(_ result: CommandResult) -> OpenFileScan {
        guard !result.timedOut else { return .indeterminate }
        switch result.exitCode {
        case 1:
            return result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .idle : .indeterminate
        case 0:
            return scan(output: result.standardOutput)
        default:
            return .indeterminate
        }
    }

    static func scan(output: String) -> OpenFileScan {
        let lines = output.split(whereSeparator: \.isNewline).map(String.init)
        guard let header = lines.first.map(columns), let typeColumn = header.firstIndex(of: "TYPE"),
              header.first == "COMMAND" else {
            return .indeterminate
        }
        var regularFiles = 0
        for line in lines.dropFirst() {
            let fields = columns(line)
            guard fields.count > typeColumn else { return .indeterminate }
            if fields[typeColumn] == "REG" { regularFiles += 1 }
        }
        return regularFiles == 0 ? .idle : .openFiles(count: regularFiles)
    }

    private static func columns(_ line: String) -> [String] {
        line.split(whereSeparator: \.isWhitespace).map(String.init)
    }
}

/// Classifies `rclone lsd` failures into probe outcomes. The verdict names a cause the
/// user can act on, never the raw message, which may contain host names.
public enum ProbeOutcomeClassifier {
    static let configUnlockMarkers = [
        "password command failed", "couldn't decrypt configuration", "unable to decrypt configuration",
        "failed to decrypt", "wrong password", "failed to load config file",
    ]
    static let tlsCertificateMarkers = [
        "x509:", "failed to verify certificate", "certificate signed by unknown authority",
        "certificate has expired", "certificate is not valid", "certificate is valid for",
    ]
    static let tlsNotSpokenMarkers = [
        "first record does not look like a tls handshake", "server gave http response to https client",
    ]
    static let authenticationMarkers = [
        "status_logon_failure", "logon failure", "status_access_denied", "status_account",
        "401 unauthorized", "403 forbidden", "authentication failed", "permission denied",
        "unauthorized", "forbidden",
        "\": 530 ", "not logged in", "login incorrect", "login authentication failed",
    ]
    /// HTTP `403` is a refusal of access, not of the password, so it is told apart from `401`.
    static let forbiddenMarkers = ["403 forbidden"]
    static let unauthorizedMarkers = ["401 unauthorized"]
    static let networkMarkers = [
        "connection refused", "no route to host", "network is unreachable", "i/o timeout",
        "no such host", "context deadline exceeded", "connection reset", "tls handshake timeout",
        "host is down", "timeout awaiting", "dial tcp",
    ]
    static let notWebDAVMarkers = [
        "405 method not allowed", "501 not implemented", "xml syntax error",
    ]
    static let missingDirectoryMarkers = [
        "directory not found", "object not found", "status_object_name_not_found",
        "status_bad_network_name", "404 not found",
    ]

    static let rcloneDirectoryNotFoundExit: Int32 = 3
    static let rcloneTemporaryErrorExit: Int32 = 5
    static let rcloneFatalErrorExit: Int32 = 7

    static let ftpSessionRefusedMarker = "failed to make ftp connection"

    /// `folder` is the disk's shared folder; empty means the server root, shown as `/`.
    /// `ftpSecurity` is set for FTP routes, whose refusals depend on the mode.
    public static func classify(_ result: CommandResult, folder: String, ftpSecurity: FTPSecurity? = nil) -> ProbeResult {
        guard !result.timedOut else { return .unreachable }
        guard result.exitCode != 0 else { return .ok }
        let message = result.standardError.lowercased()

        if contains(message, configUnlockMarkers) { return .rejected(.configUnlockFailed) }
        if contains(message, tlsCertificateMarkers) { return .rejected(.endpoint(.tlsCertificateRejected)) }
        if contains(message, tlsNotSpokenMarkers) { return .rejected(.endpoint(.tlsNotSpoken)) }
        if ftpSecurity == .explicitTLS, refusedExplicitTLS(message) { return .rejected(.endpoint(.tlsNotSpoken)) }

        let isAuthenticationFailure = contains(message, authenticationMarkers)
        let looksLikeNetworkFailure = contains(message, networkMarkers) && !isAuthenticationFailure
        if result.exitCode == rcloneTemporaryErrorExit || looksLikeNetworkFailure { return .unreachable }

        if contains(message, forbiddenMarkers), !contains(message, unauthorizedMarkers) { return .rejected(.endpoint(.forbidden)) }
        if isAuthenticationFailure || result.exitCode == rcloneFatalErrorExit { return .rejected(.authentication) }
        if contains(message, notWebDAVMarkers) { return .rejected(.endpoint(.notWebDAV)) }
        if result.exitCode == rcloneDirectoryNotFoundExit || contains(message, missingDirectoryMarkers) {
            return .rejected(.expectedRootUnavailable(path: displayPath(folder)))
        }
        return .unreachable
    }

    /// A server without `AUTH TLS` answers the upgrade with a 5xx reply other than a login failure.
    static func refusedExplicitTLS(_ message: String) -> Bool {
        guard let range = message.range(of: ftpSessionRefusedMarker) else { return false }
        let tail = message[range.upperBound...]
        return tail.contains("\": 5") && !contains(String(tail), authenticationMarkers)
    }

    static func displayPath(_ folder: String) -> String {
        let trimmed = folder.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
        return trimmed.isEmpty ? "/" : trimmed
    }

    private static func contains(_ message: String, _ markers: [String]) -> Bool {
        markers.contains { message.contains($0) }
    }
}

public enum MountStartupFailure: Sendable, Equatable {
    case nfsMountFailed
    case mountPointNotEmpty
    case configUnlockFailed
    case authenticationRejected

    public var mountFailure: MountFailure {
        switch self {
        case .nfsMountFailed: .engineExited
        case .mountPointNotEmpty: .mountPointNotEmpty(entryCount: 1)
        case .configUnlockFailed: .configUnlockFailed
        case .authenticationRejected: .authenticationRejected
        }
    }
}

/// Scans `rclone nfsmount` stderr for fatal startup lines.
public enum MountStderrDiagnoser {
    public static func diagnose(_ stderr: String) -> MountStartupFailure? {
        let lowercased = stderr.lowercased()
        if lowercased.contains("is not empty, use --allow-non-empty") { return .mountPointNotEmpty }
        if ProbeOutcomeClassifier.configUnlockMarkers.contains(where: lowercased.contains) { return .configUnlockFailed }
        if lowercased.contains("status_logon_failure") || lowercased.contains("401 unauthorized") { return .authenticationRejected }
        if lowercased.contains("failed to mount nfs volume") { return .nfsMountFailed }
        return nil
    }
}

public struct RcloneVersionInfo: Sendable, Equatable {
    public var version: String
}

/// Parses the first line of `rclone version`, e.g. `rclone v1.76.0`.
public enum RcloneVersionParser {
    public static func parse(_ output: String) -> RcloneVersionInfo? {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let versionLine = lines.first(where: { $0.hasPrefix("rclone v") }),
              let version = versionLine.split(separator: " ").dropFirst().first.map(String.init) else {
            return nil
        }
        return RcloneVersionInfo(version: version)
    }
}

/// Reads `vfs/list`, e.g. `{"vfses":["loft_smb:volume1"]}`, to learn which route a live mount serves.
public enum VFSListDecoder {
    public static func route(from data: Data) -> RouteID? {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return nil }
        let routes = Set(reply.vfses.compactMap(RouteID.init(mountSource:)))
        return routes.count == 1 ? routes.first : nil
    }

    private struct Reply: Decodable {
        let vfses: [String]
    }
}
