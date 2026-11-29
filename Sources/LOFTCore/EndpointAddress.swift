import Foundation

/// The transport a WebDAV route speaks. HTTPS is the default; HTTP is only used when the user picks it.
public enum WebScheme: String, CaseIterable, Hashable, Codable, Sendable {
    case https
    case http

    public var displayName: String { rawValue.uppercased() }
}

/// Splits what a user types or pastes into an address field into its parts.
enum AddressText {
    struct Parts: Equatable {
        var scheme: String?
        var authority: String
        var path: String
    }

    static func split(_ text: String) -> Parts {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        var scheme: String?
        if let range = rest.range(of: "://") {
            scheme = rest[..<range.lowerBound].lowercased()
            rest = String(rest[range.upperBound...])
        }
        if scheme == nil { rest = String(rest.drop(while: { $0 == "/" })) }
        let authorityEnd = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
        var authority = String(rest[..<authorityEnd])
        if let at = authority.lastIndex(of: "@") {
            authority = String(authority[authority.index(after: at)...])
        }
        let path = String(rest[authorityEnd...].prefix(while: { $0 != "?" && $0 != "#" }))
        return Parts(scheme: scheme, authority: authority, path: normalizedFolder(path.removingPercentEncoding ?? path))
    }

    /// `/home//photos/` becomes `home/photos`; an empty result means the root.
    static func normalizedFolder(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .joined(separator: "/")
    }

    static func joinedFolder(_ first: String, _ second: String) -> String {
        [normalizedFolder(first), normalizedFolder(second)].filter { !$0.isEmpty }.joined(separator: "/")
    }
}

/// An SMB address as the user enters it: `nas.local`, `nas.local:4450` or a pasted `smb://nas.local/personal`.
public struct SMBAddress: Hashable, Sendable {
    public var host: String
    public var port: Int?
    public var folder: String

    public init(host: String, port: Int? = nil, folder: String = "") {
        self.host = host
        self.port = port
        self.folder = AddressText.normalizedFolder(folder)
    }

    /// A folder typed into the address wins only when the separate folder field is empty.
    public init(address: String, folder: String = "") {
        let parts = AddressText.split(address)
        let (host, port) = Self.hostAndPort(parts.authority)
        let explicitFolder = AddressText.normalizedFolder(folder)
        self.init(host: host, port: port, folder: explicitFolder.isEmpty ? parts.path : explicitFolder)
    }

    public init(_ endpoint: SMBEndpoint) {
        self.init(host: endpoint.host, port: endpoint.port, folder: endpoint.shareRoot)
    }

    /// The address field text: the host, with the port only when it isn't the SMB default.
    public var addressText: String {
        guard let port else { return host }
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    public var endpoint: SMBEndpoint {
        SMBEndpoint(host: host, shareRoot: folder, port: port)
    }

    static func hostAndPort(_ authority: String) -> (String, Int?) {
        if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
            let host = String(authority[authority.index(after: authority.startIndex)..<close])
            let tail = authority[authority.index(after: close)...]
            let port = tail.hasPrefix(":") ? Int(tail.dropFirst()).flatMap { (1...65_535).contains($0) ? $0 : nil } : nil
            return (host, port.flatMap(nonDefault))
        }
        let pieces = authority.split(separator: ":", omittingEmptySubsequences: false)
        if pieces.count == 2, let port = Int(pieces[1]), (1...65_535).contains(port) {
            return (String(pieces[0]), nonDefault(port))
        }
        return (authority, nil)
    }

    private static func nonDefault(_ port: Int) -> Int? {
        port == SMBEndpoint.defaultPort ? nil : port
    }
}

/// A WebDAV address split the way the settings form shows it: a scheme picker, `host[:port]` and a folder.
public struct WebDAVAddress: Hashable, Sendable {
    public var scheme: WebScheme
    public var authority: String
    public var folder: String

    public init(scheme: WebScheme = .https, authority: String, folder: String = "") {
        self.scheme = scheme
        self.authority = authority
        self.folder = AddressText.normalizedFolder(folder)
    }

    /// A scheme typed into the address overrides the picker, so a pasted `https://` never doubles up.
    public init(scheme: WebScheme = .https, address: String, folder: String = "") {
        let parts = AddressText.split(address)
        let pastedScheme = parts.scheme.flatMap(WebScheme.init(rawValue:))
        self.init(
            scheme: pastedScheme ?? scheme,
            authority: parts.authority,
            folder: AddressText.normalizedFolder(folder).isEmpty ? parts.path : AddressText.joinedFolder(parts.path, folder)
        )
    }

    public init(_ url: URL) {
        self.init(scheme: .https, address: url.absoluteString)
    }

    /// `nil` when the parts can't form a URL: no host, a stray space, or credentials or a path in the address.
    public var url: URL? {
        guard !authority.isEmpty, !authority.contains(where: \.isWhitespace),
              let base = URL(string: "\(scheme.rawValue)://\(authority)/"), base.host() != nil, base.user == nil
        else { return nil }
        return folder.isEmpty ? base : base.appending(path: folder, directoryHint: .notDirectory)
    }
}

extension WebDAVEndpoint {
    public init?(address: WebDAVAddress, vendor: String) {
        guard let url = address.url else { return nil }
        self.init(url: url, vendor: vendor)
    }

    public var address: WebDAVAddress { WebDAVAddress(url) }
}

/// An FTP address as the user enters it: `nas.example.com`, `nas.example.com:2121` or a pasted
/// `ftps://nas.example.com/home`. The port is kept only when it differs from the security mode's default.
public struct FTPAddress: Hashable, Sendable {
    public var security: FTPSecurity
    public var host: String
    public var port: Int?
    public var folder: String

    public init(security: FTPSecurity = .explicitTLS, host: String, port: Int? = nil, folder: String = "") {
        self.security = security
        self.host = host
        self.port = port == security.defaultPort ? nil : port
        self.folder = AddressText.normalizedFolder(folder)
    }

    /// `ftps://` selects implicit TLS and `ftp://` keeps the picked mode unless it was implicit TLS.
    public init(security: FTPSecurity = .explicitTLS, address: String) {
        let parts = AddressText.split(address)
        let pastedSecurity: FTPSecurity = switch parts.scheme {
        case "ftps": .implicitTLS
        case "ftp" where security == .implicitTLS: .explicitTLS
        default: security
        }
        let (host, port) = Self.hostAndPort(parts.authority)
        self.init(security: pastedSecurity, host: host, port: port, folder: parts.path)
    }

    public init(_ endpoint: FTPEndpoint) {
        self.init(security: endpoint.security, host: endpoint.host, port: endpoint.port)
    }

    public var addressText: String {
        guard let port else { return host }
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    /// `nil` without a usable host.
    public var endpoint: FTPEndpoint? {
        guard !host.isEmpty, !host.contains(where: \.isWhitespace) else { return nil }
        return FTPEndpoint(host: host, port: port, security: security)
    }

    static func hostAndPort(_ authority: String) -> (String, Int?) {
        func validPort<S: StringProtocol>(_ text: S) -> Int? {
            Int(text).flatMap { (1...65_535).contains($0) ? $0 : nil }
        }
        if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
            let host = String(authority[authority.index(after: authority.startIndex)..<close])
            let tail = authority[authority.index(after: close)...]
            return (host, tail.hasPrefix(":") ? validPort(tail.dropFirst()) : nil)
        }
        let pieces = authority.split(separator: ":", omittingEmptySubsequences: false)
        if pieces.count == 2, let port = validPort(pieces[1]) {
            return (String(pieces[0]), port)
        }
        return (authority, nil)
    }
}
