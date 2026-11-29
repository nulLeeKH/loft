import Foundation
import LOFTCore
import Testing
@testable import LOFTPlatform

@Suite struct RcloneCommandBuilderTests {
    static let profilePaths = LOFTPaths(home: URL(filePath: "/Users/someone")).profile(Sample.profileID)
    static let helper = URL(filePath: "/Applications/LOFT Beta.app/Contents/MacOS/LOFT")

    static let builder = RcloneCommandBuilder(
        rclone: URL(filePath: "/usr/local/bin/rclone"),
        paths: profilePaths,
        secret: ConfigSecretCommand(helperExecutable: helper, profileID: Sample.profileID),
        home: "/Users/someone"
    )

    static let mountPoint = URL(filePath: "/Users/someone/Mounts/Home NAS", directoryHint: .isDirectory)

    static var everyInvocation: [CommandInvocation] {
        let profile = Sample.profile()
        return [
            builder.mount(Sample.smbRoute, profile: profile, mountPoint: mountPoint),
            builder.mount(Sample.webDAVRoute, profile: profile, mountPoint: mountPoint),
            builder.listDirectories(Sample.smbRoute, profile: profile),
            builder.listDirectories(Sample.webDAVRoute, profile: profile, subpath: "photos"),
            builder.setConfigEncryption(),
            builder.configDaemon(),
        ]
    }

    @Test func everyInvocationNamesTheProfileConfig() {
        let configPath = Self.profilePaths.rcloneConfig.path(percentEncoded: false)
        for invocation in Self.everyInvocation {
            let index = invocation.arguments.firstIndex(of: "--config")
            #expect(index != nil, "\(invocation.arguments.first ?? "")")
            if let index { #expect(invocation.arguments[index + 1] == configPath) }
            #expect(invocation.arguments.filter { $0 == "--config" }.count == 1)
        }
    }

    @Test func everyInvocationUnlocksThroughTheHelperOnly() {
        for invocation in Self.everyInvocation {
            let index = invocation.arguments.firstIndex(of: "--password-command")
            #expect(index.map { invocation.arguments[$0 + 1] } == #""/Applications/LOFT Beta.app/Contents/MacOS/LOFT" config-secret home-nas"#)
            #expect(invocation.arguments.contains("--ask-password=false"))
        }
    }

    @Test func argumentsAndEnvironmentCarryNoSecrets() {
        let forbiddenFragments = [Sample.nasPassword, Sample.configSecret, "--pass ", "RCLONE_CONFIG_PASS", "--rc-pass", "--rc-user"]
        let allowedEnvironmentKeys: Set<String> = ["HOME", "PATH", "LANG", "TMPDIR"]
        for invocation in Self.everyInvocation {
            let flattened = (invocation.arguments + invocation.environment.map { "\($0.key)=\($0.value)" }).joined(separator: " ")
            for fragment in forbiddenFragments {
                #expect(!flattened.contains(fragment), "\(fragment)")
            }
            #expect(Set(invocation.environment.keys).isSubset(of: allowedEnvironmentKeys))
            #expect(!invocation.environment.keys.contains { $0.hasPrefix("RCLONE_") })
        }
    }

    @Test func minimalEnvironmentNeverInheritsParentVariables() {
        let environment = ChildEnvironment.minimal(home: "/Users/someone")
        #expect(environment["HOME"] == "/Users/someone")
        #expect(environment["PATH"] == ChildEnvironment.searchPath)
        #expect(environment["USER"] == nil)
        #expect(environment["SSH_AUTH_SOCK"] == nil)
    }

    @Test(arguments: [
        ("/Applications/LOFT.app/Contents/MacOS/LOFT", #""/Applications/LOFT.app/Contents/MacOS/LOFT""#),
        ("/tmp/loft spike dir/pw cmd", #""/tmp/loft spike dir/pw cmd""#),
        (#"/tmp/say "hi"/LOFT"#, #""/tmp/say ""hi""/LOFT""#),
        ("/Users/someone/\u{C571}/LOFT", "\"/Users/someone/\u{C571}/LOFT\""),
    ])
    func passwordCommandPathIsCSVQuoted(path: String, expected: String) {
        let command = ConfigSecretCommand(helperExecutable: URL(filePath: path), profileID: Sample.profileID)
        #expect(command.passwordCommandValue == "\(expected) config-secret home-nas")
    }

    @Test func mountUsesNFSMountAndAPrivateUnixSocket() {
        let arguments = Self.builder.mount(Sample.smbRoute, profile: Sample.profile(), mountPoint: Self.mountPoint).arguments
        let socketPath = Self.profilePaths.rcSocket.path(percentEncoded: false)

        #expect(value(after: "--rc-addr", in: arguments) == "unix://\(socketPath)")
        #expect(arguments.contains("--rc-no-auth"))
        #expect(!arguments.joined(separator: " ").contains("localhost"))
        #expect(!arguments.joined(separator: " ").contains("5572"))
        #expect(value(after: "-o", in: arguments) == "locallocks")
        #expect(value(after: "--nfs-cache-type", in: arguments) == "disk")
        #expect(value(after: "--vfs-cache-mode", in: arguments) == "writes")
        #expect(value(after: "--volname", in: arguments) == "Home NAS")
        #expect(Array(arguments.prefix(3)) == ["nfsmount", "loft_smb:volume1", "/Users/someone/Mounts/Home NAS"])
        #expect(!arguments.joined(separator: " ").lowercased().contains("fskit"))
        #expect(!arguments.contains("--sudo"))
    }

    @Test func mountNeverAllowsUnsafeShortcuts() {
        for route in Sample.profile().routes {
            let arguments = Self.builder.mount(route, profile: Sample.profile(), mountPoint: Self.mountPoint).arguments
            #expect(!arguments.contains("--allow-non-empty"))
            #expect(!arguments.contains("--daemon"))
            #expect(!arguments.contains("--allow-other"))
            #expect(!arguments.contains("--sudo"))
        }
    }

    @Test func eachProtocolGetsItsOwnCacheDirectory() {
        let smb = value(after: "--cache-dir", in: Self.builder.mount(Sample.smbRoute, profile: Sample.profile(), mountPoint: Self.mountPoint).arguments)
        let webDAV = value(after: "--cache-dir", in: Self.builder.mount(Sample.webDAVRoute, profile: Sample.profile(), mountPoint: Self.mountPoint).arguments)

        #expect(smb == "/Users/someone/Library/Application Support/LOFT/profiles/home-nas/cache/smb")
        #expect(webDAV == "/Users/someone/Library/Application Support/LOFT/profiles/home-nas/cache/webdav")
        #expect(smb != webDAV)
    }

    @Test func remotePathsJoinShareRootAndSubpath() {
        let profile = Sample.profile()
        #expect(RcloneCommandBuilder.remotePath(for: Sample.smbRoute, profile: profile) == "loft_smb:volume1")
        #expect(RcloneCommandBuilder.remotePath(for: Sample.smbRoute, profile: profile, subpath: "/photos/") == "loft_smb:volume1/photos")
        #expect(RcloneCommandBuilder.remotePath(for: Sample.webDAVRoute, profile: profile) == "loft_webdav:")
        #expect(RcloneCommandBuilder.remotePath(for: Sample.webDAVRoute, profile: profile, subpath: "docs") == "loft_webdav:docs")
    }

    @Test func theDiskFolderAppliesToEveryRouteAlike() {
        let smb = RouteConfig(id: RouteID(rawValue: "smb-0a1b2c")!, endpoint: .smb(SMBEndpoint(host: "nas.local")), accountID: Sample.account)
        let webDAV = RouteConfig(
            id: RouteID(rawValue: "webdav-0a1b2c")!,
            endpoint: .webDAV(WebDAVEndpoint(url: URL(string: "https://nas.example.com:5006/")!, vendor: "other")),
            accountID: Sample.account
        )
        let wholeServer = Sample.profile(routes: [smb, webDAV])
        #expect(RcloneCommandBuilder.remotePath(for: smb, profile: wholeServer) == "loft_smb-0a1b2c:")
        #expect(RcloneCommandBuilder.remotePath(for: webDAV, profile: wholeServer) == "loft_webdav-0a1b2c:")

        let home = Sample.profile(folder: "/home/", routes: [smb, webDAV])
        #expect(RcloneCommandBuilder.remotePath(for: smb, profile: home) == "loft_smb-0a1b2c:home")
        #expect(RcloneCommandBuilder.remotePath(for: webDAV, profile: home) == "loft_webdav-0a1b2c:home")
        #expect(Self.builder.mount(webDAV, profile: home, mountPoint: Self.mountPoint).arguments[1] == "loft_webdav-0a1b2c:home")
        #expect(Self.builder.listDirectories(smb, profile: home).arguments[1] == "loft_smb-0a1b2c:home")
    }

    @Test func everyRouteGetsItsOwnRemoteAndCacheEvenWithTheSameProtocol() {
        let second = RouteConfig(
            id: RouteID(rawValue: "smb-4c1d2e")!,
            endpoint: .smb(SMBEndpoint(host: "nas.vpn.example", shareRoot: "home")),
            accountID: Sample.account
        )
        let profile = Sample.profile(routes: [Sample.smbRoute, second])
        let arguments = Self.builder.mount(second, profile: profile, mountPoint: Self.mountPoint).arguments

        #expect(arguments[1] == "loft_smb-4c1d2e:home")
        #expect(value(after: "--cache-dir", in: arguments)?.hasSuffix("/cache/smb-4c1d2e") == true)
        #expect(RouteID(mountSource: "loft_smb-4c1d2e:home") == second.id)
        #expect(RouteID(mountSource: "loft_webdav:") == .webDAV)
        #expect(RouteID(mountSource: "other:loft_smb") == nil)
        #expect(RouteID(mountSource: "loft_smb{mdngd}:volume1") == .smb)
    }

    @Test func versionCheckLoadsNoConfigFile() {
        let arguments = RcloneCommandBuilder.version(rclone: URL(filePath: "/usr/local/bin/rclone")).arguments
        #expect(arguments == ["version", "--config", ""])
    }

    @Test func lsofTargetsOnlyTheMountPoint() {
        let invocation = OpenFileScanner.invocation(for: Self.mountPoint)
        #expect(invocation.arguments == ["-nP", "+f", "--", "/Users/someone/Mounts/Home NAS"])
    }

    private func value(after flag: String, in arguments: [String]) -> String? {
        arguments.firstIndex(of: flag).map { arguments[$0 + 1] }
    }
}

@Suite struct WholeServerRouteTests {
    static let wholeServer = RouteConfig(
        id: RouteID(rawValue: "smb-0a1b2c")!,
        endpoint: .smb(SMBEndpoint(host: "nas.local", shareRoot: "")),
        accountID: Sample.account
    )

    @Test func anEmptyShareRootMountsTheServerRoot() {
        let profile = Sample.profile(routes: [Self.wholeServer])
        #expect(RcloneCommandBuilder.remotePath(for: Self.wholeServer, profile: profile) == "loft_smb-0a1b2c:")
        #expect(RcloneCommandBuilder.remotePath(for: Self.wholeServer, profile: profile, subpath: "personal") == "loft_smb-0a1b2c:personal")
    }

    @Test(arguments: ["personal", "/personal/", "home/photos"])
    func aShareRootIsTrimmedOfSlashes(shareRoot: String) {
        let route = RouteConfig(id: Self.wholeServer.id, endpoint: .smb(SMBEndpoint(host: "nas.local", shareRoot: shareRoot)), accountID: Sample.account)
        let expected = "loft_smb-0a1b2c:" + shareRoot.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        #expect(RcloneCommandBuilder.remotePath(for: route, profile: Sample.profile(routes: [route])) == expected)
    }

    @Test func mountAndListUseTheServerRoot() {
        let builder = RcloneCommandBuilderTests.builder
        let profile = Sample.profile(routes: [Self.wholeServer])
        let mount = builder.mount(Self.wholeServer, profile: profile, mountPoint: RcloneCommandBuilderTests.mountPoint).arguments
        #expect(mount[1] == "loft_smb-0a1b2c:")
        #expect(Array(builder.listDirectories(Self.wholeServer, profile: profile).arguments.prefix(2)) == ["lsd", "loft_smb-0a1b2c:"])
    }
}
