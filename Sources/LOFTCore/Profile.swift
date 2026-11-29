import Foundation

/// Lowercase ASCII letters, digits and `-`: safe as a folder name, keychain account and rclone remote suffix.
enum Slug {
    private static let allowedCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789-")

    static func isValid(_ text: String, maximumLength: Int) -> Bool {
        !text.isEmpty && text.count <= maximumLength && text.allSatisfy(allowedCharacters.contains)
    }

    static func randomSuffix(length: Int = 6) -> String {
        String(UUID().uuidString.lowercased().filter(\.isHexDigit).prefix(length))
    }
}

public struct ProfileID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public static let maximumLength = 16

    public let rawValue: String

    public init?(rawValue: String) {
        guard Slug.isValid(rawValue, maximumLength: Self.maximumLength) else { return nil }
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// Identifies one way of reaching a disk. It names the route's cache folder and rclone remote,
/// so it never changes after creation.
public struct RouteID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public static let maximumLength = 16

    /// The identifiers profiles created before route lists existed used for their SMB and WebDAV routes.
    public static let smb = RouteID(rawValue: "smb")!
    public static let webDAV = RouteID(rawValue: "webdav")!

    public let rawValue: String

    public init?(rawValue: String) {
        guard Slug.isValid(rawValue, maximumLength: Self.maximumLength) else { return nil }
        self.rawValue = rawValue
    }

    /// A fresh identifier such as `webdav-3f9a1c`, so a new route never inherits an old route's cache.
    public static func generate(for mountProtocol: MountProtocol, avoiding taken: Set<RouteID> = []) -> RouteID {
        while true {
            let candidate = RouteID(rawValue: "\(mountProtocol.slug)-\(Slug.randomSuffix())")!
            if !taken.contains(candidate) { return candidate }
        }
    }

    public var description: String { rawValue }
}

public struct AccountID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public static let maximumLength = 24

    public let rawValue: String

    public init?(rawValue: String) {
        guard Slug.isValid(rawValue, maximumLength: Self.maximumLength) else { return nil }
        self.rawValue = rawValue
    }

    public static func generate(avoiding taken: Set<AccountID> = []) -> AccountID {
        while true {
            let candidate = AccountID(rawValue: "account-\(Slug.randomSuffix(length: 8))")!
            if !taken.contains(candidate) { return candidate }
        }
    }

    public var description: String { rawValue }
}

/// A reusable login. The password is never part of this value: it lives in the keychain
/// and, for each route that uses it, in the profile's encrypted rclone config.
public struct StoredAccount: Hashable, Codable, Identifiable, Sendable {
    public let id: AccountID
    public var label: String
    public var username: String

    public init(id: AccountID, label: String, username: String) {
        self.id = id
        self.label = label
        self.username = username
    }
}

public enum MountProtocol: String, CaseIterable, Hashable, Codable, Sendable {
    case smb
    case webDAV
    case ftp

    public var connectedState: ConnectionState { .connected(self) }

    var slug: String {
        switch self {
        case .smb: "smb"
        case .webDAV: "webdav"
        case .ftp: "ftp"
        }
    }
}

/// An empty `shareRoot` mounts the whole server, so every share appears as a top-level folder.
public struct SMBEndpoint: Hashable, Codable, Sendable {
    public static let defaultPort = 445

    public var host: String
    public var shareRoot: String
    /// `nil` means the SMB default, 445.
    public var port: Int?

    public init(host: String, shareRoot: String = "", port: Int? = nil) {
        self.host = host
        self.shareRoot = shareRoot
        self.port = port
    }

    public var effectivePort: Int { port ?? Self.defaultPort }
}

public struct WebDAVEndpoint: Hashable, Codable, Sendable {
    public var url: URL
    public var vendor: String

    public init(url: URL, vendor: String) {
        self.url = url
        self.vendor = vendor
    }
}

/// How an FTP route protects its control and data connections. Explicit TLS is the default.
public enum FTPSecurity: String, CaseIterable, Hashable, Codable, Sendable {
    case explicitTLS
    case implicitTLS
    case plain

    public var defaultPort: Int {
        switch self {
        case .explicitTLS, .plain: 21
        case .implicitTLS: 990
        }
    }

    public var usesTLS: Bool { self != .plain }
}

public struct FTPEndpoint: Hashable, Codable, Sendable {
    public var host: String
    /// `nil` means the default port of `security`: 21, or 990 for implicit TLS.
    public var port: Int?
    public var security: FTPSecurity

    public init(host: String, port: Int? = nil, security: FTPSecurity = .explicitTLS) {
        self.host = host
        self.port = port
        self.security = security
    }

    public var effectivePort: Int { port ?? security.defaultPort }

    private enum CodingKeys: String, CodingKey {
        case host, port, security
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        host = try container.decode(String.self, forKey: .host)
        port = try container.decodeIfPresent(Int.self, forKey: .port)
        security = try container.decodeIfPresent(FTPSecurity.self, forKey: .security) ?? .explicitTLS
    }
}

public enum RouteEndpoint: Hashable, Codable, Sendable {
    case smb(SMBEndpoint)
    case webDAV(WebDAVEndpoint)
    case ftp(FTPEndpoint)

    public var mountProtocol: MountProtocol {
        switch self {
        case .smb: .smb
        case .webDAV: .webDAV
        case .ftp: .ftp
        }
    }
}

/// The identity the state machine reasons about: which route, and which protocol it speaks.
public struct Route: Hashable, Sendable {
    public let id: RouteID
    public let mountProtocol: MountProtocol

    public init(id: RouteID, mountProtocol: MountProtocol) {
        self.id = id
        self.mountProtocol = mountProtocol
    }

    public static let legacySMB = Route(id: .smb, mountProtocol: .smb)
    public static let legacyWebDAV = Route(id: .webDAV, mountProtocol: .webDAV)
}

public struct RouteConfig: Hashable, Codable, Identifiable, Sendable {
    public let id: RouteID
    public var endpoint: RouteEndpoint
    public var accountID: AccountID

    public init(id: RouteID, endpoint: RouteEndpoint, accountID: AccountID) {
        self.id = id
        self.endpoint = endpoint
        self.accountID = accountID
    }

    public var mountProtocol: MountProtocol { endpoint.mountProtocol }
    public var ftpSecurity: FTPSecurity? {
        if case .ftp(let endpoint) = endpoint { endpoint.security } else { nil }
    }
    public var route: Route { Route(id: id, mountProtocol: mountProtocol) }
}

public enum ModePreference: Hashable, Codable, Sendable {
    /// Walks the user's priority list and moves back up to a better route once the volume is idle.
    case automatic
    case pinned(RouteID)

    public func allows(_ route: RouteID) -> Bool {
        switch self {
        case .automatic: true
        case .pinned(let pinned): pinned == route
        }
    }
}

public struct NASProfile: Equatable, Codable, Identifiable, Sendable {
    public let id: ProfileID
    public var displayName: String
    /// Ordered by the user's priority: the first route is tried first.
    public var routes: [RouteConfig]
    /// The folder every route mounts and probes, such as `home`. Empty mounts the whole server.
    public var folder: String
    public var modePreference: ModePreference

    public init(
        id: ProfileID,
        displayName: String,
        routes: [RouteConfig],
        folder: String = "",
        modePreference: ModePreference
    ) {
        self.id = id
        self.displayName = displayName
        self.routes = routes
        self.folder = AddressText.normalizedFolder(folder)
        self.modePreference = modePreference
    }

    /// How the folder reads in messages: `home`, or `/` for the whole server.

    public var configuredRoutes: [Route] { routes.map(\.route) }

    public func route(_ id: RouteID) -> RouteConfig? {
        routes.first { $0.id == id }
    }

    public func uses(_ account: AccountID) -> Bool {
        routes.contains { $0.accountID == account }
    }

    /// A pin to a route that no longer exists falls back to automatic.
    public var effectiveModePreference: ModePreference {
        if case .pinned(let route) = modePreference, self.route(route) == nil { return .automatic }
        return modePreference
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, routes, folder, modePreference
        case smb, webDAV
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(ProfileID.self, forKey: .id)
        displayName = try container.decode(String.self, forKey: .displayName)
        folder = AddressText.normalizedFolder(try container.decodeIfPresent(String.self, forKey: .folder) ?? "")
        if let routes = try container.decodeIfPresent([RouteConfig].self, forKey: .routes) {
            self.routes = routes
            modePreference = try container.decodeIfPresent(ModePreference.self, forKey: .modePreference) ?? .automatic
        } else {
            let legacy = try LegacyProfileFields(from: container)
            routes = legacy.routes
            modePreference = legacy.modePreference
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(routes, forKey: .routes)
        try container.encode(folder, forKey: .folder)
        try container.encode(modePreference, forKey: .modePreference)
    }

    /// Reads profiles saved as "SMB required, WebDAV optional". The legacy route identifiers keep
    /// pointing at the same cache folders and rclone remotes, so unsent changes stay where they were.
    private struct LegacyProfileFields {
        static let legacyAccount = AccountID(rawValue: "legacy")!

        var routes: [RouteConfig]
        var modePreference: ModePreference

        init(from container: KeyedDecodingContainer<CodingKeys>) throws {
            let smb = try container.decode(SMBEndpoint.self, forKey: .smb)
            let webDAV = try container.decodeIfPresent(WebDAVEndpoint.self, forKey: .webDAV)
            routes = [RouteConfig(id: .smb, endpoint: .smb(smb), accountID: Self.legacyAccount)]
            if let webDAV {
                routes.append(RouteConfig(id: .webDAV, endpoint: .webDAV(webDAV), accountID: Self.legacyAccount))
            }
            let legacyMode = try container.decodeIfPresent(String.self, forKey: .modePreference)
            modePreference = switch legacyMode {
            case "smbOnly": .pinned(.smb)
            case "webDAVOnly" where webDAV != nil: .pinned(.webDAV)
            default: .automatic
            }
        }
    }
}
