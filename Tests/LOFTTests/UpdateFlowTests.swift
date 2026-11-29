import Foundation
import LOFTCore
import LOFTPlatform
import Testing
@testable import LOFT

struct UpdatePresentationTests {
    typealias Kit = UpdateTestKit
    static let manifest = Kit.manifest
    static let staged = Kit.staged(manifest).directory
    static let notesURL = manifest.releaseNotesURL

    static func presentation(_ stage: UpdateStage, mode: UpdateMode = .notifyOnly, known: UpdateManifest? = manifest) -> UpdatePresentation {
        UpdatePresentation(stage: stage, mode: mode, currentVersion: "0.1.0", knownManifest: known)
    }

    @Test func modesHaveClearEnglishTitles() {
        #expect(UpdateMode.allCases.map(\.title) == ["Off", "Notify only", "Download & ask", "Install automatically"])
        #expect(UpdatePresentation().mode == .notifyOnly)
    }

    @Test func idleAndUpToDateOfferOnlyACheck() {
        #expect(Self.presentation(.idle, known: nil).actions == [.check(isEnabled: true)])
        #expect(Self.presentation(.upToDate, known: nil).actions == [.check(isEnabled: true)])
        #expect(Self.presentation(.upToDate).status == "LOFT 0.1.0 is the latest version.")
        #expect(Self.presentation(.idle, mode: .off, known: nil).status == "Automatic checks are off.")
    }

    @Test func workInProgressDisablesTheCheck() {
        let checking = Self.presentation(.checking, known: nil)
        #expect(checking.actions == [.check(isEnabled: false)])
        #expect(checking.isInProgress)
        #expect(Self.presentation(.checking).actions == [.download(Self.notesURL), .check(isEnabled: false)])

        let downloading = Self.presentation(.downloading(Self.manifest, .starting))
        #expect(downloading.actions == [.download(Self.notesURL), .check(isEnabled: false)])
        #expect(downloading.status == "Downloading LOFT v0.2.0…")
        #expect(downloading.isInProgress)

        let verifying = Self.presentation(.verifying(Self.manifest))
        #expect(verifying.actions == [.download(Self.notesURL), .check(isEnabled: false)])
        #expect(verifying.status == "Verifying LOFT v0.2.0…")
        #expect(Self.presentation(.installing(Self.manifest)).status == "Installing LOFT v0.2.0…")
    }

    @Test func downloadProgressIsShownInWholeMegabytes() {
        let megabyte: Int64 = 1024 * 1024
        func status(_ received: Int64, of expected: Int64?) -> String {
            Self.presentation(.downloading(Self.manifest, DownloadProgress(receivedBytes: received, expectedBytes: expected))).status
        }
        #expect(status(14 * megabyte + 300, of: 30 * megabyte) == "Downloading LOFT v0.2.0 (14 / 30 MB)…")
        #expect(status(0, of: 30 * megabyte) == "Downloading LOFT v0.2.0 (0 / 30 MB)…")
        #expect(status(30 * megabyte, of: 30 * megabyte) == "Downloading LOFT v0.2.0 (30 / 30 MB)…")
        #expect(status(200, of: 4_000) == "Downloading LOFT v0.2.0 (0 / 1 MB)…")
        #expect(status(14 * megabyte, of: nil) == "Downloading LOFT v0.2.0 (14 MB)…")
        #expect(status(14 * megabyte, of: 0) == "Downloading LOFT v0.2.0 (14 MB)…")
        #expect(status(1_000, of: nil) == "Downloading LOFT v0.2.0…")
    }

    @Test func theModePickerLocksOnlyWhileWorkIsUnderway() {
        let locked: [UpdateStage] = [.checking, .downloading(Self.manifest, .starting), .verifying(Self.manifest), .installing(Self.manifest)]
        for stage in locked { #expect(Self.presentation(stage).locksModePicker, "\(stage)") }
        let unlocked: [UpdateStage] = [
            .idle, .upToDate, .available(Self.manifest), .readyToInstall(Self.manifest, stagedPath: Self.staged),
            .waitingForIdle(Self.manifest), .failed(.networkUnavailable),
        ]
        for stage in unlocked { #expect(!Self.presentation(stage).locksModePicker, "\(stage)") }
    }

    @Test(arguments: [UpdateMode.notifyOnly, .off])
    func anAvailableReleaseOffersAnInAppInstallAndGitHub(mode: UpdateMode) {
        let available = Self.presentation(.available(Self.manifest), mode: mode)
        #expect(available.actions == [.download(Self.notesURL), .downloadAndInstall(versionLabel: "v0.2.0")])
        #expect(available.actions.map(\.title) == ["Download from GitHub…", "Download & Install (v0.2.0)"])
        #expect(!available.actions.contains { if case .check = $0 { true } else { false } })
        #expect(available.status == "LOFT v0.2.0 is available.")
        #expect(available.installLocationHint == nil)
        #expect(available.menuItems.map(\.title) == ["Update to v0.2.0…", "Download from GitHub…"])
        #expect(available.menuItems.map(\.action) == [.downloadAndInstall, .download(Self.notesURL)])
    }

    @Test(arguments: [UpdateMode.notifyOnly, .off])
    func anAvailableReleaseOnAReadOnlyVolumeOnlyLinksToGitHub(mode: UpdateMode) {
        var available = Self.presentation(.available(Self.manifest), mode: mode)
        available.canInstallInPlace = false
        #expect(available.actions == [.download(Self.notesURL), .check(isEnabled: true)])
        #expect(available.installLocationHint == StatusText.moveToApplications)
        #expect(available.menuItems == [UpdateMenuItem(title: "Update Available (v0.2.0) — Download from GitHub…", action: .download(Self.notesURL))])
    }

    @Test func aReadyUpdateOffersInstallAndGitHub() {
        let ready = Self.presentation(.readyToInstall(Self.manifest, stagedPath: Self.staged), mode: .downloadAndAsk)
        #expect(ready.actions == [.download(Self.notesURL), .install(versionLabel: "v0.2.0")])
        #expect(ready.actions.map(\.title) == ["Download from GitHub…", "Install & Relaunch (v0.2.0)"])
        #expect(ready.menuItems.map(\.title) == ["Install Update (v0.2.0)…", "Download from GitHub…"])
        #expect(ready.menuItems.map(\.action) == [.install, .download(Self.notesURL)])
    }

    @Test func waitingForIdleSaysSoAndKeepsGitHub() {
        let waiting = Self.presentation(.waitingForIdle(Self.manifest), mode: .autoInstall)
        #expect(waiting.status == "v0.2.0 is ready. Waiting for disks to finish…")
        #expect(waiting.actions == [.download(Self.notesURL)])
        #expect(waiting.menuItems == [UpdateMenuItem(title: "Update Ready (v0.2.0) — Waiting for Idle", action: .openSettings)])
    }

    @Test func aFailureOffersARetryAndTheReleasesPage() {
        let failed = Self.presentation(.failed(.networkUnavailable), known: nil)
        #expect(failed.isError)
        #expect(failed.status == "Couldn’t reach GitHub. Try again later.")
        #expect(failed.actions == [.download(UpdatePresentation.releasesURL), .check(isEnabled: true)])
        #expect(UpdatePresentation.releasesURL.absoluteString == "https://github.com/nulLeeKH/loft/releases/latest")
        #expect(Self.presentation(.failed(.checksumMismatch)).actions.first == .download(Self.notesURL))
    }

    @Test func theMenuStaysQuietWithoutAnUpdate() {
        for stage in [UpdateStage.idle, .checking, .upToDate, .downloading(Self.manifest, .starting), .verifying(Self.manifest), .installing(Self.manifest), .failed(.checksumMismatch)] {
            #expect(Self.presentation(stage).menuItems.isEmpty, "\(stage)")
        }
    }

    @Test func aNoticeReplacesTheStatusLine() {
        var ready = Self.presentation(.readyToInstall(Self.manifest, stagedPath: Self.staged))
        ready.notice = StatusText.installRefused(busy: ["Studio"])
        #expect(ready.status == "Can’t install while “Studio” is busy. Try again once idle.")
        #expect(ready.isError)
        #expect(StatusText.installRefused(busy: ["A", "B"]) == "Can’t install while “A”, “B” are busy. Try again once idle.")
    }

    @Test func everyFailureHasAShortSentence() {
        let failures: [UpdateFailure] = [
            .disabled, .invalidURL, .networkUnavailable, .malformedManifest, .untrustedDownloadHost, .checksumMismatch,
            .busyDisks([.smbDefault]), .bundleInvalid, .installFailed,
        ]
        for failure in failures {
            let text = StatusText.updateFailure(failure)
            #expect(!text.isEmpty && text.count <= 70 && !text.contains("http"), "\(failure)")
        }
    }

    @Test func theMenuShowsUpdateItemsOnlyWhenThereAreSome() {
        #expect(PreviewFixtures.singleDiskMenu.updateItems.isEmpty)
    }
}

extension ProfileID {
    static let smbDefault = ProfileID(rawValue: "studio")!
}

@MainActor
struct UpdateControllerTests {
    typealias Kit = UpdateTestKit

    struct Harness {
        let controller: UpdateController
        let checker: ScriptedChecker
        let installer: ScriptedInstaller
        let recorder: UpdateRecorder
        let gate: ScriptedDiskGate
        let saved: SavedModes
    }

    @MainActor
    final class SavedModes {
        var modes: [UpdateMode] = []
        var accepts = true
    }

    static func harness(
        mode: UpdateMode,
        results: [UpdateCheckResult] = [.available(Kit.manifest)],
        installer: ScriptedInstaller = ScriptedInstaller(),
        canInstallInPlace: Bool = true,
        gate: ScriptedDiskGate = ScriptedDiskGate()
    ) -> Harness {
        let checker = ScriptedChecker(results)
        let recorder = UpdateRecorder()
        let saved = SavedModes()
        let services = Kit.services(checker: checker, installer: installer, canInstallInPlace: canInstallInPlace, recorder: recorder)
        let controller = UpdateController(services: services, mode: mode) { mode in
            guard saved.accepts else { return false }
            saved.modes.append(mode)
            return true
        }
        controller.gate = gate
        return Harness(controller: controller, checker: checker, installer: installer, recorder: recorder, gate: gate, saved: saved)
    }

    static func eventually(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<1000 where !condition() { await Task.yield() }
    }

    // MARK: Off

    @Test func offNeverChecksOnItsOwnButTheButtonStillWorks() async {
        let h = Self.harness(mode: .off)
        await h.controller.checkAutomatically()
        #expect(h.checker.checks == 0)
        #expect(h.controller.stage == .idle)

        await h.controller.checkNow()
        #expect(h.checker.checks == 1)
        #expect(h.controller.stage == .available(Kit.manifest))
        #expect(h.installer.stagedCount == 0)
    }

    @Test func startChecksAtOnceUnlessOff() async {
        let off = Self.harness(mode: .off)
        off.controller.start()
        for _ in 0..<50 { await Task.yield() }
        #expect(off.checker.checks == 0)
        off.controller.stop()

        let on = Self.harness(mode: .notifyOnly)
        on.controller.start()
        on.controller.start()
        await Self.eventually { on.controller.stage == .available(Kit.manifest) }
        #expect(on.checker.checks == 1)
        on.controller.stop()
    }

    // MARK: Notify only

    @Test func notifyOnlyShowsTheReleaseWithoutDownloading() async {
        let h = Self.harness(mode: .notifyOnly)
        await h.controller.checkAutomatically()
        #expect(h.controller.stage == .available(Kit.manifest))
        #expect(h.installer.stagedCount == 0)
        #expect(h.controller.presentation.menuItems.map(\.action) == [.downloadAndInstall, .download(Kit.manifest.releaseNotesURL)])

        h.controller.openDownloadPage()
        #expect(h.recorder.openedURLs == [Kit.manifest.releaseNotesURL])
    }

    @Test(arguments: [UpdateMode.notifyOnly, .off])
    func downloadAndInstallStagesVerifiesAndInstallsOnRequest(mode: UpdateMode) async {
        let h = Self.harness(mode: mode)
        await h.controller.checkNow()
        #expect(h.controller.stage == .available(Kit.manifest))

        await h.controller.downloadAndInstall()
        #expect(h.installer.stagedCount == 1)
        #expect(h.gate.disconnectCalls == 1)
        #expect(h.installer.installedCount == 1)
        #expect(h.recorder.relaunches == 1)
        #expect(h.controller.mode == mode)
        #expect(h.saved.modes.isEmpty)
    }

    @Test(arguments: [UpdateMode.notifyOnly, .off])
    func downloadAndInstallKeepsTheDownloadReadyWhileADiskIsBusy(mode: UpdateMode) async {
        let gate = ScriptedDiskGate(busy: ["Studio"])
        let h = Self.harness(mode: mode, gate: gate)
        await h.controller.checkNow()
        await h.controller.downloadAndInstall()

        #expect(h.controller.stage == .readyToInstall(Kit.manifest, stagedPath: Kit.staged(Kit.manifest).directory))
        #expect(h.controller.notice == "Can’t install while “Studio” is busy. Try again once idle.")
        #expect(h.installer.stagedCount == 1)
        #expect(h.installer.discardedCount == 0)
        #expect(gate.disconnectCalls == 0)
        #expect(h.recorder.relaunches == 0)
        #expect(h.controller.presentation.actions == [.download(Kit.manifest.releaseNotesURL), .install(versionLabel: "v0.2.0")])

        gate.busyDiskNames = []
        await h.controller.installNow()
        #expect(h.installer.stagedCount == 1)
        #expect(h.installer.installedCount == 1)
        #expect(h.recorder.relaunches == 1)
    }

    @Test func downloadAndInstallKeepsTheDownloadWhenADiskRefusesToDisconnect() async {
        let h = Self.harness(mode: .notifyOnly, gate: ScriptedDiskGate(refusing: [.smbDefault]))
        await h.controller.checkNow()
        await h.controller.downloadAndInstall()

        #expect(h.controller.stage == .readyToInstall(Kit.manifest, stagedPath: Kit.staged(Kit.manifest).directory))
        #expect(h.controller.notice == StatusText.updateFailure(.busyDisks([.smbDefault])))
        #expect(h.installer.discardedCount == 0)
        #expect(h.recorder.relaunches == 0)
    }

    @Test func aFailedDownloadAndInstallShowsTheFailure() async {
        let h = Self.harness(mode: .notifyOnly, installer: ScriptedInstaller(stageFailure: .checksumMismatch))
        await h.controller.checkNow()
        await h.controller.downloadAndInstall()
        #expect(h.controller.stage == .failed(.checksumMismatch))
        #expect(h.recorder.relaunches == 0)
    }

    @Test func downloadAndInstallDoesNothingWithoutAnAvailableReleaseOrAWritableLocation() async {
        let idle = Self.harness(mode: .notifyOnly)
        await idle.controller.downloadAndInstall()
        #expect(idle.installer.stagedCount == 0)
        #expect(idle.controller.stage == .idle)

        let readOnly = Self.harness(mode: .notifyOnly, canInstallInPlace: false)
        await readOnly.controller.checkNow()
        await readOnly.controller.downloadAndInstall()
        #expect(readOnly.installer.stagedCount == 0)
        #expect(readOnly.controller.stage == .available(Kit.manifest))
    }

    @Test func upToDateAndFailuresAreReported() async {
        let h = Self.harness(mode: .notifyOnly, results: [.upToDate, .failed(.networkUnavailable)])
        await h.controller.checkNow()
        #expect(h.controller.stage == .upToDate)
        await h.controller.checkNow()
        #expect(h.controller.stage == .failed(.networkUnavailable))
        h.controller.openDownloadPage()
        #expect(h.recorder.openedURLs == [UpdatePresentation.releasesURL])
    }

    // MARK: Download & ask

    @Test func downloadAndAskStagesThenWaitsForTheUser() async {
        let h = Self.harness(mode: .downloadAndAsk)
        await h.controller.checkAutomatically()
        #expect(h.controller.stage == .readyToInstall(Kit.manifest, stagedPath: Kit.staged(Kit.manifest).directory))
        #expect(h.installer.stagedCount == 1)
        #expect(h.installer.disconnectRequests == 0)
        #expect(h.recorder.relaunches == 0)

        await h.controller.checkAutomatically()
        #expect(h.checker.checks == 1)

        await h.controller.installNow()
        #expect(h.gate.disconnectCalls == 1)
        #expect(h.installer.installedCount == 1)
        #expect(h.recorder.relaunches == 1)
    }

    @MainActor
    final class StageLog {
        var controller: UpdateController?
        var stages: [UpdateStage] = []

        func recordAndTryToSwitchMode() async {
            guard let controller else { return }
            stages.append(controller.stage)
            await controller.setMode(.off)
        }
    }

    @Test func stagingShowsProgressThenVerificationAndHoldsTheMode() async {
        let log = StageLog()
        let progress = DownloadProgress(receivedBytes: 14 * 1024 * 1024, expectedBytes: 30 * 1024 * 1024)
        let installer = ScriptedInstaller(progressSteps: [.downloading(progress), .verifying]) { await log.recordAndTryToSwitchMode() }
        let h = Self.harness(mode: .downloadAndAsk, installer: installer)
        log.controller = h.controller

        await h.controller.checkAutomatically()

        #expect(log.stages == [.downloading(Kit.manifest, progress), .verifying(Kit.manifest)])
        #expect(h.controller.mode == .downloadAndAsk)
        #expect(h.saved.modes.isEmpty)
        #expect(h.controller.stage == .readyToInstall(Kit.manifest, stagedPath: Kit.staged(Kit.manifest).directory))
    }

    @Test func outsideAnAppBundleBackgroundModesFallBackToGitHub() async {
        let h = Self.harness(mode: .downloadAndAsk, canInstallInPlace: false)
        await h.controller.checkAutomatically()
        #expect(h.controller.stage == .available(Kit.manifest))
        #expect(h.installer.stagedCount == 0)
        #expect(h.controller.presentation.actions.contains(.download(Kit.manifest.releaseNotesURL)))
        #expect(h.controller.presentation.installLocationHint == "Move LOFT to Applications to install updates automatically.")
    }

    @Test func aReadOnlyInstallLocationExplainsItselfEvenForAnAvailableReleaseInNotifyMode() async {
        let h = Self.harness(mode: .notifyOnly, canInstallInPlace: false)
        await h.controller.checkAutomatically()
        #expect(h.controller.stage == .available(Kit.manifest))
        #expect(h.controller.presentation.installLocationHint == StatusText.moveToApplications)
        #expect(h.controller.presentation.actions.first == .download(Kit.manifest.releaseNotesURL))
    }

    @Test func aWritableInstallLocationNeedsNoHint() async {
        let h = Self.harness(mode: .downloadAndAsk)
        await h.controller.checkAutomatically()
        #expect(h.controller.presentation.installLocationHint == nil)
    }

    @Test func manualInstallIsRefusedWhileADiskIsBusy() async {
        let h = Self.harness(mode: .downloadAndAsk, gate: ScriptedDiskGate(busy: ["Studio"]))
        await h.controller.checkNow()
        await h.controller.installNow()

        #expect(h.controller.notice == "Can’t install while “Studio” is busy. Try again once idle.")
        #expect(h.gate.disconnectCalls == 0)
        #expect(h.installer.disconnectRequests == 0)
        #expect(h.recorder.relaunches == 0)
        guard case .readyToInstall = h.controller.stage else {
            Issue.record("Expected readyToInstall, got \(h.controller.stage)")
            return
        }
    }

    @Test func aDiskThatTurnsBusyDuringInstallKeepsTheDownload() async {
        let h = Self.harness(mode: .downloadAndAsk, gate: ScriptedDiskGate(refusing: [.smbDefault]))
        await h.controller.checkNow()
        await h.controller.installNow()

        #expect(h.controller.stage == .readyToInstall(Kit.manifest, stagedPath: Kit.staged(Kit.manifest).directory))
        #expect(h.controller.notice == StatusText.updateFailure(.busyDisks([.smbDefault])))
        #expect(h.installer.discardedCount == 0)
        #expect(h.recorder.relaunches == 0)
    }

    @Test func aStagingFailureIsShownWithTheGitHubFallback() async {
        let h = Self.harness(mode: .downloadAndAsk, installer: ScriptedInstaller(stageFailure: .checksumMismatch))
        await h.controller.checkNow()
        #expect(h.controller.stage == .failed(.checksumMismatch))
        #expect(h.controller.presentation.actions == [.download(Kit.manifest.releaseNotesURL), .check(isEnabled: true)])
    }

    @Test func anInstallFailureDiscardsTheDownload() async {
        let h = Self.harness(mode: .downloadAndAsk, installer: ScriptedInstaller(installFailure: .installFailed))
        await h.controller.checkNow()
        await h.controller.installNow()
        #expect(h.controller.stage == .failed(.installFailed))
        #expect(h.installer.discardedCount == 1)
        #expect(h.recorder.relaunches == 0)
    }

    // MARK: Install automatically

    @Test func autoInstallGoesStraightThroughWhenEveryDiskIsIdle() async {
        let h = Self.harness(mode: .autoInstall)
        await h.controller.checkAutomatically()
        #expect(h.installer.stagedCount == 1)
        #expect(h.gate.disconnectCalls == 1)
        #expect(h.installer.installedCount == 1)
        #expect(h.recorder.relaunches == 1)
    }

    @Test func autoInstallWaitsForBusyDisksThenProceeds() async {
        let gate = ScriptedDiskGate(busy: ["Studio"])
        let h = Self.harness(mode: .autoInstall, gate: gate)
        await h.controller.checkAutomatically()

        #expect(h.controller.stage == .waitingForIdle(Kit.manifest))
        #expect(gate.disconnectCalls == 0)
        #expect(h.recorder.relaunches == 0)
        #expect(h.controller.presentation.menuItems.map(\.title) == ["Update Ready (v0.2.0) — Waiting for Idle"])

        h.controller.disksChanged()
        for _ in 0..<50 { await Task.yield() }
        #expect(h.recorder.relaunches == 0)

        gate.busyDiskNames = []
        h.controller.disksChanged()
        await Self.eventually { h.recorder.relaunches == 1 }
        #expect(gate.disconnectCalls == 1)
        #expect(h.installer.installedCount == 1)
        h.controller.stop()
    }

    @Test func autoInstallNeverForcesADiskThatRefusesToDisconnect() async {
        let gate = ScriptedDiskGate(refusing: [.smbDefault])
        let h = Self.harness(mode: .autoInstall, gate: gate)
        await h.controller.checkAutomatically()

        #expect(h.controller.stage == .waitingForIdle(Kit.manifest))
        #expect(h.installer.installedCount == 0)
        #expect(h.installer.discardedCount == 0)
        #expect(h.recorder.relaunches == 0)
        h.controller.stop()
    }

    // MARK: Switching modes

    @Test func modeChangesArePersistedAtOnce() async {
        let h = Self.harness(mode: .notifyOnly, results: [.upToDate])
        await h.controller.setMode(.off)
        await h.controller.setMode(.off)
        #expect(h.saved.modes == [.off])
        #expect(h.controller.mode == .off)

        h.saved.accepts = false
        await h.controller.setMode(.autoInstall)
        #expect(h.controller.mode == .off)
        #expect(h.controller.notice == "Couldn’t save the settings file.")
    }

    @Test func turningUpdatesBackOnChecksRightAway() async {
        let h = Self.harness(mode: .off, results: [.upToDate])
        await h.controller.setMode(.notifyOnly)
        #expect(h.checker.checks == 1)
        #expect(h.controller.stage == .upToDate)
    }

    @Test func choosingABackgroundModeStagesAnAvailableRelease() async {
        let h = Self.harness(mode: .notifyOnly)
        await h.controller.checkNow()
        await h.controller.setMode(.downloadAndAsk)
        #expect(h.installer.stagedCount == 1)
        #expect(h.controller.stage == .readyToInstall(Kit.manifest, stagedPath: Kit.staged(Kit.manifest).directory))
    }

    @Test func leavingAutoInstallWhileWaitingAsksInstead() async {
        let h = Self.harness(mode: .autoInstall, gate: ScriptedDiskGate(busy: ["Studio"]))
        await h.controller.checkNow()
        #expect(h.controller.stage == .waitingForIdle(Kit.manifest))

        await h.controller.setMode(.downloadAndAsk)
        #expect(h.controller.stage == .readyToInstall(Kit.manifest, stagedPath: Kit.staged(Kit.manifest).directory))
        #expect(h.installer.stagedCount == 1)
    }
}

/// The view model's side of updates: persisted mode, menu items and the safe-disconnect gate.
@MainActor
final class LOFTViewModelUpdateTests {
    let home: URL

    init() throws {
        home = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: "loft-u-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
    }

    deinit {
        try? FileManager.default.removeItem(at: home)
    }

    private func makeModel(_ composition: AppComposition) throws -> LOFTViewModel {
        let suite = home.appending(path: "defaults").path(percentEncoded: false)
        return LOFTViewModel(composition: composition, defaults: try #require(UserDefaults(suiteName: suite)))
    }

    @Test func launchResealsPasswordsFromTheOldBuildBeforeAnyCredentialIsUsed() async throws {
        let keychain = TestKeychain()
        let account = StoredAccount(id: AccountID(rawValue: "owner")!, label: "Owner", username: "owner")
        keychain.plant(service: AccountPassword.keychainService, account: account.id.rawValue, secret: Data("test-only".utf8), seal: "old-build")
        let composition = TestComposition.make(
            home: home,
            credentials: KeychainCredentialStore(keychain: keychain, resealer: KeychainResealer(build: "new-build"))
        )
        try composition.accountStore.upsert(account)
        let model = try makeModel(composition)

        model.launch()
        await model.launchSeal?.value

        #expect(keychain.seal(service: AccountPassword.keychainService, account: account.id.rawValue) == "new-build")
        #expect(try keychain.copy(service: AccountPassword.keychainService, account: account.id.rawValue) == Data("test-only".utf8))
        await model.prepareForTermination()
    }

    @Test func theModeIsStoredAndTimingSavesKeepIt() async throws {
        let composition = TestComposition.make(home: home)
        let model = try makeModel(composition)
        #expect(model.setupState.updates.mode == .notifyOnly)

        await model.setupActions().setUpdateMode(.autoInstall)
        #expect(composition.settingsStore.load().updateMode == .autoInstall)
        #expect(model.setupState.updates.mode == .autoInstall)

        var timing = TimingPolicy.standard
        timing.maxRetryAttempts += 1
        model.saveTiming(timing)
        #expect(composition.settingsStore.load().updateMode == .autoInstall)
        #expect(try makeModel(composition).setupState.updates.mode == .autoInstall)
    }

    @Test func theMenuAndSettingsFollowTheUpdateStage() async throws {
        let recorder = UpdateRecorder()
        let services = UpdateTestKit.services(checker: ScriptedChecker([.available(UpdateTestKit.manifest)]), recorder: recorder)
        let model = try makeModel(TestComposition.make(home: home, updates: services))
        #expect(model.menuState.updateItems.isEmpty)

        await model.updates.checkNow()
        #expect(model.menuState.updateItems.map(\.title) == ["Update to v0.2.0…", "Download from GitHub…"])
        #expect(model.setupState.updates.actions == [.download(UpdateTestKit.manifest.releaseNotesURL), .downloadAndInstall(versionLabel: "v0.2.0")])

        model.performUpdateMenuAction(.download(UpdateTestKit.manifest.releaseNotesURL))
        model.performUpdateAction(.download(UpdateTestKit.manifest.releaseNotesURL))
        #expect(recorder.openedURLs == [UpdateTestKit.manifest.releaseNotesURL, UpdateTestKit.manifest.releaseNotesURL])

        model.performUpdateMenuAction(.openSettings)
        #expect(model.settingsRequest?.target == .general)
    }

    @Test func theUpdateMenuItemDownloadsAndInstallsInNotifyOnlyMode() async throws {
        let recorder = UpdateRecorder()
        let installer = ScriptedInstaller()
        let services = UpdateTestKit.services(checker: ScriptedChecker([.available(UpdateTestKit.manifest)]), installer: installer, recorder: recorder)
        let model = try makeModel(TestComposition.make(home: home, updates: services))
        await model.updates.checkNow()

        model.performUpdateMenuAction(.downloadAndInstall)
        await UpdateControllerTests.eventually { recorder.relaunches == 1 }
        #expect(installer.stagedCount == 1)
        #expect(installer.installedCount == 1)
        #expect(model.setupState.updates.mode == .notifyOnly)
    }

    @Test func withNoDisksNothingBlocksAnInstall() async throws {
        let model = try makeModel(TestComposition.make(home: home))
        #expect(model.busyDiskNames.isEmpty)
        #expect(await model.prepareSafeDisconnectForUpdate().isEmpty)
    }

    @Test func busyMeansUploadingDrainingOrMidOperation() {
        let route = PreviewFixtures.homeSMB.id
        #expect(PreviewFixtures.homeUploading.isBusyForUpdate)
        #expect(!PreviewFixtures.homeConnected.isBusyForUpdate)
        #expect(!PreviewFixtures.archiveOffline.isBusyForUpdate)
        #expect(Snapshot(state: .connected(.smb), activeRoute: route, pendingUploadCount: 1).isBusyForUpdate)
        #expect(Snapshot(state: .connected(.smb), intent: .stayDisconnected, activeRoute: route, operation: .unmounting(.disconnect)).isBusyForUpdate)
    }
}
