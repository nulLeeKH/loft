import Foundation
import LOFTCore
import Testing
@testable import LOFTPlatform

@Suite struct KeychainCredentialStoreTests {
    @Test func createsAURLSafeRandomSecretOnce() async throws {
        let keychain = InMemoryKeychain()
        let store = KeychainCredentialStore(keychain: keychain)
        #expect(await !store.hasConfigSecret(for: Sample.profileID))

        try await store.createConfigSecret(for: Sample.profileID)
        let first = try #require(keychain.storedSecrets.first)
        try await store.createConfigSecret(for: Sample.profileID)

        #expect(await store.hasConfigSecret(for: Sample.profileID))
        #expect(keychain.storedSecrets == [first])
        #expect(first.count == 64)
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)
        #expect(first.allSatisfy(allowed.contains))
    }

    @Test func secretIsRenewedOnlyWhileNoEncryptedConfigDependsOnIt() async throws {
        let keychain = InMemoryKeychain()
        let store = KeychainCredentialStore(keychain: keychain)
        try await store.createConfigSecret(for: Sample.profileID)
        let original = try #require(keychain.storedSecrets.first)

        try await store.prepareConfigSecret(for: Sample.profileID, encryptedConfigExists: true)
        #expect(keychain.storedSecrets == [original])

        try await store.prepareConfigSecret(for: Sample.profileID, encryptedConfigExists: false)
        #expect(keychain.storedSecrets.count == 1)
        #expect(keychain.storedSecrets.first != original)
    }

    @Test func secretsDifferPerProfile() async throws {
        let keychain = InMemoryKeychain()
        let store = KeychainCredentialStore(keychain: keychain)
        try await store.createConfigSecret(for: Sample.profileID)
        try await store.createConfigSecret(for: ProfileID(rawValue: "office")!)

        #expect(Set(keychain.storedSecrets).count == 2)
    }

    @Test func accountPasswordsAreSeparateFromConfigSecretsAndWiped() async throws {
        let keychain = InMemoryKeychain()
        let store = KeychainCredentialStore(keychain: keychain)
        let account = StoredAccount(id: Sample.account, label: "Owner", username: "owner")
        var password = Array(Sample.nasPassword.utf8)
        #expect(!store.hasPassword(for: account.id))

        try store.savePassword(&password, for: account.id)

        #expect(password.isEmpty)
        #expect(store.hasPassword(for: account.id))
        #expect(await !store.hasConfigSecret(for: Sample.profileID))
        let login = try store.login(for: account)
        #expect(login.username == "owner")
        #expect(login.password == Array(Sample.nasPassword.utf8))
    }

    @Test func savingAnAccountPasswordAgainReplacesIt() throws {
        let keychain = InMemoryKeychain()
        let store = KeychainCredentialStore(keychain: keychain)
        let account = StoredAccount(id: Sample.account, label: "Owner", username: "owner")
        var first = Array("first".utf8)
        var second = Array("second".utf8)

        try store.savePassword(&first, for: account.id)
        try store.savePassword(&second, for: account.id)

        #expect(try store.login(for: account).password == Array("second".utf8))
        try store.deletePassword(for: account.id)
        #expect(!store.hasPassword(for: account.id))
        #expect(throws: KeychainError.itemNotFound) { try store.login(for: account) }
    }

    @Test func oneAccountServesSeveralRoutesWithTheirOwnRemotes() throws {
        let second = RouteConfig(
            id: RouteID(rawValue: "webdav-9b3e10")!,
            endpoint: .webDAV(WebDAVEndpoint(url: URL(string: "https://backup.example.org/")!, vendor: "other")),
            accountID: Sample.account
        )
        let login = NASLogin(username: "owner", password: Array("pw".utf8))
        let names = try [Sample.webDAVRoute, second].map { route in
            let body = RemoteRequestBody.make(route: route, login: login)
            let decoded = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            return decoded["name"] as? String
        }
        #expect(names == ["loft_webdav", "loft_webdav-9b3e10"])
    }

    @Test func deleteRemovesTheSecret() async throws {
        let store = KeychainCredentialStore(keychain: InMemoryKeychain())
        try await store.createConfigSecret(for: Sample.profileID)

        try await store.deleteConfigSecret(for: Sample.profileID)

        #expect(await !store.hasConfigSecret(for: Sample.profileID))
    }
}

@Suite struct ConfigSecretHelperTests {
    private func capture(_ body: (FileHandle, FileHandle) -> ConfigSecretHelper.ExitCode) -> (ConfigSecretHelper.ExitCode, String, String) {
        let output = Pipe()
        let errorOutput = Pipe()
        let code = body(output.fileHandleForWriting, errorOutput.fileHandleForWriting)
        try? output.fileHandleForWriting.close()
        try? errorOutput.fileHandleForWriting.close()
        return (
            code,
            String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
            String(decoding: errorOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        )
    }

    @Test func printsTheSecretToStdoutOnly() throws {
        let keychain = InMemoryKeychain()
        try keychain.add(service: ConfigSecret.keychainService, account: Sample.profileID.rawValue, secret: Data(Sample.configSecret.utf8))
        let helper = ConfigSecretHelper(keychain: keychain)

        let (code, output, errorOutput) = capture { helper.run(arguments: ["LOFT", "config-secret", "home-nas"], output: $0, errorOutput: $1) }

        #expect(code == .success)
        #expect(output == Sample.configSecret + "\n")
        #expect(errorOutput.isEmpty)
    }

    @Test func missingSecretFailsWithoutLeakingAnything() {
        let helper = ConfigSecretHelper(keychain: InMemoryKeychain())

        let (code, output, errorOutput) = capture { helper.run(arguments: ["LOFT", "config-secret", "home-nas"], output: $0, errorOutput: $1) }

        #expect(code == .unavailable)
        #expect(output.isEmpty)
        #expect(errorOutput == "config secret unavailable\n")
    }

    @Test(arguments: [["LOFT", "config-secret"], ["LOFT", "config-secret", "Bad Slug"], ["LOFT", "config-secret", "a", "b"]])
    func malformedInvocationsAreUsageErrors(arguments: [String]) {
        let (code, output, _) = capture { ConfigSecretHelper(keychain: InMemoryKeychain()).run(arguments: arguments, output: $0, errorOutput: $1) }
        #expect(code == .usage)
        #expect(output.isEmpty)
    }

    @Test func recognisesHelperMode() {
        #expect(ConfigSecretHelper.isHelperInvocation(["/Applications/LOFT.app/Contents/MacOS/LOFT", "config-secret", "home-nas"]))
        #expect(!ConfigSecretHelper.isHelperInvocation(["/Applications/LOFT.app/Contents/MacOS/LOFT"]))
        #expect(!ConfigSecretHelper.isHelperInvocation(["LOFT", "-NSDocumentRevisionsDebugMode", "YES"]))
    }
}

@Suite struct RcloneConfigWriterTests {
    private func makeWriter(_ temporary: TemporaryDirectory, runner: ScriptedCommandRunner) -> RcloneConfigWriter {
        let paths = LOFTPaths(home: temporary.url)
        let builder = RcloneCommandBuilder(
            rclone: URL(filePath: "/nonexistent/rclone"),
            paths: paths.profile(Sample.profileID),
            secret: ConfigSecretCommand(helperExecutable: URL(filePath: "/Applications/LOFT.app/Contents/MacOS/LOFT"), profileID: Sample.profileID),
            home: temporary.path
        )
        return RcloneConfigWriter(builder: builder, store: ProfileStore(paths: paths), runner: runner, timeout: .seconds(1))
    }

    private func login() -> NASLogin {
        NASLogin(username: "someone", password: Array(Sample.nasPassword.utf8))
    }

    /// rclone exits 0 even when it wrote nothing, so a missing marker is an encryption failure.
    @Test func missingEncryptionMarkerLeavesNoConfigBehind() async throws {
        let temporary = try TemporaryDirectory()
        let runner = ScriptedCommandRunner(fallback: CommandResult(exitCode: 0))
        let writer = makeWriter(temporary, runner: runner)
        var nasLogin = login()

        await #expect(throws: ConfigWriterError.encryptionFailed(EncryptionFailure(rcloneExitCode: 0))) {
            try await writer.write(Sample.smbRoute, profile: Sample.profile(), login: &nasLogin)
        }

        #expect(!FileManager.default.fileExists(atPath: writer.builder.paths.rcloneConfig.path(percentEncoded: false)))
        #expect(nasLogin.password.isEmpty)
        #expect(runner.invocations.map { Array($0.arguments.prefix(3)) } == [["config", "encryption", "set"]])
    }

    @Test func failedEncryptionLeavesNoConfigBehind() async throws {
        let temporary = try TemporaryDirectory()
        let writer = makeWriter(temporary, runner: ScriptedCommandRunner(fallback: CommandResult(exitCode: 1, standardError: "password command failed")))
        var nasLogin = login()

        await #expect(throws: ConfigWriterError.encryptionFailed(EncryptionFailure(rcloneExitCode: 1))) {
            try await writer.write(Sample.webDAVRoute, profile: Sample.profile(), login: &nasLogin)
        }

        #expect(!FileManager.default.fileExists(atPath: writer.builder.paths.rcloneConfig.path(percentEncoded: false)))
        #expect(nasLogin.password.isEmpty)
    }

    /// Captured from rclone v1.76.0 when the `config-secret` helper cannot read the keychain.
    @Test func failingPasswordHelperIsNamedByItsExitCode() async throws {
        let temporary = try TemporaryDirectory()
        let standardError = """
            ERROR : Using --password-command returned: exit status 69
            ERROR : --password-command stderr: config secret unavailable
            Failed to read new password with --password-command: password command failed: exit status 69
            """
        let writer = makeWriter(temporary, runner: ScriptedCommandRunner(fallback: CommandResult(exitCode: 0, standardError: standardError)))
        var nasLogin = login()

        await #expect(throws: ConfigWriterError.encryptionFailed(EncryptionFailure(rcloneExitCode: 0, helperExitCode: 69))) {
            try await writer.write(Sample.smbRoute, profile: Sample.profile(), login: &nasLogin)
        }
    }

    @Test func timeoutIsReportedAsSuch() async throws {
        let temporary = try TemporaryDirectory()
        let writer = makeWriter(temporary, runner: ScriptedCommandRunner(fallback: CommandResult(exitCode: 15, timedOut: true)))
        var nasLogin = login()

        await #expect(throws: ConfigWriterError.encryptionFailed(EncryptionFailure(rcloneExitCode: 15, timedOut: true))) {
            try await writer.write(Sample.smbRoute, profile: Sample.profile(), login: &nasLogin)
        }
    }

    @Test func plaintextConfigIsRemovedBeforeEncrypting() async throws {
        let temporary = try TemporaryDirectory()
        let writer = makeWriter(temporary, runner: ScriptedCommandRunner(fallback: CommandResult(exitCode: 0)))
        try writer.store.prepareLayout(for: Sample.profileID)
        let config = writer.builder.paths.rcloneConfig
        try Data("[loft_smb]\ntype = smb\npass = obscured\n".utf8).write(to: config)
        var nasLogin = login()

        await #expect(throws: ConfigWriterError.encryptionFailed(EncryptionFailure(rcloneExitCode: 0))) {
            try await writer.write(Sample.smbRoute, profile: Sample.profile(), login: &nasLogin)
        }

        #expect(!FileManager.default.fileExists(atPath: config.path(percentEncoded: false)))
    }

    @Test func encryptionMarkerIsTheFirstLineThatIsNotACommentOrBlank() throws {
        let temporary = try TemporaryDirectory()
        let samples: [(String, Bool)] = [
            ("# Encrypted rclone configuration File\n\nRCLONE_ENCRYPT_V0:\nZm9v\n", true),
            ("RCLONE_ENCRYPT_V0:\nZm9v", true),
            ("; note\n  \n RCLONE_ENCRYPT_V0: \nZm9v", true),
            ("# RCLONE_ENCRYPT_V0:\n", false),
            ("[loft_smb]\nRCLONE_ENCRYPT_V0:\n", false),
            ("", false),
        ]
        for (index, (contents, isEncrypted)) in samples.enumerated() {
            let file = temporary.child("sample-\(index).conf")
            try Data(contents.utf8).write(to: file)
            #expect(RcloneConfigWriter.isEncrypted(configAt: file) == isEncrypted, "sample \(index)")
        }
        #expect(!RcloneConfigWriter.isEncrypted(configAt: temporary.child("missing.conf")))
    }

    @Test func remoteRequestBodyCarriesThePasswordAsEscapedJSON() throws {
        let tricky = #"p"a\ss"# + "\u{1}word"
        let body = RemoteRequestBody.make(
            route: Sample.webDAVRoute,
            login: NASLogin(username: "someone", password: Array(tricky.utf8))
        )

        let decoded = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let parameters = try #require(decoded["parameters"] as? [String: String])
        let options = try #require(decoded["opt"] as? [String: Bool])
        #expect(decoded["name"] as? String == "loft_webdav")
        #expect(decoded["type"] as? String == "webdav")
        #expect(parameters["pass"] == tricky)
        #expect(parameters["url"] == "https://nas.example.org:5006/")
        #expect(options["obscure"] == true)
        #expect(options["nonInteractive"] == true)
    }

    @Test func deleteRequestBodyNamesOnlyTheRemote() throws {
        let decoded = try #require(try JSONSerialization.jsonObject(with: RemoteRequestBody.name("loft_webdav")) as? [String: String])
        #expect(decoded == ["name": "loft_webdav"])
    }

    @Test func plaintextConfigIsRemovedInsteadOfEdited() async throws {
        let temporary = try TemporaryDirectory()
        let runner = ScriptedCommandRunner(fallback: CommandResult(exitCode: 0))
        let writer = makeWriter(temporary, runner: runner)
        try writer.store.prepareLayout(for: Sample.profileID)
        let config = writer.builder.paths.rcloneConfig
        try Data("[loft_webdav]\ntype = webdav\n".utf8).write(to: config)

        try await writer.deleteRemotes(for: [.webDAV])

        #expect(!FileManager.default.fileExists(atPath: config.path(percentEncoded: false)))
        #expect(runner.invocations.isEmpty)
    }

    @Test func wipingALoginZeroesThePassword() {
        var nasLogin = login()
        nasLogin.wipePassword()
        #expect(nasLogin.password.isEmpty)
        #expect(nasLogin.username == "someone")
    }
}

@Suite struct RotatingLogFileTests {
    @Test func rotatesOnceTheLimitIsReached() throws {
        let temporary = try TemporaryDirectory()
        let log = RotatingLogFile(file: temporary.child("rclone.log"), byteLimit: 10)

        log.append(Data("123456".utf8))
        log.append(Data("789012".utf8))
        log.append(Data("abcdef".utf8))

        #expect(try String(contentsOf: log.file, encoding: .utf8) == "abcdef")
        #expect(try String(contentsOf: log.rotatedFile, encoding: .utf8) == "789012")
        #expect(permissions(of: log.file.path(percentEncoded: false)) == 0o600)
    }
}

/// Runs the vendored rclone for real (no network): `config encryption set`, `rcd` and `config/create` over
/// the private socket. A shell script stands in for LOFT's `config-secret` helper. Skipped when
/// `tools/package/fetch_rclone.sh` has not been run.
@Suite(.enabled(if: VendoredRclone.url != nil, "vendor/rclone/rclone is not fetched"))
struct VendoredRcloneConfigWriterTests {
    private func makeWriter(_ temporary: TemporaryDirectory, helperExitCode: Int32 = 0) throws -> RcloneConfigWriter {
        let helper = temporary.child("helper dir/config secret.sh")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = helperExitCode == 0
            ? "#!/bin/sh\n[ \"$1\" = config-secret ] && [ \"$2\" = \(Sample.profileID.rawValue) ] || exit 64\necho test-only-config-secret\n"
            : "#!/bin/sh\necho 'config secret unavailable' >&2\nexit \(helperExitCode)\n"
        try Data(script.utf8).write(to: helper)
        chmod(helper.path(percentEncoded: false), 0o700)

        let paths = LOFTPaths(home: temporary.url)
        let builder = RcloneCommandBuilder(
            rclone: try #require(VendoredRclone.url),
            paths: paths.profile(Sample.profileID),
            secret: ConfigSecretCommand(helperExecutable: helper, profileID: Sample.profileID),
            home: temporary.path
        )
        return RcloneConfigWriter(builder: builder, store: ProfileStore(paths: paths))
    }

    @Test func writesAnEncryptedConfigEndToEnd() async throws {
        let temporary = try TemporaryDirectory()
        let writer = try makeWriter(temporary)
        var nasLogin = NASLogin(username: "someone", password: Array(Sample.nasPassword.utf8))

        try await writer.write(Sample.webDAVRoute, profile: Sample.profile(), login: &nasLogin)

        let config = writer.builder.paths.rcloneConfig
        let contents = try Data(contentsOf: config)
        #expect(RcloneConfigWriter.isEncrypted(configAt: config))
        #expect(String(decoding: contents, as: UTF8.self).hasPrefix("# Encrypted rclone configuration File"))
        #expect(contents.range(of: Data(Sample.nasPassword.utf8)) == nil)
        #expect(contents.range(of: Data("loft_webdav".utf8)) == nil)
        #expect(permissions(of: config.path(percentEncoded: false)) == 0o600)
        #expect(nasLogin.password.isEmpty)
    }

    @Test func anExistingEncryptedConfigIsKept() async throws {
        let temporary = try TemporaryDirectory()
        let writer = try makeWriter(temporary)
        try writer.store.prepareLayout(for: Sample.profileID)
        try await writer.ensureEncryptedConfig()
        let first = try Data(contentsOf: writer.builder.paths.rcloneConfig)

        try await writer.ensureEncryptedConfig()

        #expect(try Data(contentsOf: writer.builder.paths.rcloneConfig) == first)
    }

    /// A deleted route must not linger as a ghost section: rclone keeps only the routes the profile still has.
    @Test func deletingARemoteLeavesOnlyTheKeptRoutes() async throws {
        let temporary = try TemporaryDirectory()
        let writer = try makeWriter(temporary)
        for route in [Sample.smbRoute, Sample.webDAVRoute] {
            var nasLogin = NASLogin(username: "someone", password: Array(Sample.nasPassword.utf8))
            try await writer.write(route, profile: Sample.profile(), login: &nasLogin)
        }
        #expect(try await writer.remoteNames() == ["loft_smb", "loft_webdav"])

        try await writer.deleteRemotes(for: [.webDAV])

        #expect(try await writer.remoteNames() == ["loft_smb"])
        #expect(RcloneConfigWriter.isEncrypted(configAt: writer.builder.paths.rcloneConfig))
        try await writer.deleteRemotes(for: [.webDAV])
        #expect(try await writer.remoteNames() == ["loft_smb"])
    }

    @Test func deletingWithoutAConfigDoesNothing() async throws {
        let temporary = try TemporaryDirectory()
        let writer = try makeWriter(temporary)

        try await writer.deleteRemotes(for: [.webDAV])

        #expect(!FileManager.default.fileExists(atPath: writer.builder.paths.rcloneConfig.path(percentEncoded: false)))
        #expect(try await writer.remoteNames() == [])
    }

    @Test func aFailingHelperIsReportedWithItsExitCode() async throws {
        let temporary = try TemporaryDirectory()
        let writer = try makeWriter(temporary, helperExitCode: 69)
        try writer.store.prepareLayout(for: Sample.profileID)

        await #expect(throws: ConfigWriterError.encryptionFailed(EncryptionFailure(rcloneExitCode: 0, helperExitCode: 69))) {
            try await writer.ensureEncryptedConfig()
        }
        #expect(!FileManager.default.fileExists(atPath: writer.builder.paths.rcloneConfig.path(percentEncoded: false)))
    }
}

enum VendoredRclone {
    static let url: URL? = {
        let packageRoot = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let binary = packageRoot.appending(path: "vendor/rclone/rclone")
        return FileManager.default.isExecutableFile(atPath: binary.path(percentEncoded: false)) ? binary : nil
    }()
}

/// Items written by another build are re-written once, so the running binary owns them afterwards.
@Suite struct KeychainResealTests {
    static let service = AccountPassword.keychainService
    static let account = StoredAccount(id: Sample.account, label: "Owner", username: "owner")

    @Test func aPasswordFromAnotherBuildIsResealedOnceAndKeepsItsValue() throws {
        let keychain = InMemoryKeychain()
        keychain.plant(service: Self.service, account: Sample.account.rawValue, secret: Data(Sample.nasPassword.utf8), seal: "old-build")
        let store = KeychainCredentialStore(keychain: keychain, resealer: KeychainResealer(build: "new-build"))

        let login = try store.login(for: Self.account)

        #expect(login.password == Array(Sample.nasPassword.utf8))
        #expect(keychain.seal(service: Self.service, account: Sample.account.rawValue) == "new-build")
        #expect(try keychain.copy(service: Self.service, account: Sample.account.rawValue) == Data(Sample.nasPassword.utf8))
    }

    @Test func anItemWithoutASealCountsAsAnotherBuilds() throws {
        let keychain = InMemoryKeychain()
        keychain.plant(service: Self.service, account: Sample.account.rawValue, secret: Data(Sample.nasPassword.utf8), seal: nil)
        let store = KeychainCredentialStore(keychain: keychain, resealer: KeychainResealer(build: "new-build"))
        _ = try store.login(for: Self.account)
        #expect(keychain.seal(service: Self.service, account: Sample.account.rawValue) == "new-build")
    }

    @Test func anItemOfThisBuildIsNeverRewritten() throws {
        let keychain = InMemoryKeychain()
        keychain.plant(service: Self.service, account: Sample.account.rawValue, secret: Data(Sample.nasPassword.utf8), seal: "this-build")
        keychain.failNextAdds(5)
        let store = KeychainCredentialStore(keychain: keychain, resealer: KeychainResealer(build: "this-build"))
        _ = try store.login(for: Self.account)
        #expect(try keychain.copy(service: Self.service, account: Sample.account.rawValue) == Data(Sample.nasPassword.utf8))
    }

    @Test func eachItemIsCheckedOnlyOncePerLaunch() throws {
        let keychain = InMemoryKeychain()
        let resealer = KeychainResealer(build: "new-build")
        keychain.plant(service: Self.service, account: Sample.account.rawValue, secret: Data(Sample.nasPassword.utf8), seal: "old-build")
        let store = KeychainCredentialStore(keychain: keychain, resealer: resealer)
        _ = try store.login(for: Self.account)
        keychain.plant(service: Self.service, account: Sample.account.rawValue, secret: Data(Sample.nasPassword.utf8), seal: "old-build")
        _ = try store.login(for: Self.account)
        #expect(keychain.seal(service: Self.service, account: Sample.account.rawValue) == "old-build")
    }

    @Test func aSingleFailedWriteBackIsRetried() throws {
        let keychain = InMemoryKeychain()
        keychain.plant(service: Self.service, account: "item", secret: Data("value".utf8), seal: "old-build")
        keychain.failNextAdds(1)
        try KeychainResealer(build: "new-build").resealIfNeeded(keychain, service: Self.service, account: "item", secret: Data("value".utf8))
        #expect(try keychain.copy(service: Self.service, account: "item") == Data("value".utf8))
        #expect(keychain.seal(service: Self.service, account: "item") == "new-build")
    }

    @Test func aWriteBackThatKeepsFailingIsReportedAndLeavesNoHalfItem() throws {
        let keychain = InMemoryKeychain()
        keychain.plant(service: Self.service, account: "item", secret: Data("value".utf8), seal: "old-build")
        keychain.failNextAdds(2)
        let resealer = KeychainResealer(build: "new-build")
        #expect(throws: KeychainError.resealFailed) {
            try resealer.resealIfNeeded(keychain, service: Self.service, account: "item", secret: Data("value".utf8))
        }
        #expect(!keychain.exists(service: Self.service, account: "item"))
        #expect(keychain.seal(service: Self.service, account: "item") == nil)
    }

    @Test func oneLaunchPassResealsEveryStalePasswordAndConfigSecret() throws {
        let keychain = InMemoryKeychain()
        let configService = ConfigSecret.keychainService
        keychain.plant(service: Self.service, account: Sample.account.rawValue, secret: Data(Sample.nasPassword.utf8), seal: "old-build")
        keychain.plant(service: Self.service, account: "current", secret: Data("fresh".utf8), seal: "new-build")
        keychain.plant(service: configService, account: Sample.profileID.rawValue, secret: Data(Sample.configSecret.utf8), seal: nil)
        let store = KeychainCredentialStore(keychain: keychain, resealer: KeychainResealer(build: "new-build"))
        let missing = AccountID(rawValue: "missing")!

        let resealed = store.resealAllIfNeeded(accounts: [Sample.account, AccountID(rawValue: "current")!, missing], profiles: [Sample.profileID])

        #expect(resealed == 2)
        #expect(keychain.seal(service: Self.service, account: Sample.account.rawValue) == "new-build")
        #expect(keychain.seal(service: configService, account: Sample.profileID.rawValue) == "new-build")
        #expect(try keychain.copy(service: configService, account: Sample.profileID.rawValue) == Data(Sample.configSecret.utf8))
        #expect(try keychain.copy(service: Self.service, account: Sample.account.rawValue) == Data(Sample.nasPassword.utf8))
        #expect(!keychain.exists(service: Self.service, account: missing.rawValue))
        #expect(keychain.copies(service: Self.service) == 2)
        #expect(keychain.copies(service: configService) == 2)
    }

    @Test func aLaunchPassOverCurrentItemsReadsNoSecrets() {
        let keychain = InMemoryKeychain()
        keychain.plant(service: Self.service, account: Sample.account.rawValue, secret: Data(Sample.nasPassword.utf8), seal: "this-build")
        let store = KeychainCredentialStore(keychain: keychain, resealer: KeychainResealer(build: "this-build"))

        #expect(store.resealAllIfNeeded(accounts: [Sample.account], profiles: [Sample.profileID]) == 0)
        #expect(keychain.copies(service: Self.service) == 0)
        #expect(keychain.copies(service: ConfigSecret.keychainService) == 0)
    }

    @Test func aFailedResealStillReturnsThePasswordJustRead() throws {
        let keychain = InMemoryKeychain()
        keychain.plant(service: Self.service, account: Sample.account.rawValue, secret: Data(Sample.nasPassword.utf8), seal: "old-build")
        keychain.failNextAdds(2)
        let store = KeychainCredentialStore(keychain: keychain, resealer: KeychainResealer(build: "new-build"))
        #expect(try store.login(for: Self.account).password == Array(Sample.nasPassword.utf8))
    }

    @Test func theConfigSecretHelperResealsTooAndStillPrintsTheSecret() throws {
        let keychain = InMemoryKeychain()
        keychain.plant(service: ConfigSecret.keychainService, account: Sample.profileID.rawValue, secret: Data(Sample.configSecret.utf8), seal: "old-build")
        let helper = ConfigSecretHelper(keychain: keychain, resealer: KeychainResealer(build: "new-build"))
        let output = Pipe()
        let code = helper.run(arguments: ["LOFT", "config-secret", Sample.profileID.rawValue], output: output.fileHandleForWriting, errorOutput: FileHandle.nullDevice)
        try? output.fileHandleForWriting.close()
        #expect(code == .success)
        #expect(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == Sample.configSecret + "\n")
        #expect(keychain.seal(service: ConfigSecret.keychainService, account: Sample.profileID.rawValue) == "new-build")
    }

    @Test func newItemsAreSealedByTheRunningBuild() throws {
        let keychain = InMemoryKeychain()
        let store = KeychainCredentialStore(keychain: keychain)
        var password = Array("pw".utf8)
        try store.savePassword(&password, for: Sample.account)
        #expect(keychain.seal(service: Self.service, account: Sample.account.rawValue) == BuildSeal.current)
        #expect(!BuildSeal.current.isEmpty)
    }

    @Test func aRegeneratedConfigSecretIsFreshAndSealed() async throws {
        let keychain = InMemoryKeychain()
        keychain.plant(service: ConfigSecret.keychainService, account: Sample.profileID.rawValue, secret: Data("stale".utf8), seal: "old-build")
        let store = KeychainCredentialStore(keychain: keychain)
        try await store.regenerateConfigSecret(for: Sample.profileID)
        let fresh = try keychain.copy(service: ConfigSecret.keychainService, account: Sample.profileID.rawValue)
        #expect(fresh != Data("stale".utf8))
        #expect(fresh.count == 64)
        #expect(keychain.seal(service: ConfigSecret.keychainService, account: Sample.profileID.rawValue) == BuildSeal.current)
    }
}
