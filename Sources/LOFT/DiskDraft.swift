import Foundation
import LOFTCore
import LOFTPlatform

enum DiskDraftError: Error, Equatable {
    case volumeNameInvalid
    case volumeNameTaken
    case noRoutes
    case smbHostMissing(position: Int)
    case webDAVAddressInvalid(position: Int)
    case ftpHostMissing(position: Int)
    case accountMissing(position: Int)

    var message: String {
        switch self {
        case .volumeNameInvalid: "Check the volume name. It can’t contain “/” or “:” or start with “.”."
        case .volumeNameTaken: "A disk with this name already exists."
        case .noRoutes: "Add at least one connection route."
        case .smbHostMissing(let position): "Route \(position): enter an SMB address."
        case .webDAVAddressInvalid(let position): "Route \(position): enter a WebDAV address such as nas.example.com:5006."
        case .ftpHostMissing(let position): "Route \(position): enter an FTP address such as nas.example.com."
        case .accountMissing(let position): "Route \(position): choose an account."
        }
    }
}

/// One editable route: an address and an account. The folder belongs to the whole disk.
/// Its position in `DiskDraft.routes` is its priority.
struct RouteDraft: Identifiable, Equatable {
    static let defaultWebDAVVendor = "other"

    let id: RouteID
    let mountProtocol: MountProtocol
    /// `host[:port]` for every protocol, with WebDAV's scheme in `scheme` and FTP's mode in `ftpSecurity`.
    /// It may hold a pasted full URL.
    var address = ""
    var scheme: WebScheme = .https
    var ftpSecurity: FTPSecurity = .explicitTLS
    var vendor = Self.defaultWebDAVVendor
    var accountID: AccountID?
    /// A per-route folder saved by an older version. The disk adopts it as its shared folder.
    private(set) var savedFolder = ""

    init(id: RouteID, mountProtocol: MountProtocol, accountID: AccountID? = nil) {
        self.id = id
        self.mountProtocol = mountProtocol
        self.accountID = accountID
    }

    init(_ config: RouteConfig) {
        self.init(id: config.id, mountProtocol: config.mountProtocol, accountID: config.accountID)
        switch config.endpoint {
        case .smb(let endpoint):
            let parsed = SMBAddress(endpoint)
            address = parsed.addressText
            savedFolder = parsed.folder
        case .webDAV(let endpoint):
            let parsed = endpoint.address
            scheme = parsed.scheme
            address = parsed.authority
            savedFolder = parsed.folder
            vendor = endpoint.vendor
        case .ftp(let endpoint):
            let parsed = FTPAddress(endpoint)
            ftpSecurity = parsed.security
            address = parsed.addressText
        }
    }

    /// Reduces a pasted full address such as `smb://nas.local/home` or `https://nas.example.com:5006/home`
    /// to its host, and returns the folder it named. Plain addresses are left as typed.
    @discardableResult
    mutating func absorbPastedAddress() -> String {
        guard address.contains("://") || address.contains("/") || address.contains("\\") else { return "" }
        switch mountProtocol {
        case .smb:
            let parsed = SMBAddress(address: address)
            address = parsed.addressText
            return parsed.folder
        case .webDAV:
            let parsed = WebDAVAddress(scheme: scheme, address: address)
            scheme = parsed.scheme
            address = parsed.authority
            return parsed.folder
        case .ftp:
            let parsed = FTPAddress(security: ftpSecurity, address: address)
            ftpSecurity = parsed.security
            address = parsed.addressText
            return parsed.folder
        }
    }

    func makeConfig(position: Int, knownAccounts: Set<AccountID>) throws(DiskDraftError) -> RouteConfig {
        let endpoint: RouteEndpoint
        switch mountProtocol {
        case .smb:
            let parsed = SMBAddress(address: address)
            guard !parsed.host.isEmpty, !parsed.host.contains(where: \.isWhitespace) else {
                throw .smbHostMissing(position: position)
            }
            endpoint = .smb(SMBEndpoint(host: parsed.host, shareRoot: "", port: parsed.port))
        case .webDAV:
            let parsed = WebDAVAddress(scheme: scheme, address: address)
            let hostOnly = WebDAVAddress(scheme: parsed.scheme, authority: parsed.authority)
            guard let webDAV = WebDAVEndpoint(address: hostOnly, vendor: vendor) else {
                throw .webDAVAddressInvalid(position: position)
            }
            endpoint = .webDAV(webDAV)
        case .ftp:
            guard let ftp = FTPAddress(security: ftpSecurity, address: address).endpoint else {
                throw .ftpHostMissing(position: position)
            }
            endpoint = .ftp(ftp)
        }
        guard let accountID, knownAccounts.contains(accountID) else { throw .accountMissing(position: position) }
        return RouteConfig(id: id, endpoint: endpoint, accountID: accountID)
    }
}

/// The editable, non-secret form of one disk. Passwords never pass through it: routes only point at accounts.
struct DiskDraft: Equatable {
    static let fallbackProfileID = ProfileID(rawValue: "nas")!

    var existingID: ProfileID?
    var volumeName = "NAS"
    /// Shared by every route. Empty mounts the whole server.
    var folder = ""
    var routes: [RouteDraft] = []
    var mode: ModePreference = .automatic
    /// The stored Connect or Disconnect choice. A new disk connects unless this is turned off before saving.
    var keepConnected = true

    init() {}

    init(_ profile: NASProfile, keepConnected: Bool = true) {
        existingID = profile.id
        self.keepConnected = keepConnected
        volumeName = profile.displayName
        routes = profile.routes.map(RouteDraft.init)
        let savedFolder = routes.map(\.savedFolder).first(where: { !$0.isEmpty }) ?? ""
        folder = profile.folder.isEmpty ? savedFolder : profile.folder
        mode = profile.effectiveModePreference
    }

    var isNew: Bool { existingID == nil }

    var normalizedFolder: String {
        folder.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "/")
    }

    /// Splits a pasted full address in one route. Its folder fills the disk's folder only while that is empty.
    mutating func absorbPastedAddress(in id: RouteID) {
        guard let index = routes.firstIndex(where: { $0.id == id }) else { return }
        let pastedFolder = routes[index].absorbPastedAddress()
        if normalizedFolder.isEmpty, !pastedFolder.isEmpty { folder = pastedFolder }
    }

    mutating func addRoute(_ mountProtocol: MountProtocol, accountID: AccountID? = nil) {
        let id = RouteID.generate(for: mountProtocol, avoiding: Set(routes.map(\.id)))
        routes.append(RouteDraft(id: id, mountProtocol: mountProtocol, accountID: accountID))
    }

    func canMoveRoute(_ id: RouteID, by offset: Int) -> Bool {
        guard let index = routes.firstIndex(where: { $0.id == id }) else { return false }
        return routes.indices.contains(index + offset)
    }

    mutating func moveRoute(_ id: RouteID, by offset: Int) {
        guard canMoveRoute(id, by: offset), let index = routes.firstIndex(where: { $0.id == id }) else { return }
        routes.swapAt(index, index + offset)
    }

    mutating func removeRoute(_ id: RouteID) {
        routes.removeAll { $0.id == id }
        if mode == .pinned(id) { mode = .automatic }
    }

    /// `otherDisks` excludes the disk being edited. `knownAccounts` holds every account a route may point at.
    /// A folder pasted into an address still counts when the folder field is empty.
    func makeProfile(otherDisks: [NASProfile], knownAccounts: Set<AccountID>) throws(DiskDraftError) -> NASProfile {
        guard let mountName = try? LOFTPaths.mountDirectoryName(for: volumeName) else { throw .volumeNameInvalid }
        let takenNames = Set(otherDisks.compactMap { try? LOFTPaths.mountDirectoryName(for: $0.displayName).lowercased() })
        guard !takenNames.contains(mountName.lowercased()) else { throw .volumeNameTaken }
        guard !routes.isEmpty else { throw .noRoutes }

        var absorbed = self
        for route in routes { absorbed.absorbPastedAddress(in: route.id) }
        var configs: [RouteConfig] = []
        for (index, route) in absorbed.routes.enumerated() {
            configs.append(try route.makeConfig(position: index + 1, knownAccounts: knownAccounts))
        }
        let profile = NASProfile(
            id: existingID ?? Self.profileID(for: volumeName, avoiding: Set(otherDisks.map(\.id))),
            displayName: mountName,
            routes: configs,
            folder: absorbed.normalizedFolder,
            modePreference: mode
        )
        var normalized = profile
        normalized.modePreference = profile.effectiveModePreference
        return normalized
    }

    static func profileID(for volumeName: String, avoiding taken: Set<ProfileID> = []) -> ProfileID {
        let slug = volumeName.lowercased()
            .map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }
            .reduce(into: "") { slug, character in
                if character == "-", slug.hasSuffix("-") || slug.isEmpty { return }
                slug.append(character)
            }
        let trimmedSlug = String(slug.prefix(ProfileID.maximumLength)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let base = ProfileID(rawValue: trimmedSlug) ?? fallbackProfileID
        guard taken.contains(base) else { return base }
        for number in 2... {
            let suffix = "-\(number)"
            let stem = String(base.rawValue.prefix(ProfileID.maximumLength - suffix.count))
            if let candidate = ProfileID(rawValue: stem + suffix), !taken.contains(candidate) { return candidate }
        }
        return base
    }
}

enum AccountDraftError: Error, Equatable {
    case usernameMissing
    case passwordMissing

    var message: String {
        switch self {
        case .usernameMissing: "Enter a username."
        case .passwordMissing: "Enter a password."
        }
    }
}

struct AccountDraft: Equatable {
    var existingID: AccountID?
    var label = ""
    var username = ""

    init() {}

    init(_ account: StoredAccount) {
        existingID = account.id
        label = account.label
        username = account.username
    }

    var isNew: Bool { existingID == nil }

    /// An empty label falls back to the username, so the simplest form is just username and password.
    func makeAccount(hasPassword: Bool, taken: Set<AccountID>) throws(AccountDraftError) -> StoredAccount {
        guard !username.trimmed.isEmpty else { throw .usernameMissing }
        guard hasPassword else { throw .passwordMissing }
        return StoredAccount(
            id: existingID ?? AccountID.generate(avoiding: taken),
            label: label.trimmed.isEmpty ? username.trimmed : label.trimmed,
            username: username.trimmed
        )
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
