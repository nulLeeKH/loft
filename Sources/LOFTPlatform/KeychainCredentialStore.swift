import Foundation
import LOFTCore
import Security

public enum KeychainError: Error, Sendable, Equatable {
    case randomGenerationFailed
    case unexpectedStatus(OSStatus)
    case itemNotFound
    case malformedItem
}

/// The narrow keychain surface LOFT needs. Swappable so tests never touch the real keychain.
public protocol KeychainAccessing: Sendable {
    func add(service: String, account: String, secret: Data) throws(KeychainError)
    func copy(service: String, account: String) throws(KeychainError) -> Data
    func exists(service: String, account: String) -> Bool
    func delete(service: String, account: String) throws(KeychainError)
}

public struct SystemKeychain: KeychainAccessing {
    public init() {}

    public func add(service: String, account: String, secret: Data) throws(KeychainError) {
        var attributes = baseQuery(service: service, account: account)
        attributes[kSecValueData as String] = secret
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
    static func generate() throws(KeychainError) -> Data {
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

    public init(
        keychain: any KeychainAccessing = SystemKeychain(),
        service: String = ConfigSecret.keychainService,
        accountService: String = AccountPassword.keychainService
    ) {
        self.keychain = keychain
        self.service = service
        self.accountService = accountService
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

    // MARK: - Account vault

    public func hasPassword(for account: AccountID) -> Bool {
        keychain.exists(service: accountService, account: account.rawValue)
    }

    /// Replaces any stored password. `password` is wiped before returning, success or not.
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

    public func login(for account: StoredAccount) throws(KeychainError) -> NASLogin {
        var secret = try keychain.copy(service: accountService, account: account.id.rawValue)
        defer { secret.resetBytes(in: secret.startIndex..<secret.endIndex) }
        return NASLogin(username: account.username, password: Array(secret))
    }

    public func deletePassword(for account: AccountID) throws(KeychainError) {
        try keychain.delete(service: accountService, account: account.rawValue)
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

    public init(keychain: any KeychainAccessing = SystemKeychain(), service: String = ConfigSecret.keychainService) {
        self.keychain = keychain
        self.service = service
    }

    public static func isHelperInvocation(_ arguments: [String]) -> Bool {
        arguments.dropFirst().first == ConfigSecretCommand.helperVerb
    }

    /// Writes the secret to `output` only. Failures write a fixed phrase to `errorOutput`, never the value.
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
        output.write(secret)
        output.write(Data("\n".utf8))
        return .success
    }
}
