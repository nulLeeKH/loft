import Foundation
import LOFTCore
import Security
import Synchronization

public enum KeychainError: Error, Sendable, Equatable {
    case randomGenerationFailed
    case unexpectedStatus(OSStatus)
    case itemNotFound
    case malformedItem
    /// A re-seal removed the old item but could not write it back.
    case resealFailed
}

/// The narrow keychain surface LOFT needs. Swappable so tests never touch the real keychain.
/// `seal` names the build that wrote an item; it is stored as a plain attribute, never as a secret.
public protocol KeychainAccessing: Sendable {
    func add(service: String, account: String, secret: Data, seal: String?) throws(KeychainError)
    func copy(service: String, account: String) throws(KeychainError) -> Data
    func exists(service: String, account: String) -> Bool
    func delete(service: String, account: String) throws(KeychainError)
    /// Reads only the item's attributes, which never raises a keychain prompt.
    func seal(service: String, account: String) -> String?
}

extension KeychainAccessing {
    public func add(service: String, account: String, secret: Data) throws(KeychainError) {
        try add(service: service, account: account, secret: secret, seal: BuildSeal.current)
    }
}

/// Identifies the running binary. An ad-hoc signature changes with every build, and the keychain trusts
/// the binary that created an item, so an item sealed by another build may prompt on every read.
public enum BuildSeal {
    public static let current: String = codeDirectoryHash() ?? executableFingerprint()

    private static func codeDirectoryHash() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, [], &information) == errSecSuccess,
              let details = information as? [String: Any],
              let unique = details[kSecCodeInfoUnique as String] as? Data, !unique.isEmpty else { return nil }
        return "cdhash:" + unique.map { String(format: "%02x", $0) }.joined()
    }

    private static func executableFingerprint() -> String {
        let executable = Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])
        let attributes = try? FileManager.default.attributesOfItem(atPath: executable.path(percentEncoded: false))
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        return "file:\(size):\(Int64(modified))"
    }
}

/// Re-writes a keychain item the first time it is read by a build other than the one that wrote it, so
/// the item then belongs to the running binary: one "Allow" ends the prompts for this build, the
/// `config-secret` helper included. Remembers what it already handled for the rest of the launch.
public final class KeychainResealer: Sendable {
    public static let shared = KeychainResealer()

    private let build: String
    private let handled = Mutex<Set<String>>([])

    public init(build: String = BuildSeal.current) {
        self.build = build
    }

    /// `secret` must be the item's current value, just read. On failure the item is left absent rather
    /// than half-written, and the error says so; the caller still holds the value it read.
    public func resealIfNeeded(_ keychain: any KeychainAccessing, service: String, account: String, secret: Data) throws(KeychainError) {
        let key = "\(service)\u{1F}\(account)"
        guard !handled.withLock({ $0.contains(key) }) else { return }
        if keychain.seal(service: service, account: account) != build {
            try keychain.delete(service: service, account: account)
            guard writeBack(keychain, service: service, account: account, secret: secret) else { throw .resealFailed }
        }
        handled.withLock { _ = $0.insert(key) }
    }

    /// Reads only the item's seal attribute, which never prompts.
    public func needsReseal(_ keychain: any KeychainAccessing, service: String, account: String) -> Bool {
        let key = "\(service)\u{1F}\(account)"
        guard !handled.withLock({ $0.contains(key) }) else { return false }
        return keychain.exists(service: service, account: account) && keychain.seal(service: service, account: account) != build
    }

    /// Tries twice. A duplicate means another LOFT process re-sealed the same item in the meantime.
    private func writeBack(_ keychain: any KeychainAccessing, service: String, account: String, secret: Data) -> Bool {
        for _ in 0..<2 {
            do {
                try keychain.add(service: service, account: account, secret: secret, seal: build)
                return true
            } catch .unexpectedStatus(errSecDuplicateItem) {
                return true
            } catch {
                continue
            }
        }
        return false
    }
}

public struct SystemKeychain: KeychainAccessing {
    public init() {}

    public func add(service: String, account: String, secret: Data, seal: String?) throws(KeychainError) {
        var attributes = baseQuery(service: service, account: account)
        attributes[kSecValueData as String] = secret
        if let seal { attributes[kSecAttrGeneric as String] = Data(seal.utf8) }
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        attributes[kSecAttrLabel as String] = service == AccountPassword.keychainService
            ? "LOFT account password"
            : "LOFT config unlock secret"
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw .unexpectedStatus(status) }
    }

    public func copy(service: String, account: String) throws(KeychainError) -> Data {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status != errSecItemNotFound else { throw .itemNotFound }
        guard status == errSecSuccess else { throw .unexpectedStatus(status) }
        guard let data = result as? Data else { throw .malformedItem }
        return data
    }

    public func exists(service: String, account: String) -> Bool {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    public func delete(service: String, account: String) throws(KeychainError) {
        let status = SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw .unexpectedStatus(status) }
    }

    public func seal(service: String, account: String) -> String? {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let attributes = result as? [String: Any],
              let seal = attributes[kSecAttrGeneric as String] as? Data else { return nil }
        return String(decoding: seal, as: UTF8.self)
    }

    private func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }
}

public enum ConfigSecret {
    public static let keychainService = "com.burgess1977.loft.config-secret"
    public static let randomByteCount = 48

    /// URL-safe base64 of fresh random bytes. The value never leaves keychain, helper stdout and rclone.
    public static func generate() throws(KeychainError) -> Data {
        var bytes = [UInt8](repeating: 0, count: randomByteCount)
        defer { for index in bytes.indices { bytes[index] = 0 } }
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw .randomGenerationFailed
        }
        let encoded = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return Data(encoded.utf8)
    }
}

public enum AccountPassword {
    public static let keychainService = "com.burgess1977.loft.account"
}

/// `CredentialStore` over the login keychain. It deliberately offers no way to read the config secret.
/// Account passwords are readable only as a wipeable `NASLogin`, to write them into an encrypted rclone config.
public struct KeychainCredentialStore: CredentialStore {
    private let keychain: any KeychainAccessing
    private let service: String
    private let accountService: String
    private let resealer: KeychainResealer

    public init(
        keychain: any KeychainAccessing = SystemKeychain(),
        service: String = ConfigSecret.keychainService,
        accountService: String = AccountPassword.keychainService,
        resealer: KeychainResealer = .shared
    ) {
        self.keychain = keychain
        self.service = service
        self.accountService = accountService
        self.resealer = resealer
    }

    public func hasConfigSecret(for profile: ProfileID) async -> Bool {
        keychain.exists(service: service, account: profile.rawValue)
    }

    /// Keeps an existing secret: replacing it would orphan the config that secret encrypts.
    public func createConfigSecret(for profile: ProfileID) async throws {
        guard !keychain.exists(service: service, account: profile.rawValue) else { return }
        try keychain.add(service: service, account: profile.rawValue, secret: ConfigSecret.generate())
    }

    /// Before the first encrypted config exists nothing depends on the secret, so it is created afresh.
    /// The new item then belongs to the running build: an ad-hoc signature changes with every build, and
    /// an item made by an earlier build would make the `config-secret` helper wait on a keychain prompt.
    public func prepareConfigSecret(for profile: ProfileID, encryptedConfigExists: Bool) async throws {
        if encryptedConfigExists {
            try await createConfigSecret(for: profile)
            return
        }
        try keychain.delete(service: service, account: profile.rawValue)
        try keychain.add(service: service, account: profile.rawValue, secret: ConfigSecret.generate())
    }

    public func deleteConfigSecret(for profile: ProfileID) async throws {
        try keychain.delete(service: service, account: profile.rawValue)
    }

    /// Replaces the secret with a fresh one owned by the running build. Only for a disk whose encrypted
    /// config can no longer be unlocked and is about to be rebuilt from its profile and the account pool.
    public func regenerateConfigSecret(for profile: ProfileID) async throws {
        try keychain.delete(service: service, account: profile.rawValue)
        try keychain.add(service: service, account: profile.rawValue, secret: ConfigSecret.generate())
    }

    // MARK: - Account vault

    public func hasPassword(for account: AccountID) -> Bool {
        keychain.exists(service: accountService, account: account.rawValue)
    }

    /// Replaces any stored password, sealed by the running build. `password` is wiped before returning, success or not.
    public func savePassword(_ password: inout [UInt8], for account: AccountID) throws(KeychainError) {
        var secret = Data(password)
        defer {
            secret.resetBytes(in: secret.startIndex..<secret.endIndex)
            for index in password.indices { password[index] = 0 }
            password.removeAll()
        }
        try keychain.delete(service: accountService, account: account.rawValue)
        try keychain.add(service: accountService, account: account.rawValue, secret: secret)
    }

    /// A password last written by another build is re-sealed on the way, so the next read is silent.
    /// A failed re-seal does not fail the login: the password just read is still returned.
    public func login(for account: StoredAccount) throws(KeychainError) -> NASLogin {
        var secret = try keychain.copy(service: accountService, account: account.id.rawValue)
        defer { secret.resetBytes(in: secret.startIndex..<secret.endIndex) }
        try? resealer.resealIfNeeded(keychain, service: accountService, account: account.id.rawValue, secret: secret)
        return NASLogin(username: account.username, password: Array(secret))
    }

    public func deletePassword(for account: AccountID) throws(KeychainError) {
        try keychain.delete(service: accountService, account: account.rawValue)
    }

    // MARK: - Re-sealing

    /// Re-seals every stored password and config secret another build wrote, in one pass, so macOS asks
    /// right after an update instead of at some later first use. Returns how many items were re-sealed.
    @discardableResult
    public func resealAllIfNeeded(accounts: [AccountID], profiles: [ProfileID]) -> Int {
        let items = accounts.map { (accountService, $0.rawValue) } + profiles.map { (service, $0.rawValue) }
        return items.filter { resealIfNeeded(service: $0.0, account: $0.1) }.count
    }

    private func resealIfNeeded(service: String, account: String) -> Bool {
        guard resealer.needsReseal(keychain, service: service, account: account),
              var secret = try? keychain.copy(service: service, account: account) else { return false }
        defer { secret.resetBytes(in: secret.startIndex..<secret.endIndex) }
        return (try? resealer.resealIfNeeded(keychain, service: service, account: account, secret: secret)) != nil
    }
}

/// The only reader of the config secret: LOFT's own `config-secret` helper mode.
public struct ConfigSecretHelper: Sendable {
    public enum ExitCode: Int32, Sendable {
        case success = 0
        case usage = 64
        case unavailable = 69
    }

    private let keychain: any KeychainAccessing
    private let service: String
    private let resealer: KeychainResealer

    public init(
        keychain: any KeychainAccessing = SystemKeychain(),
        service: String = ConfigSecret.keychainService,
        resealer: KeychainResealer = .shared
    ) {
        self.keychain = keychain
        self.service = service
        self.resealer = resealer
    }

    public static func isHelperInvocation(_ arguments: [String]) -> Bool {
        arguments.dropFirst().first == ConfigSecretCommand.helperVerb
    }

    /// Writes the secret to `output` only, re-sealing it first when another build wrote it. Failures write a fixed phrase to `errorOutput`, never the value.
    public func run(arguments: [String], output: FileHandle = .standardOutput, errorOutput: FileHandle = .standardError) -> ExitCode {
        let helperArguments = Array(arguments.dropFirst())
        guard helperArguments.count == 2, helperArguments[0] == ConfigSecretCommand.helperVerb,
              let profileID = ProfileID(rawValue: helperArguments[1]) else {
            errorOutput.write(Data("usage: config-secret <profile-id>\n".utf8))
            return .usage
        }
        guard var secret = try? keychain.copy(service: service, account: profileID.rawValue) else {
            errorOutput.write(Data("config secret unavailable\n".utf8))
            return .unavailable
        }
        defer { secret.resetBytes(in: secret.startIndex..<secret.endIndex) }
        try? resealer.resealIfNeeded(keychain, service: service, account: profileID.rawValue, secret: secret)
        output.write(secret)
        output.write(Data("\n".utf8))
        return .success
    }
}
