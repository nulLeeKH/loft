import Foundation
import LOFTCore
import LOFTPlatform
import Observation

/// What the update flow needs to know about the disks. Only an idle disk is ever disconnected for an install.
@MainActor
protocol UpdateDiskGate: AnyObject {
    /// Disks uploading, draining or in the middle of a mount operation.
    var busyDiskNames: [String] { get }
    /// Safely disconnects every idle disk and returns the ones that could not be, touching none if any is busy.
    func prepareSafeDisconnectForUpdate() async -> [ProfileID]
}

/// Runs the four update modes: the daily background check, background staging, and installs that wait
/// for every disk to be idle. Network, installer, browser and relaunch all come from `UpdateServices`.
@MainActor
@Observable
final class UpdateController {
    private(set) var stage: UpdateStage = .idle
    private(set) var mode: UpdateMode
    private(set) var notice: String?
    private(set) var knownManifest: UpdateManifest?

    @ObservationIgnored weak var gate: (any UpdateDiskGate)?
    @ObservationIgnored private let services: UpdateServices
    @ObservationIgnored private let saveMode: @MainActor (UpdateMode) -> Bool
    @ObservationIgnored private var staged: StagedUpdate?
    @ObservationIgnored private var schedule: Task<Void, Never>?
    @ObservationIgnored private var idleWatch: Task<Void, Never>?
    @ObservationIgnored private var isInstalling = false

    init(services: UpdateServices, mode: UpdateMode, saveMode: @escaping @MainActor (UpdateMode) -> Bool) {
        self.services = services
        self.mode = mode
        self.saveMode = saveMode
    }

    var presentation: UpdatePresentation {
        UpdatePresentation(
            stage: stage,
            mode: mode,
            currentVersion: services.currentVersion.description,
            knownManifest: knownManifest,
            notice: notice,
            canInstallInPlace: services.canInstallInPlace
        )
    }

    // MARK: - Lifecycle

    /// Checks right away, then once per `checkInterval`. Each tick is skipped while updates are off.
    func start() {
        guard schedule == nil else { return }
        let services = services
        schedule = Task { [weak self] in
            while !Task.isCancelled {
                guard let controller = self else { return }
                await controller.checkAutomatically()
                await services.sleep(services.checkInterval)
            }
        }
    }

    func stop() {
        schedule?.cancel()
        schedule = nil
        idleWatch?.cancel()
        idleWatch = nil
    }

    // MARK: - Checking

    func checkAutomatically() async {
        guard mode.checksAutomatically, canStartCheck else { return }
        await runCheck()
    }

    /// **Check for Updates**, which works in every mode.
    func checkNow() async {
        guard canStartCheck else { return }
        await runCheck()
    }

    private var canStartCheck: Bool {
        switch stage {
        case .idle, .upToDate, .available, .failed: true
        case .checking, .downloading, .verifying, .readyToInstall, .waitingForIdle, .installing: false
        }
    }

    private func runCheck() async {
        notice = nil
        stage = .checking
        switch await services.checker.check() {
        case .upToDate:
            stage = .upToDate
        case .failed(let failure):
            stage = .failed(failure)
        case .available(let manifest):
            knownManifest = manifest
            await proceed(with: manifest)
        }
    }

    /// Stages in the background when the mode asks for it and this build can verify an install.
    private func proceed(with manifest: UpdateManifest) async {
        guard mode.downloadsInBackground, services.canInstallInPlace else {
            stage = .available(manifest)
            return
        }
        guard let staged = await stageDownload(of: manifest) else { return }
        if mode.installsAutomatically {
            await installWhenIdle()
        } else {
            stage = .readyToInstall(manifest, stagedPath: staged.directory)
        }
    }

    /// Downloads and verifies the release unless it is already staged. A failure becomes the stage.
    private func stageDownload(of manifest: UpdateManifest) async -> StagedUpdate? {
        if let staged, staged.manifest == manifest { return staged }
        discardStaged()
        stage = .downloading(manifest, .starting)
        do throws(UpdateFailure) {
            let downloaded = try await services.installer.stageUpdate(manifest: manifest) { [weak self] step in
                await self?.report(step, for: manifest)
            }
            staged = downloaded
            return downloaded
        } catch {
            stage = .failed(error)
            return nil
        }
    }

    /// Ignores a late report once staging has moved on, so a finished download never flickers back.
    private func report(_ step: StagingProgress, for manifest: UpdateManifest) {
        switch (stage, step) {
        case (.downloading(let current, _), .downloading(let progress)) where current == manifest:
            stage = .downloading(manifest, progress)
        case (.downloading(let current, _), .verifying) where current == manifest:
            stage = .verifying(manifest)
        default:
            break
        }
    }

    // MARK: - Mode

    func setMode(_ newMode: UpdateMode) async {
        guard newMode != mode, !presentation.locksModePicker else { return }
        guard saveMode(newMode) else {
            notice = "Couldn’t save the settings file."
            return
        }
        let wasOff = !mode.checksAutomatically
        mode = newMode
        notice = nil
        switch stage {
        case .available(let manifest):
            await proceed(with: manifest)
        case .readyToInstall where newMode.installsAutomatically:
            await installWhenIdle()
        case .waitingForIdle(let manifest) where !newMode.installsAutomatically:
            idleWatch?.cancel()
            idleWatch = nil
            if let staged { stage = .readyToInstall(manifest, stagedPath: staged.directory) }
        case .idle where wasOff:
            await checkAutomatically()
        default:
            break
        }
    }

    // MARK: - Installing

    /// **Download & Install** for a release that was only announced. While any disk is busy the verified
    /// download is kept as ready to install, so the user can retry once every disk is idle.
    func downloadAndInstall() async {
        guard case .available(let manifest) = stage, services.canInstallInPlace, !isInstalling else { return }
        notice = nil
        guard let staged = await stageDownload(of: manifest) else { return }
        stage = .readyToInstall(manifest, stagedPath: staged.directory)
        await installNow()
    }

    /// **Install & Relaunch**. Refused with a message while any disk is busy; the download is kept.
    func installNow() async {
        guard let staged, !isInstalling else { return }
        let busy = gate?.busyDiskNames ?? []
        guard busy.isEmpty else {
            notice = StatusText.installRefused(busy: busy)
            return
        }
        await install(staged, automatic: false)
    }

    /// Called whenever a disk's state changes, so a waiting install goes ahead as soon as all are idle.
    func disksChanged() {
        guard case .waitingForIdle = stage, !isInstalling, gate?.busyDiskNames.isEmpty ?? true else { return }
        Task { await installWhenIdle() }
    }

    private func installWhenIdle() async {
        guard let staged, !isInstalling else { return }
        guard gate?.busyDiskNames.isEmpty ?? true else {
            wait(for: staged.manifest)
            return
        }
        await install(staged, automatic: true)
    }

    private func install(_ staged: StagedUpdate, automatic: Bool) async {
        isInstalling = true
        defer { isInstalling = false }
        notice = nil
        let manifest = staged.manifest
        stage = .installing(manifest)
        do throws(UpdateFailure) {
            try await services.installer.installStagedUpdate(staged, prepareSafeDisconnect: { await self.safeDisconnect() })
            idleWatch?.cancel()
            idleWatch = nil
            self.staged = nil
            services.relaunch()
        } catch {
            guard case .busyDisks = error else {
                discardStaged()
                stage = .failed(error)
                return
            }
            if automatic {
                wait(for: manifest)
            } else {
                stage = .readyToInstall(manifest, stagedPath: staged.directory)
                notice = StatusText.updateFailure(error)
            }
        }
    }

    private func safeDisconnect() async -> [ProfileID] {
        await gate?.prepareSafeDisconnectForUpdate() ?? []
    }

    /// Retries on its own every `idleRetryInterval`, besides every disk change, until the install goes through.
    private func wait(for manifest: UpdateManifest) {
        stage = .waitingForIdle(manifest)
        guard idleWatch == nil else { return }
        let services = services
        idleWatch = Task { [weak self] in
            while !Task.isCancelled {
                await services.sleep(services.idleRetryInterval)
                guard !Task.isCancelled, let controller = self else { return }
                guard case .waitingForIdle = controller.stage else {
                    controller.idleWatch = nil
                    return
                }
                await controller.installWhenIdle()
            }
        }
    }

    private func discardStaged() {
        guard let staged else { return }
        services.installer.discard(staged)
        self.staged = nil
    }

    // MARK: - Links

    func openDownloadPage() {
        services.openURL(presentation.downloadURL)
    }
}
