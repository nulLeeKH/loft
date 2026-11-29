import Foundation
import LOFTCore

/// How rclone obtains the config unlock secret: LOFT re-invokes itself in helper mode, or a throwaway
/// config reads a private one-time passphrase file that never reaches the keychain.
public struct ConfigSecretCommand: Sendable, Equatable {
    public static let helperVerb = "config-secret"
    static let fileReader = URL(filePath: "/bin/cat")

    public var executable: URL
    public var arguments: [String]

    public init(helperExecutable: URL, profileID: ProfileID) {
        executable = helperExecutable
        arguments = [Self.helperVerb, profileID.rawValue]
    }

    private init(executable: URL, arguments: [String]) {
        self.executable = executable
        self.arguments = arguments
    }

    public static func readingPassphrase(at file: URL) -> ConfigSecretCommand {
        ConfigSecretCommand(executable: fileReader, arguments: [file.path(percentEncoded: false)])
    }

    /// rclone splits `--password-command` CSV-style, so only double quotes protect spaces.
    public var passwordCommandValue: String {
        ([Self.csvQuoted(executable.path(percentEncoded: false))] + arguments.map(Self.csvQuotedIfNeeded)).joined(separator: " ")
    }

    public static func csvQuoted(_ field: String) -> String {
        "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    static func csvQuotedIfNeeded(_ field: String) -> String {
        field.contains(where: { $0 == " " || $0 == "\"" || $0 == "," }) ? csvQuoted(field) : field
    }
}

public struct RcloneMountOptions: Sendable, Equatable {
    public var cacheMaxSize = "10G"
    public var cacheMinFreeSpace = "20G"
    public var directoryCacheTime = "1m"
    public var connectTimeout = "5s"
    public var ioTimeout = "30s"
    /// Keeps NFS file handles valid across rclone restarts, so open Finder windows survive a reconnect.
    public var nfsHandleCache = "disk"
    /// rclone's NFS server has no lock manager; macOS must keep byte-range locks local.
    public var nfsMountOptions = ["locallocks"]
    public var logLevel = "ERROR"

    public init() {}

    public static let standard = RcloneMountOptions()
}

/// Pure argv assembly. Every invocation names the profile config explicitly
/// and no secret ever appears in arguments or environment.
public struct RcloneCommandBuilder: Sendable {
    public let rclone: URL
    public let paths: ProfilePaths
    public let secret: ConfigSecretCommand
    public let options: RcloneMountOptions
    public let home: String

    public init(
        rclone: URL,
        paths: ProfilePaths,
        secret: ConfigSecretCommand,
        options: RcloneMountOptions = .standard,
        home: String = NSHomeDirectory()
    ) {
        self.rclone = rclone
        self.paths = paths
        self.secret = secret
        self.options = options
        self.home = home
    }

    /// The disk's shared folder applies to every route alike: `loft_<route>:` for the whole server,
    /// `loft_<route>:home` for one folder. A share root saved by an older version still leads the path.
    public static func remotePath(for route: RouteConfig, profile: NASProfile, subpath: String = "") -> String {
        let legacyBase: String = switch route.endpoint {
        case .smb(let endpoint): trimmedSlashes(endpoint.shareRoot)
        case .webDAV, .ftp: ""
        }
        let joined = [legacyBase, trimmedSlashes(profile.folder), trimmedSlashes(subpath)]
            .filter { !$0.isEmpty }
            .joined(separator: "/")
        return "\(route.id.remoteName):\(joined)"
    }

    /// `rclone nfsmount` serves the remote over a loopback NFS server and mounts it with the built-in
    /// macOS NFS client: no third-party driver or system extension is involved.
    public func mount(_ route: RouteConfig, profile: NASProfile, mountPoint: URL) -> CommandInvocation {
        var arguments = [
            "nfsmount",
            Self.remotePath(for: route, profile: profile),
            mountPoint.plainPath,
            "--cache-dir", paths.cacheDirectory(for: route.id).plainPath,
            "--nfs-cache-type", options.nfsHandleCache,
            "--vfs-cache-mode", "writes",
            "--vfs-cache-max-size", options.cacheMaxSize,
            "--vfs-cache-min-free-space", options.cacheMinFreeSpace,
            "--dir-cache-time", options.directoryCacheTime,
            "--poll-interval", "0",
            "--umask", "077",
            "--dir-perms", "0700",
            "--file-perms", "0600",
            "--contimeout", options.connectTimeout,
            "--timeout", options.ioTimeout,
        ]
        for mountOption in options.nfsMountOptions {
            arguments += ["-o", mountOption]
        }
        arguments += [
            "--rc",
            "--rc-addr", "unix://\(paths.rcSocket.path(percentEncoded: false))",
            "--rc-no-auth",
            "--volname", profile.displayName,
            "--log-level", options.logLevel,
        ]
        return invocation(arguments)
    }

    public func listDirectories(_ route: RouteConfig, profile: NASProfile, subpath: String = "") -> CommandInvocation {
        invocation([
            "lsd",
            Self.remotePath(for: route, profile: profile, subpath: subpath),
            "--contimeout", options.connectTimeout,
            "--timeout", options.ioTimeout,
            "--low-level-retries", "1",
            "--retries", "1",
        ])
    }

    public func setConfigEncryption() -> CommandInvocation {
        invocation(["config", "encryption", "set"])
    }

    public func configDaemon() -> CommandInvocation {
        invocation([
            "rcd",
            "--rc-addr", "unix://\(paths.rcSocket.path(percentEncoded: false))",
            "--rc-no-auth",
            "--log-level", options.logLevel,
        ])
    }

    public static func version(rclone: URL, home: String = NSHomeDirectory()) -> CommandInvocation {
        CommandInvocation(
            executable: rclone,
            arguments: ["version", "--config", ""],
            environment: ChildEnvironment.minimal(home: home)
        )
    }

    private func invocation(_ arguments: [String]) -> CommandInvocation {
        let profileScoped = arguments + [
            "--config", paths.rcloneConfig.path(percentEncoded: false),
            "--password-command", secret.passwordCommandValue,
            "--ask-password=false",
        ]
        return CommandInvocation(executable: rclone, arguments: profileScoped, environment: ChildEnvironment.minimal(home: home))
    }

    private static func trimmedSlashes(_ text: String) -> String {
        text.split(separator: "/", omittingEmptySubsequences: true).joined(separator: "/")
    }
}
