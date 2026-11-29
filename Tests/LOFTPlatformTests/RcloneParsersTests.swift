import Foundation
import LOFTCore
import Testing
@testable import LOFTPlatform

@Suite struct LsofParserTests {
    static let header = "COMMAND   PID     USER   FD   TYPE DEVICE SIZE/OFF   NODE NAME"
    static let staleSMBWarning = "lsof: WARNING: can't stat() smbfs file system /Volumes/.timemachine/backup\n      Output information may be incomplete.\n"

    @Test func noOpenFilesIsIdleEvenWithUnrelatedWarnings() {
        let result = CommandResult(exitCode: 1, standardOutput: "", standardError: Self.staleSMBWarning)
        #expect(LsofOutputParser.scan(result) == .idle)
    }

    @Test func openRegularFileIsBusy() {
        let output = """
        \(Self.header)
        Preview   812 someone   12r   REG   0,52   182736   42 /Users/someone/Mounts/Home NAS/a.pdf
        """
        #expect(LsofOutputParser.scan(CommandResult(exitCode: 0, standardOutput: output, standardError: Self.staleSMBWarning)) == .openFiles(count: 1))
    }

    @Test func countsEveryRegularFile() {
        let output = """
        \(Self.header)
        Preview   812 someone   12r   REG   0,52   182736   42 /Users/someone/Mounts/Home NAS/a.pdf
        zsh       901 someone  cwd    DIR   0,52      128    2 /Users/someone/Mounts/Home NAS
        TextEdit  933 someone    5w   REG   0,52       11   57 /Users/someone/Mounts/Home NAS/notes.txt
        """
        #expect(LsofOutputParser.scan(CommandResult(exitCode: 0, standardOutput: output)) == .openFiles(count: 2))
    }

    @Test func directoryOnlyUsageLeavesItToUmount() {
        let output = """
        \(Self.header)
        zsh       901 someone  cwd    DIR   0,52      128    2 /Users/someone/Mounts/Home NAS
        """
        #expect(LsofOutputParser.scan(CommandResult(exitCode: 0, standardOutput: output)) == .idle)
    }

    @Test(arguments: [
        CommandResult(exitCode: 0, standardOutput: "garbage without header"),
        CommandResult(exitCode: 0, standardOutput: ""),
        CommandResult(exitCode: 0, standardOutput: "\(header)\nPreview 812\n"),
        CommandResult(exitCode: 1, standardOutput: "\(header)\nunexpected\n"),
        CommandResult(exitCode: 2, standardOutput: ""),
        CommandResult(exitCode: 15, standardOutput: "", timedOut: true),
        CommandResult(exitCode: 1, standardOutput: "", timedOut: true),
        CommandResult.launchFailure,
    ])
    func anythingUnprovenIsIndeterminate(result: CommandResult) {
        #expect(LsofOutputParser.scan(result) == .indeterminate)
    }
}

@Suite struct VFSDecoderTests {
    static let idleStats = """
    {"diskCache":{"bytesUsed":0,"erroredFiles":0,"files":0,"hashType":0,"outOfSpace":false,
     "path":"/x/vfs/loft_smb","pathMeta":"/x/vfsMeta/loft_smb","uploadsInProgress":0,"uploadsQueued":0},
     "fs":"loft_smb:volume1","inUse":3,"metadataCache":{"dirs":1,"files":2},"opt":{"CacheMode":2}}
    """

    @Test func idleStatsDecodeToIdleActivity() {
        #expect(VFSStatsDecoder.activity(from: Data(Self.idleStats.utf8)) == .idle)
    }

    @Test func activeStatsDecodeCounts() {
        let json = #"{"diskCache":{"uploadsInProgress":2,"uploadsQueued":5,"erroredFiles":1}}"#
        #expect(VFSStatsDecoder.activity(from: Data(json.utf8)) == TransferActivity(uploadsInProgress: 2, uploadsQueued: 5, erroredFiles: 1))
    }

    @Test(arguments: [
        #"{"fs":"loft_smb:","inUse":0}"#,
        #"{"diskCache":{"uploadsInProgress":0}}"#,
        #"{"diskCache":{"uploadsInProgress":"0","uploadsQueued":0,"erroredFiles":0}}"#,
        "<html>oops</html>",
        "",
    ])
    func undecodableStatsAreUnknown(json: String) {
        #expect(VFSStatsDecoder.activity(from: Data(json.utf8)) == nil)
    }

    @Test func emptyQueueIsEmpty() {
        #expect(VFSQueueDecoder.state(from: Data(#"{"queue":[]}"#.utf8)) == .empty)
    }

    @Test func queuedItemsArePending() {
        let json = """
        {"queue":[{"name":"photos/a.jpg","id":1,"size":10,"expiry":2.5,"tries":0,"delay":5,"uploading":false},
                  {"name":"docs/b.txt","id":2,"size":3,"expiry":-1,"tries":1,"delay":5,"uploading":true}]}
        """
        #expect(VFSQueueDecoder.state(from: Data(json.utf8)) == .pending(count: 2))
    }

    @Test(arguments: ["{}", #"{"queue":null}"#, #"{"queue":{}}"#, "not json"])
    func undecodableQueueIsIndeterminate(json: String) {
        let state = VFSQueueDecoder.state(from: Data(json.utf8))
        #expect(state == .indeterminate)
        #expect(!state.isProvablyEmpty)
    }
}

@Suite struct ProbeClassifierTests {
    private func classify(_ exitCode: Int32, _ stderr: String, folder: String = "") -> ProbeResult {
        ProbeOutcomeClassifier.classify(CommandResult(exitCode: exitCode, standardError: stderr), folder: folder)
    }

    @Test func successIsOK() {
        #expect(ProbeOutcomeClassifier.classify(CommandResult(exitCode: 0), folder: "") == .ok)
    }

    @Test(arguments: [
        "Failed to lsd: couldn't connect SMB: dial tcp 192.0.2.4:445: connect: connection refused",
        "Failed to lsd: dial tcp: lookup nas.local: no such host",
        "Failed to lsd: read tcp: i/o timeout",
        "Failed to lsd: Propfind \"https://nas/\": context deadline exceeded",
        "Failed to lsd: dial tcp: connect: network is unreachable",
        "Failed to lsd: Propfind \"https://nas/\": net/http: TLS handshake timeout",
    ])
    func networkFailuresAreUnreachable(stderr: String) {
        #expect(classify(1, "2026/11/27 ERROR : \(stderr)") == .unreachable)
        #expect(classify(1, "2026/11/27 ERROR : \(stderr)", folder: "photos") == .unreachable)
    }

    @Test func timeoutsAndTemporaryErrorsAreUnreachable() {
        #expect(ProbeOutcomeClassifier.classify(CommandResult(exitCode: 15, timedOut: true), folder: "") == .unreachable)
        #expect(classify(5, "whatever") == .unreachable)
        // rclone 1.76 against a closed local port.
        #expect(classify(5, #"couldn't list files: Propfind "http://127.0.0.1:18099/": dial tcp 127.0.0.1:18099: connect: connection refused"#) == .unreachable)
    }

    @Test(arguments: [
        "Failed to lsd: couldn't connect SMB: response error: The attempted logon is invalid. STATUS_LOGON_FAILURE",
        // rclone 1.76 webdav, wrong password, whole server and one folder.
        "NOTICE: Failed to lsd with 2 errors: last error was: couldn't list files: 401 Unauthorized: 401 Unauthorized",
        "CRITICAL: Failed to create file system for \"loft_webdav:home\": read metadata failed: 401 Unauthorized: 401 Unauthorized",
        "NOTICE: Failed to lsd with 2 errors: last error was: couldn't list files: 401 Unauthorized: 403 Forbidden",
    ])
    func credentialFailuresAreAuthenticationRejections(stderr: String) {
        #expect(classify(1, stderr) == .rejected(.authentication))
        #expect(classify(1, stderr, folder: "home") == .rejected(.authentication))
    }

    @Test(arguments: [
        "NOTICE: Failed to lsd with 2 errors: last error was: couldn't list files: 403 Forbidden",
        "CRITICAL: Failed to create file system for \"loft_webdav:home\": read metadata failed: 403 Forbidden: 403 Forbidden",
    ])
    func aForbiddenAnswerIsToldApartFromAWrongPassword(stderr: String) {
        #expect(classify(1, stderr) == .rejected(.endpoint(.forbidden)))
        #expect(classify(1, stderr, folder: "home") == .rejected(.endpoint(.forbidden)))
        #expect(classify(1, stderr + " dial tcp: connection reset") == .rejected(.endpoint(.forbidden)))
    }

    @Test func fatalExitIsRejected() {
        #expect(classify(7, "account suspended") == .rejected(.authentication))
    }

    @Test func aMissingFolderNamesTheDiskFolderNotTheRoot() {
        let notFound = "NOTICE: Failed to lsd with 2 errors: last error was: directory not found"
        #expect(classify(3, notFound, folder: "home") == .rejected(.expectedRootUnavailable(path: "home")))
        #expect(classify(3, notFound, folder: "/home/photos/") == .rejected(.expectedRootUnavailable(path: "home/photos")))
        #expect(classify(3, notFound) == .rejected(.expectedRootUnavailable(path: "/")))
        #expect(classify(1, "Failed to lsd: STATUS_OBJECT_NAME_NOT_FOUND", folder: "home") == .rejected(.expectedRootUnavailable(path: "home")))
        #expect(classify(1, "Failed to lsd: 404 Not Found", folder: "home") == .rejected(.expectedRootUnavailable(path: "home")))
    }

    @Test func portNumbersThatContain404AreNotMissingFolders() {
        #expect(classify(1, #"couldn't list files: Propfind "https://nas.example.com:14045/": EOF"#) == .unreachable)
    }

    @Test(arguments: [
        #"couldn't list files: Propfind "https://127.0.0.1:18443/": tls: failed to verify certificate: x509: certificate signed by unknown authority"#,
        #"couldn't list files: Propfind "https://nas/": x509: certificate has expired or is not yet valid"#,
        #"couldn't list files: Propfind "https://nas/": tls: failed to verify certificate: x509: certificate is valid for other.example, not nas"#,
    ])
    func certificateFailuresAreTLSErrors(stderr: String) {
        #expect(classify(1, stderr) == .rejected(.endpoint(.tlsCertificateRejected)))
    }

    @Test func httpsAgainstAPlainHTTPPortIsNamed() {
        let stderr = #"couldn't list files: Propfind "https://nas:5005/": http: server gave HTTP response to HTTPS client"#
        #expect(classify(1, stderr) == .rejected(.endpoint(.tlsNotSpoken)))
    }

    @Test(arguments: [
        "couldn't list files: 405 Method Not Allowed",
        "CRITICAL: Failed to create file system for \"loft_webdav:home\": read metadata failed: 405 Method Not Allowed",
        "couldn't list files: XML syntax error on line 300: expected element name after <",
    ])
    func nonWebDAVAnswersAreNamed(stderr: String) {
        #expect(classify(1, stderr) == .rejected(.endpoint(.notWebDAV)))
    }

    @Test func unknownFailuresStayRetryable() {
        #expect(classify(1, "something odd") == .unreachable)
    }

    @Test(arguments: [
        "Failed to load config file: password command failed: exit status 69",
        "Couldn't decrypt configuration, most likely wrong password.",
    ])
    func configUnlockFailuresAreRejectedNotRetried(stderr: String) {
        #expect(classify(1, stderr) == .rejected(.configUnlockFailed))
        #expect(MountFailure.configUnlockFailed.attentionReason(for: .smb) == .configUnlockFailed)
    }

    @Test func endpointProblemsAwaitTheUser() {
        let reason = ProbeRejection.endpoint(.redirected(status: 301))
        #expect(AttentionReason.endpointRejected(.webDAV, .redirected(status: 301)).awaitsUserAction)
        #expect(reason == .endpoint(.redirected(status: 301)))
        #expect(URLSessionRedirectChecker.isRedirect(308))
        #expect(!URLSessionRedirectChecker.isRedirect(200))
        let endpoint = WebDAVEndpoint(url: URL(string: "https://nas.example.com:5006/")!, vendor: "other")
        #expect(URLSessionRedirectChecker.target(endpoint, folder: "/home/").absoluteString == "https://nas.example.com:5006/home/")
        #expect(URLSessionRedirectChecker.target(endpoint, folder: "").absoluteString == "https://nas.example.com:5006/")
    }

    @Test func theRedirectCheckStripsCredentialsFromTheAddress() throws {
        let withLogin = try #require(URL(string: "https://owner:secret@nas.example.com:5006/home/"))
        let stripped = try #require(URLSessionRedirectChecker.withoutCredentials(withLogin))
        #expect(stripped.absoluteString == "https://nas.example.com:5006/home/")
        #expect(stripped.user == nil && stripped.password == nil)
    }
}

@Suite struct MountStderrDiagnoserTests {
    @Test func nonEmptyMountPointIsRecognised() {
        let stderr = #"CRITICAL: Fatal error: failed to mount FUSE fs: "/Users/someone/Mounts/Home NAS" is not empty, use --allow-non-empty to mount anyway"#
        #expect(MountStderrDiagnoser.diagnose(stderr) == .mountPointNotEmpty)
    }

    /// Captured from `rclone nfsmount` v1.76.0 when `mount_nfs` refuses the target.
    @Test func failedNFSMountIsAnEngineExit() {
        let stderr = """
        CRITICAL: Fatal error: failed to mount FUSE fs: mount_nfs: can't mount / from localhost onto /Users/someone/Mounts/x: Not a directory
        mount: /Users/someone/Mounts/x failed with 20: failed to mount NFS volume: exit status 20
        """
        #expect(MountStderrDiagnoser.diagnose(stderr) == .nfsMountFailed)
        #expect(MountStderrDiagnoser.diagnose(stderr)?.mountFailure == .engineExited)
    }

    @Test func passwordCommandFailureIsAConfigUnlockFailure() {
        let stderr = "ERROR : --password-command stderr: config secret unavailable\nFailed to load config file: password command failed: exit status 69\n"
        #expect(MountStderrDiagnoser.diagnose(stderr) == .configUnlockFailed)
    }

    @Test func quietOrUnrelatedStderrIsNotAFailure() {
        #expect(MountStderrDiagnoser.diagnose("") == nil)
        #expect(MountStderrDiagnoser.diagnose("lsof: WARNING: can't stat() smbfs file system\n") == nil)
    }
}

@Suite struct RcloneVersionParserTests {
    @Test func officialBuildReportsItsVersion() {
        let output = """
        rclone v1.76.0
        - os/version: darwin 26.6.2 (64 bit)
        - os/kernel: 25.6.0 (arm64)
        - os/type: darwin
        - os/arch: arm64 (ARMv8 compatible)
        - go/version: go1.27.3
        - go/linking: dynamic
        - go/tags: cmount
        """
        #expect(RcloneVersionParser.parse(output)?.version == "v1.76.0")
    }

    @Test func buildTagsDoNotMatterForNFSMount() {
        #expect(RcloneVersionParser.parse("rclone v1.72.0\n- go/tags: none\n")?.version == "v1.72.0")
    }

    @Test func unrelatedOutputIsRejected() {
        #expect(RcloneVersionParser.parse("command not found") == nil)
    }
}

@Suite struct VFSListDecoderTests {
    @Test func singleLOFTRemoteNamesTheRoute() {
        #expect(VFSListDecoder.route(from: Data(#"{"vfses":["loft_smb:volume1"]}"#.utf8)) == .smb)
        #expect(VFSListDecoder.route(from: Data(#"{"vfses":["loft_webdav:"]}"#.utf8)) == .webDAV)
    }

    @Test func foreignAmbiguousOrMalformedRepliesNameNoRoute() {
        #expect(VFSListDecoder.route(from: Data(#"{"vfses":[":memory:"]}"#.utf8)) == nil)
        #expect(VFSListDecoder.route(from: Data(#"{"vfses":["loft_smb:a","loft_webdav:"]}"#.utf8)) == nil)
        #expect(VFSListDecoder.route(from: Data(#"{"vfses":[]}"#.utf8)) == nil)
        #expect(VFSListDecoder.route(from: Data("not json".utf8)) == nil)
    }
}
