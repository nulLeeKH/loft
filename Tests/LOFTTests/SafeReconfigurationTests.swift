import Foundation
import LOFTCore
import Testing
@testable import LOFT

/// Drives `SafeReconfiguration` with a scripted disk. Nothing here can force an unmount: the gate
/// only ever asks the state machine to disconnect, and only after the engine called the disk idle.
@MainActor
struct SafeReconfigurationTests {
    @MainActor
    final class ScriptedDisk {
        var snapshots: [Snapshot]
        var busyCause: BusyCause?
        var disconnectRequests = 0
        var restoreRequests = 0
        var busyChecks = 0

        init(_ snapshots: [Snapshot], busyCause: BusyCause? = nil) {
            self.snapshots = snapshots
            self.busyCause = busyCause
        }

        func next() -> Snapshot {
            snapshots.count > 1 ? snapshots.removeFirst() : snapshots[0]
        }

        func gate(maximumPolls: Int = 5) -> SafeReconfiguration {
            SafeReconfiguration(
                snapshot: { self.next() },
                busyCause: { self.busyChecks += 1; return self.busyCause },
                requestDisconnect: { self.disconnectRequests += 1 },
                restoreConnection: { self.restoreRequests += 1 },
                pause: {},
                maximumPolls: maximumPolls
            )
        }
    }

    static let route = RouteID(rawValue: "smb-home")!
    static let connected = Snapshot(state: .connected(.smb), intent: .stayConnected, activeRoute: route)
    static let offline = Snapshot()
    static let unmounting = Snapshot(state: .connected(.smb), intent: .stayDisconnected, activeRoute: route, operation: .unmounting(.disconnect))

    @Test func anOfflineDiskSavesWithoutTouchingAnything() async {
        let disk = ScriptedDisk([Self.offline])
        #expect(await disk.gate().run() == .ready(wasConnected: false))
        #expect(disk.disconnectRequests == 0)
        #expect(disk.busyChecks == 0)
    }

    @Test func anIdleConnectedDiskIsSafelyDisconnectedFirst() async {
        let disk = ScriptedDisk([Self.connected, Self.unmounting, Self.offline])
        #expect(await disk.gate().run() == .ready(wasConnected: true))
        #expect(disk.busyChecks == 1)
        #expect(disk.disconnectRequests == 1)
        #expect(disk.restoreRequests == 0)
    }

    @Test(arguments: [BusyCause.openFiles, .pendingUploads, .volumeBusy])
    func aBusyDiskIsRefusedBeforeAnyDisconnect(cause: BusyCause) async {
        let disk = ScriptedDisk([Self.connected], busyCause: cause)
        #expect(await disk.gate().run() == .refused(cause))
        #expect(disk.disconnectRequests == 0)
        #expect(disk.restoreRequests == 0)
    }

    @Test func uploadingOrUnsentChangesRefuseWithoutAskingTheEngine() async {
        var uploading = Self.connected
        uploading.state = .uploading
        uploading.drainOwner = Self.route
        let disk = ScriptedDisk([uploading])
        #expect(await disk.gate().run() == .refused(.pendingUploads))
        #expect(disk.busyChecks == 0)
        #expect(disk.disconnectRequests == 0)
    }

    @Test func aRefusalDuringTheDisconnectKeepsTheDiskConnected() async {
        var refused = Self.connected
        refused.state = .needsAttention(.unmountRefusedBusy(.openFiles))
        refused.intent = .stayDisconnected
        let disk = ScriptedDisk([Self.connected, Self.unmounting, refused])
        #expect(await disk.gate().run() == .refused(.openFiles))
        #expect(disk.disconnectRequests == 1)
        #expect(disk.restoreRequests == 1)
    }

    @Test func aDisconnectThatNeverSettlesIsRefusedAsBusy() async {
        let disk = ScriptedDisk([Self.connected, Self.unmounting])
        #expect(await disk.gate(maximumPolls: 3).run() == .refused(.volumeBusy))
        #expect(disk.restoreRequests == 1)
    }

    @Test func aDiskStillConnectingIsStoppedBeforeSaving() async {
        let connecting = Snapshot(state: .connecting, intent: .stayConnected, operation: .probing(Self.route))
        let disk = ScriptedDisk([connecting, connecting, Self.offline])
        #expect(await disk.gate().run() == .ready(wasConnected: true))
        #expect(disk.busyChecks == 0)
        #expect(disk.disconnectRequests == 1)
    }

    @Test func aProbeThatNeverSettlesDoesNotMakeTheDiskBusy() async {
        let probing = Snapshot(state: .connecting, intent: .stayConnected, operation: .probing(Self.route))
        var calledOff = probing
        calledOff.intent = .stayDisconnected
        let disk = ScriptedDisk([probing, calledOff])
        #expect(await disk.gate(maximumPolls: 3).run() == .ready(wasConnected: true))
        #expect(disk.disconnectRequests == 1)
        #expect(disk.restoreRequests == 0)
        #expect(disk.busyChecks == 0)
    }

    @Test func aHealthCheckInFlightIsCalledOffAtOnce() async {
        let evaluating = Snapshot(state: .connecting, intent: .stayConnected, operation: .evaluatingHealth)
        let disk = ScriptedDisk([evaluating])
        #expect(await disk.gate(maximumPolls: 3).run() == .ready(wasConnected: true))
        #expect(disk.disconnectRequests == 1)
        #expect(disk.restoreRequests == 0)
    }

    @Test func aDiskWaitingToRetryIsStoppedSoTheRetryCannotRaceTheSave() async {
        let backingOff = Snapshot(state: .connecting, intent: .stayConnected)
        let disk = ScriptedDisk([backingOff, Self.offline])
        #expect(await disk.gate().run() == .ready(wasConnected: true))
        #expect(disk.disconnectRequests == 1)
        #expect(disk.busyChecks == 0)
    }

    @Test func aMountUnderWayIsFollowedUntilItIsSafelyUnmountedAgain() async {
        let mounting = Snapshot(state: .connecting, intent: .stayConnected, operation: .mounting(Self.route))
        let disk = ScriptedDisk([mounting, mounting, Self.unmounting, Self.offline])
        #expect(await disk.gate().run() == .ready(wasConnected: true))
        #expect(disk.disconnectRequests == 1)
        #expect(disk.restoreRequests == 0)
    }

    @Test func unsentChangesOfAnUnmountedDiskStillRefuse() async {
        let awaiting = Snapshot(state: .connecting, intent: .stayConnected, pendingUploadCount: 2, operation: .probing(Self.route))
        let disk = ScriptedDisk([awaiting])
        #expect(await disk.gate().run() == .refused(.pendingUploads))
        #expect(disk.disconnectRequests == 0)
    }

    @Test func refusalsSayWhyInPlainWords() {
        #expect(SafeReconfiguration.refusalMessage(.openFiles, diskName: "Home") == "“Home” has files open. Close them, then save again.")
        #expect(SafeReconfiguration.refusalMessage(.pendingUploads, diskName: "Home") == "“Home” is still uploading. Save again once the upload finishes.")
        #expect(SafeReconfiguration.refusalMessage(.volumeBusy, diskName: "Home").contains("busy"))
    }
}

@MainActor
struct ProbeVerdictTextTests {
    static let routes = PreviewFixtures.home.routes
    static let smb = PreviewFixtures.homeSMB.id
    static let webDAV = PreviewFixtures.homeWebDAV.id

    @Test(arguments: [
        (ProbeResult.ok, "OK"),
        (.unreachable, "Unreachable"),
        (.rejected(.authentication), "Authentication rejected (401)"),
        (.rejected(.expectedRootUnavailable(path: "home")), "Folder “home” not found (404)"),
        (.rejected(.endpoint(.redirected(status: 301))), "Redirected (301), check the address and HTTPS/HTTP"),
        (.rejected(.endpoint(.tlsCertificateRejected)), "TLS certificate error"),
        (.rejected(.endpoint(.tlsNotSpoken)), "No HTTPS on this port, try HTTP"),
        (.rejected(.endpoint(.notWebDAV)), "Not a WebDAV server, check the address and port"),
        (.rejected(.endpoint(.forbidden)), "Access forbidden (403)"),
        (.rejected(.configUnlockFailed), "Couldn’t unlock config"),
    ])
    func webDAVVerdictsNameTheCause(result: ProbeResult, expected: String) {
        #expect(StatusText.probeResult(result, .webDAV) == expected)
    }

    @Test func smbVerdictsCarryNoHTTPCodes() {
        #expect(StatusText.probeResult(.rejected(.authentication), .smb) == "Authentication rejected")
        #expect(StatusText.probeResult(.rejected(.expectedRootUnavailable(path: "/")), .smb) == "Folder “/” not found")
    }

    @Test func verificationSummaryListsEveryRoute() {
        let summary = LOFTViewModel.verificationSummary(
            [(Self.smb, .ok), (Self.webDAV, .rejected(.authentication))],
            routes: Self.routes
        )
        #expect(summary == "SMB: OK · WebDAV: Authentication rejected (401)")
    }

    @Test func attentionSummariesNameTheFolderAndTheEndpointProblem() {
        #expect(StatusText.summary(of: .expectedRootUnavailable(Self.webDAV, path: "home"), routes: Self.routes) == "WebDAV: Folder “home” not found (404)")
        #expect(StatusText.summary(of: .endpointRejected(Self.webDAV, .tlsCertificateRejected), routes: Self.routes) == "WebDAV: TLS certificate error")
        #expect(StatusText.isFixableInSetup(.endpointRejected(Self.webDAV, .notWebDAV)))
        #expect(StatusText.isFixableInSetup(.endpointRejected(Self.webDAV, .forbidden)))
    }
}

@MainActor
struct MinimalChromeTests {
    @Test func theFooterCarriesVersionAndCredit() {
        #expect(AppInfo.footer == "LOFT \(AppInfo.version()) · Built by BURGESS1977™")
        #expect(AppInfo.unbundledVersion == "0.1.2")
    }

    @Test func noAboutPanelIsLeftInTheSources() throws {
        let sources = Self.packageRoot.appending(path: "Sources/LOFT")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
        #expect(!files.map(\.lastPathComponent).contains("AboutPanel.swift"))
        for file in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains("About LOFT"), "\(file.lastPathComponent)")
            #expect(!text.contains("Required Folders"), "\(file.lastPathComponent)")
        }
    }

    @Test func appSourcesContainNoHangul() throws {
        let sources = Self.packageRoot.appending(path: "Sources/LOFT")
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            let hangul = text.unicodeScalars.filter { (0xAC00...0xD7A3).contains($0.value) || (0x1100...0x11FF).contains($0.value) || (0x3130...0x318F).contains($0.value) }
            #expect(hangul.isEmpty, "\(file.lastPathComponent)")
        }
    }

    static let packageRoot = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}
