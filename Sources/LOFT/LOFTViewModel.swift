import AppKit
import LOFTCore
import LOFTPlatform
import Observation

/// The single UI-facing object. It runs one state machine per disk, mirrors their snapshots and
/// turns menu and setup actions into state machine events. Secrets pass through only as wipeable byte arrays.
@MainActor
@Observable
final class LOFTViewModel: UpdateDiskGate {
    static let autoConnectKeyPrefix = "LOFT.autoConnect."
    static let legacyAutoConnectKey = "LOFT.autoConnect"

    private(set) var disks: [DiskPresentation] = []
    private(set) var accounts: [StoredAccount] = []
    private(set) var accountsWithPassword: Set<AccountID> = []
    private(set) var timing: TimingPolicy
    private(set) var environment: EnvironmentStatus
    private(set) var isCheckingEnvironment = false
    private(set) var isSaving = false
    private(set) var setupFeedback: SetupFeedback?
    private(set) var loginItemStatus: LoginItemStatus
    private(set) var settingsRequest: SettingsRequest?
    private(set) var routeTests = RouteTestBoard()
    let updates: UpdateController

    @ObservationIgnored private let composition: AppComposition
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var sessions: [ProfileID: ProfileSession] = [:]
    @ObservationIgnored private var snapshotObservations: [ProfileID: Task<Void, Never>] = [:]
    @ObservationIgnored private var sleepWakeObservation: Task<Void, Never>?
    @ObservationIgnored private var hasLaunched = false
    /// The launch pass that re-seals keychain items and then starts the disks.
    @ObservationIgnored private(set) var launchSeal: Task<Void, Never>?
    @ObservationIgnored private var recoveredConfigs: Set<ProfileID> = []

    init(composition: AppComposition, defaults: UserDefaults = .standard) {
        self.composition = composition
        self.defaults = defaults
        let settings = composition.settingsStore.load()
        timing = settings.timing
        environment = EnvironmentStatus.inspect(rcloneLocator: composition.rcloneLocator)
        loginItemStatus = composition.loginItems.status
        let settingsStore = composition.settingsStore
        updates = UpdateController(services: composition.updates, mode: settings.updateMode) { mode in
            var stored = settingsStore.load()
            stored.updateMode = mode
            return (try? settingsStore.save(stored)) != nil
        }
        updates.gate = self
    }

    // MARK: - Presentation

    var menuState: MenuState {
        MenuState(
            disks: disks,
            setupNeedsAttention: setupNeedsAttention,
            updateItems: updates.presentation.menuItems
        )
    }

    var setupState: SetupState {
        SetupState(
            disks: disks,
            accounts: accounts,
            accountsWithPassword: accountsWithPassword,
            timing: timing,
            environment: environment,
            isLaunchAtLoginEnabled: loginItemStatus == .enabled,
            isCheckingEnvironment: isCheckingEnvironment,
            isSaving: isSaving,
            feedback: setupFeedback,
            routeTests: routeTests,
            updates: updates.presentation
        )
    }

    var setupNeedsAttention: Bool {
        guard !disks.isEmpty else { return true }
        let fixableDiskProblem = disks.contains { disk in
            disk.snapshot.state.attentionReason.map(StatusText.isFixableInSetup) ?? false
        }
        return fixableDiskProblem || environment.hasProblem
    }

    func menuActions() -> MenuActions {
        MenuActions(
            performPrimaryAction: { [weak self] in self?.performPrimaryAction(for: $0) },
            openInFinder: { [weak self] in self?.openInFinder($0) },
            setMode: { [weak self] in self?.setMode($1, for: $0) },
            requestSettings: { [weak self] in self?.requestSettings($0) },
            performUpdateAction: { [weak self] in self?.performUpdateMenuAction($0) },
            quit: { NSApp.terminate(nil) }
        )
    }

    func setupActions() -> SetupActions {
        SetupActions(
            saveDisk: { [weak self] in await self?.saveDisk($0) },
            performPrimaryAction: { [weak self] in self?.performPrimaryAction(for: $0) },
            removeDisk: { [weak self] in await self?.removeDisk($0) ?? false },
            saveAccount: { [weak self] in await self?.saveAccount($0, password: $1) },
            removeAccount: { [weak self] in await self?.removeAccount($0) },
            saveTiming: { [weak self] in self?.saveTiming($0) },
            setLaunchAtLogin: { [weak self] in self?.setLaunchAtLogin($0) },
            recheckEnvironment: { [weak self] in await self?.recheckEnvironment() },
            clearFeedback: { [weak self] in self?.setupFeedback = nil },
            testRoute: { [weak self] in await self?.testRoute($0, in: $1) },
            draftChanged: { [weak self] in self?.routeTests.draftChanged(from: $0, to: $1) },
            resetRouteTests: { [weak self] in self?.routeTests.clearAll() },
            setUpdateMode: { [weak self] in await self?.updates.setMode($0) },
            performUpdateAction: { [weak self] in self?.performUpdateAction($0) }
        )
    }

    // MARK: - Lifecycle

    /// Re-seals keychain items left by an earlier build in one pass, then starts every stored disk,
    /// or waits for first-time setup when there is none.
    func launch() {
        guard !hasLaunched else { return }
        hasLaunched = true
        reloadAccounts()
        observeSleepAndWake()
        let profiles = composition.storedProfiles()
        let starts = profiles.map { profile in (session: replaceSession(with: profile), autoConnect: autoConnect(for: profile.id)) }
        let credentials = composition.credentials
        let accountIDs = accounts.map(\.id)
        let profileIDs = profiles.map(\.id)
        launchSeal = Task {
            await Task.detached(priority: .userInitiated) {
                _ = credentials.resealAllIfNeeded(accounts: accountIDs, profiles: profileIDs)
            }.value
            for start in starts {
                Task { await start.session.machine.start(autoConnect: start.autoConnect) }
            }
        }
        updates.start()
    }

    /// Unmounts idle volumes before quitting. A busy volume stays mounted so rclone can finish uploading.
    func prepareForTermination() async {
        sleepWakeObservation?.cancel()
        updates.stop()
        let machines = sessions.values.map(\.machine)
        await withTaskGroup(of: Void.self) { group in
            for machine in machines {
                group.addTask {
                    let current = await machine.snapshot
                    if current.isMounted || current.intent == .stayConnected {
                        await machine.send(.userRequestedDisconnect)
                    }
                    await machine.stop()
                }
            }
        }
    }

    // MARK: - Menu actions

    func performPrimaryAction(for id: ProfileID) {
        guard let disk = disk(id) else { return }
        let action = disk.primaryAction
        rememberConnectChoice(action != .disconnect, for: id)
        let event: ConnectionEvent = switch action {
        case .connect: .userRequestedConnect
        case .disconnect: .userRequestedDisconnect
        case .retry: .userRequestedRetry
        }
        send(event, to: id)
    }

    func setMode(_ mode: ModePreference, for id: ProfileID) {
        guard let disk = disk(id), disk.profile.modePreference != mode, disk.availableModes.contains(mode) else { return }
        var updated = disk.profile
        updated.modePreference = mode
        try? composition.store.save(updated)
        updateDisk(id) { $0.profile = updated }
        send(.userChangedMode(mode), to: id)
    }

    func openInFinder(_ id: ProfileID) {
        guard let disk = disk(id), let mountGuard = composition.mountGuard(for: disk.profile),
              mountGuard.mountedFileSystem() != nil else { return }
        NSWorkspace.shared.open(mountGuard.mountPoint)
    }

    func setLaunchAtLogin(_ isEnabled: Bool) {
        let loginItems = composition.loginItems
        try? isEnabled ? loginItems.enable() : loginItems.disable()
        loginItemStatus = loginItems.status
    }

    /// Remembers which menu item opened settings, so the window lands on the matching tab and mode.
    func requestSettings(_ target: SettingsTarget) {
        settingsRequest = SettingsRequest(target: target)
    }

    // MARK: - Setup: environment, startup and timing

    func refreshLoginItemStatus() {
        loginItemStatus = composition.loginItems.status
    }

    /// Re-inspects the bundled rclone. Disks stuck on a component problem reconnect once it is found.
    func recheckEnvironment() async {
        guard !isCheckingEnvironment else { return }
        isCheckingEnvironment = true
        defer { isCheckingEnvironment = false }

        let status = EnvironmentStatus.inspect(rcloneLocator: composition.rcloneLocator)
        environment = status
        guard !status.hasProblem else { return }
        for disk in disks where disk.snapshot.state.attentionReason.map(StatusText.isSystemComponentProblem) == true {
            send(.userRequestedRetry, to: disk.id)
        }
    }

    func saveTiming(_ newTiming: TimingPolicy) {
        timing = newTiming
        do {
            var settings = composition.settingsStore.load()
            settings.timing = newTiming
            try composition.settingsStore.save(settings)
            setupFeedback = SetupFeedback(text: "Timing settings saved.", isError: false)
        } catch {
            setupFeedback = SetupFeedback(text: "Couldn’t save the settings file.", isError: true)
        }
        for machine in sessions.values.map(\.machine) {
            Task { await machine.apply(newTiming) }
        }
    }

    // MARK: - Updates

    func performUpdateAction(_ action: UpdateAction) {
        switch action {
        case .check: Task { await updates.checkNow() }
        case .downloadAndInstall: Task { await updates.downloadAndInstall() }
        case .install: Task { await updates.installNow() }
        case .download: updates.openDownloadPage()
        }
    }

    func performUpdateMenuAction(_ action: UpdateMenuAction) {
        switch action {
        case .downloadAndInstall: Task { await updates.downloadAndInstall() }
        case .install: Task { await updates.installNow() }
        case .download: updates.openDownloadPage()
        case .openSettings: requestSettings(.general)
        }
    }

    var busyDiskNames: [String] {
        disks.filter(\.isBusyForUpdate).map(\.name)
    }

    /// Checks every disk first and disconnects none while any is busy, so a refused install leaves
    /// everything connected. A disk that turns busy mid-way is reconnected along with the others.
    func prepareSafeDisconnectForUpdate() async -> [ProfileID] {
        let ordered = sessions.values.sorted { $0.profile.id.rawValue < $1.profile.id.rawValue }
        var busy: [ProfileID] = []
        for session in ordered {
            let current = await session.machine.snapshot
            guard current.isMounted || current.operation != nil else { continue }
            if current.isBusyForUpdate {
                busy.append(session.profile.id)
            } else if current.isMounted, await session.engine.busyCause(profile: session.profile) != nil {
                busy.append(session.profile.id)
            }
        }
        guard busy.isEmpty else { return busy }

        var disconnected: [ProfileID] = []
        for session in ordered {
            switch await freeForReconfiguration(session) {
            case .ready(let wasConnected):
                if wasConnected { disconnected.append(session.profile.id) }
            case .refused:
                busy.append(session.profile.id)
            }
        }
        if !busy.isEmpty {
            for id in disconnected { send(.userRequestedConnect, to: id) }
        }
        return busy
    }

    // MARK: - Setup: route tests

    /// Probes one route of the unsaved draft in a throwaway config locked with a one-time passphrase.
    /// The disk's keychain config secret is neither read nor created, so a test never raises its prompt.
    func testRoute(_ id: RouteID, in draft: DiskDraft) async {
        guard let ticket = routeTests.begin(id) else { return }
        let status = await routeTestStatus(id, in: draft)
        routeTests.finish(id, ticket: ticket, with: status)
    }

    private func routeTestStatus(_ id: RouteID, in draft: DiskDraft) async -> RouteTestStatus {
        var absorbed = draft
        absorbed.absorbPastedAddress(in: id)
        guard let index = absorbed.routes.firstIndex(where: { $0.id == id }) else { return .failed("Route not found.") }
        let route: RouteConfig
        do {
            route = try absorbed.routes[index].makeConfig(position: index + 1, knownAccounts: Set(accounts.map(\.id)))
        } catch {
            return .failed(error.message)
        }
        guard let account = accounts.first(where: { $0.id == route.accountID }), accountsWithPassword.contains(account.id) else {
            return .failed("“\(setupState.accountLabel(route.accountID))” has no password.")
        }
        let owner = draft.existingID ?? DiskDraft.profileID(for: draft.volumeName, avoiding: Set(disks.map(\.id)))
        guard var login = try? composition.credentials.login(for: account) else {
            return .failed("Couldn’t read the account password.")
        }
        let result = await composition.routeProber.test(route, folder: absorbed.normalizedFolder, profileID: owner, login: &login)
        return StatusText.routeTest(result, route.mountProtocol)
    }

    // MARK: - Setup: disks

    /// Saves the disk, deletes the remotes of removed routes from its encrypted rclone config, writes
    /// every new or changed route using the chosen account's keychain password, then verifies each route
    /// by listing it. A connected disk is first disconnected safely when idle; a busy one is left
    /// connected and the save is refused. The draft's Keep connected choice is stored as the disk's
    /// Connect or Disconnect choice, and the disk connects only when that is on and a route works.
    /// Returns the profile exactly as stored, so the editor can show it without reading a list that
    /// may not have caught up yet.
    @discardableResult
    func saveDisk(_ draft: DiskDraft) async -> NASProfile? {
        guard !isSaving else { return nil }
        isSaving = true
        defer { isSaving = false }

        let existing = draft.existingID.flatMap { disk($0)?.profile }
        let profile: NASProfile
        do {
            let knownAccounts = Set(accounts.map(\.id)).union(existing?.routes.map(\.accountID) ?? [])
            let otherDisks = disks.map(\.profile).filter { $0.id != existing?.id }
            profile = try draft.makeProfile(otherDisks: otherDisks, knownAccounts: knownAccounts)
        } catch {
            return fail(error.message)
        }

        if let existing, let blocked = unsentChangesBlockingRemoval(from: existing, keeping: profile) {
            return fail(blocked)
        }
        let changedRoutes = profile.routes.filter { existing?.route($0.id) != $0 }
        let removedRoutes = Self.removedRoutes(from: existing, keeping: profile)
        if let missing = changedRoutes.first(where: { !accountsWithPassword.contains($0.accountID) }) {
            return fail("“\(setupState.accountLabel(missing.accountID))” has no password. Add one in the Accounts tab.")
        }
        var disconnectedForSave: ProfileSession?
        if let existing, let session = sessions[existing.id] {
            switch await freeForReconfiguration(session) {
            case .ready(let wasConnected):
                if wasConnected { disconnectedForSave = session }
            case .refused(let cause):
                return fail(SafeReconfiguration.refusalMessage(cause, diskName: existing.displayName))
            }
        }

        setupFeedback = SetupFeedback(text: "Saving…", isError: false)
        if let failure = await persist(profile, writing: changedRoutes, removing: removedRoutes) {
            if failure.isProfileStored {
                rememberConnectChoice(draft.keepConnected, for: profile.id)
                let session = replaceSession(with: profile)
                await session.machine.start(autoConnect: disconnectedForSave != nil && draft.keepConnected)
            } else if let session = disconnectedForSave {
                send(.userRequestedConnect, to: session.profile.id)
            }
            return fail(failure.message)
        }

        setupFeedback = SetupFeedback(text: "Checking connection…", isError: false)
        rememberConnectChoice(draft.keepConnected, for: profile.id)
        let session = replaceSession(with: profile)
        let results = await verify(profile, using: session.engine)
        let anyRouteWorks = results.contains { $0.result == .ok }
        await session.machine.start(autoConnect: draft.keepConnected && anyRouteWorks)
        setupFeedback = SetupFeedback(
            text: Self.saveSummary(results, profile: profile, keepConnected: draft.keepConnected),
            isError: !anyRouteWorks
        )
        return profile
    }

    /// Routes the stored profile had that the saved one dropped, in their old order.
    static func removedRoutes(from existing: NASProfile?, keeping updated: NASProfile) -> [RouteID] {
        let kept = Set(updated.routes.map(\.id))
        return (existing?.routes ?? []).map(\.id).filter { !kept.contains($0) }
    }

    /// Forgets a disconnected disk. Its cache and encrypted config stay on disk untouched (I7).
    func removeDisk(_ id: ProfileID) async -> Bool {
        guard !isSaving, let disk = disk(id) else { return false }
        isSaving = true
        defer { isSaving = false }
        if let blocked = await reconfigurationBlocker(for: id) {
            setupFeedback = SetupFeedback(text: blocked, isError: true)
            return false
        }
        let pending = composition.health.pendingCacheUploads(for: disk.profile)
        guard pending.isEmpty else {
            setupFeedback = SetupFeedback(text: "“\(disk.name)” still has unsent changes and can’t be removed.", isError: true)
            return false
        }
        do {
            try composition.store.removeProfile(id)
        } catch {
            setupFeedback = SetupFeedback(text: "Couldn’t delete the settings file.", isError: true)
            return false
        }
        if let session = sessions.removeValue(forKey: id) {
            Task { await session.machine.stop() }
        }
        snapshotObservations.removeValue(forKey: id)?.cancel()
        disks.removeAll { $0.id == id }
        defaults.removeObject(forKey: Self.autoConnectKey(for: id))
        setupFeedback = SetupFeedback(text: "Removed “\(disk.name)” from the list.", isError: false)
        return true
    }

    // MARK: - Setup: accounts

    /// Saves an account. A changed login is rewritten into every disk that uses it, which is
    /// refused while one of those disks is connected. `password` is wiped before returning.
    @discardableResult
    func saveAccount(_ draft: AccountDraft, password: [UInt8]) async -> AccountID? {
        var password = password
        defer { Self.wipe(&password) }
        guard !isSaving else { return nil }
        isSaving = true
        defer { isSaving = false }

        let existing = draft.existingID.flatMap { id in accounts.first { $0.id == id } }
        let account: StoredAccount
        do {
            let hasPassword = !password.isEmpty || existing.map { accountsWithPassword.contains($0.id) } == true
            account = try draft.makeAccount(hasPassword: hasPassword, taken: Set(accounts.map(\.id)))
        } catch {
            return fail(error.message)
        }

        let loginChanged = existing.map { $0.username != account.username || !password.isEmpty } ?? false
        let affectedDisks = loginChanged ? disks.map(\.profile).filter { $0.uses(account.id) } : []
        for disk in affectedDisks {
            if await reconfigurationBlocker(for: disk.id) != nil {
                return fail("“\(disk.displayName)” is connected with this account. Choose Safely Disconnect first.")
            }
        }

        do {
            if !password.isEmpty { try composition.credentials.savePassword(&password, for: account.id) }
            try composition.accountStore.upsert(account)
        } catch {
            return fail("Couldn’t save the account.")
        }
        reloadAccounts()

        for disk in affectedDisks {
            let routes = disk.routes.filter { $0.accountID == account.id }
            if let failure = await persist(disk, writing: routes) { return fail("“\(disk.displayName)”: \(failure.message)") }
        }
        setupFeedback = SetupFeedback(text: "Saved “\(account.label)”.", isError: false)
        return account.id
    }

    func removeAccount(_ id: AccountID) async {
        guard !isSaving else { return }
        if let user = disks.first(where: { $0.profile.uses(id) }) {
            setupFeedback = SetupFeedback(text: "This account is used by “\(user.name)” and can’t be deleted.", isError: true)
            return
        }
        do {
            try composition.credentials.deletePassword(for: id)
            try composition.accountStore.remove(id)
        } catch {
            setupFeedback = SetupFeedback(text: "Couldn’t delete the account.", isError: true)
            return
        }
        reloadAccounts()
        setupFeedback = SetupFeedback(text: "Account deleted.", isError: false)
    }

    // MARK: - Private

    private func disk(_ id: ProfileID) -> DiskPresentation? {
        disks.first { $0.id == id }
    }

    private func updateDisk(_ id: ProfileID, _ change: (inout DiskPresentation) -> Void) {
        guard let index = disks.firstIndex(where: { $0.id == id }) else { return }
        change(&disks[index])
    }

    private func fail<Value>(_ message: String) -> Value? {
        setupFeedback = SetupFeedback(text: message, isError: true)
        return nil
    }

    private func reloadAccounts() {
        accounts = composition.accountStore.loadAll().sorted { $0.label.localizedLowercase < $1.label.localizedLowercase }
        accountsWithPassword = Set(accounts.map(\.id).filter(composition.credentials.hasPassword(for:)))
    }

    private func freeForReconfiguration(_ session: ProfileSession) async -> SafeReconfiguration.Outcome {
        let machine = session.machine
        let engine = session.engine
        let profile = session.profile
        let gate = SafeReconfiguration(
            snapshot: { await machine.snapshot },
            busyCause: { await engine.busyCause(profile: profile) },
            requestDisconnect: { [weak self] in
                self?.setupFeedback = SetupFeedback(text: "Safely disconnecting…", isError: false)
                await machine.send(.userRequestedDisconnect)
            },
            restoreConnection: { await machine.send(.userRequestedRetry) }
        )
        return await gate.run()
    }

    private func reconfigurationBlocker(for id: ProfileID) async -> String? {
        guard let session = sessions[id] else { return nil }
        let current = await session.machine.snapshot
        guard current.isMounted || current.operation != nil else { return nil }
        return "“\(session.profile.displayName)” can’t be changed while connected. Choose Safely Disconnect first."
    }

    /// A route whose cache still holds unsent changes may not be removed: its data would lose its way home.
    private func unsentChangesBlockingRemoval(from existing: NASProfile, keeping updated: NASProfile) -> String? {
        let removed = Set(existing.routes.map(\.id)).subtracting(updated.routes.map(\.id))
        let pending = composition.health.pendingCacheUploads(for: existing)
        guard let blocked = removed.first(where: { pending[$0]?.isEmpty == false }) else { return nil }
        return "\(StatusText.routeName(blocked, in: existing.routes)) still has unsent changes and can’t be removed. Connect and let the upload finish first."
    }

    /// Why a save stopped. Once the settings file is written the profile is stored, even if its
    /// rclone config could not follow, and the disk list must then show the stored profile.
    private struct PersistFailure {
        var message: String
        var isProfileStored: Bool
    }

    private func persist(_ profile: NASProfile, writing routes: [RouteConfig], removing removed: [RouteID] = []) async -> PersistFailure? {
        let writer = composition.makeConfigWriter(for: profile)
        let configFile = composition.paths.profile(profile.id).rcloneConfig
        let hasStaleRemotes = !removed.isEmpty && FileManager.default.fileExists(atPath: configFile.path(percentEncoded: false))
        if !routes.isEmpty || hasStaleRemotes, writer == nil {
            return PersistFailure(message: "Can’t find rclone. Reinstall LOFT.app.", isProfileStored: false)
        }
        do {
            try composition.store.save(profile)
        } catch {
            return PersistFailure(message: "Couldn’t save the settings file.", isProfileStored: false)
        }
        do {
            let encryptedConfigExists = RcloneConfigWriter.isEncrypted(configAt: configFile)
            try await composition.credentials.prepareConfigSecret(for: profile.id, encryptedConfigExists: encryptedConfigExists)
        } catch {
            return PersistFailure(message: "Couldn’t create the config password in the keychain.", isProfileStored: true)
        }
        guard let failure = await writeConfig(profile, using: writer, writing: routes, removing: removed) else { return nil }
        guard failure.mayBeUnreadableConfig, let writer else {
            return PersistFailure(message: failure.message, isProfileStored: true)
        }
        if let rebuildFailure = await rebuildConfig(profile, using: writer) {
            return PersistFailure(message: rebuildFailure, isProfileStored: true)
        }
        return nil
    }

    /// Why writing `rclone.conf` stopped. An unlock failure usually means the keychain no longer lets
    /// this build read the secret the config was encrypted with, so the config can be rebuilt.
    private struct ConfigWriteFailure {
        var message: String
        var mayBeUnreadableConfig = false
    }

    private func writeConfig(_ profile: NASProfile, using writer: RcloneConfigWriter?, writing routes: [RouteConfig], removing removed: [RouteID]) async -> ConfigWriteFailure? {
        guard let writer else { return nil }
        do {
            try await writer.deleteRemotes(for: removed)
        } catch {
            return ConfigWriteFailure(
                message: "Couldn’t remove the deleted route from the connection details: \(Self.message(for: error))",
                mayBeUnreadableConfig: Self.mayBeUnreadableConfig(error)
            )
        }
        for route in routes {
            let routeName = StatusText.routeName(route.id, in: profile.routes)
            guard let account = accounts.first(where: { $0.id == route.accountID }),
                  var login = try? composition.credentials.login(for: account) else {
                return ConfigWriteFailure(message: "\(routeName): couldn’t read the account password.")
            }
            do {
                try await writer.write(route, profile: profile, login: &login)
            } catch {
                return ConfigWriteFailure(
                    message: "\(routeName): couldn’t save connection details: \(Self.message(for: error))",
                    mayBeUnreadableConfig: Self.mayBeUnreadableConfig(error)
                )
            }
        }
        return nil
    }

    static func mayBeUnreadableConfig(_ error: ConfigWriterError) -> Bool {
        switch error {
        case .encryptionFailed, .configLocked: true
        case .layout, .cannotCreateConfigFile, .encryptionMarkerMissing, .controlDaemonUnavailable, .controlDaemonAlreadyRunning, .remoteRejected: false
        }
    }

    /// Recreates a disconnected disk's encrypted `rclone.conf` from its stored profile and the account
    /// pool under a fresh config secret owned by the running build. Nothing in the old config is lost:
    /// every value it held comes from `profiles.json` and the keychain. Refused unless every route's
    /// account has a password, so a rebuild can never leave a disk with fewer routes than it had.
    private func rebuildConfig(_ profile: NASProfile, using writer: RcloneConfigWriter) async -> String? {
        if let missing = profile.routes.first(where: { !accountsWithPassword.contains($0.accountID) }) {
            return "Couldn’t unlock the connection details, and “\(setupState.accountLabel(missing.accountID))” has no password to rebuild them. Add one in the Accounts tab."
        }
        setupFeedback = SetupFeedback(text: "Rebuilding connection details…", isError: false)
        let configFile = composition.paths.profile(profile.id).rcloneConfig
        if FileManager.default.fileExists(atPath: configFile.path(percentEncoded: false)) {
            guard (try? FileManager.default.removeItem(at: configFile)) != nil else { return "Couldn’t replace the locked config file." }
        }
        do {
            try await composition.credentials.regenerateConfigSecret(for: profile.id)
        } catch {
            return "Couldn’t create the config password in the keychain."
        }
        return await writeConfig(profile, using: writer, writing: profile.routes, removing: []).map(\.message)
    }

    /// A disk that stops on “Couldn’t unlock config” is rebuilt once per launch, then retried.
    private func recoverUnlockFailure(of id: ProfileID) async {
        guard !isSaving, !recoveredConfigs.contains(id), let session = sessions[id] else { return }
        let current = await session.machine.snapshot
        guard !current.isMounted, current.operation == nil,
              current.state == .needsAttention(.configUnlockFailed),
              let writer = composition.makeConfigWriter(for: session.profile) else { return }
        recoveredConfigs.insert(id)
        isSaving = true
        defer { isSaving = false }
        if let failure = await rebuildConfig(session.profile, using: writer) {
            setupFeedback = SetupFeedback(text: "“\(session.profile.displayName)”: \(failure)", isError: true)
            return
        }
        setupFeedback = SetupFeedback(text: "Rebuilt the connection details of “\(session.profile.displayName)”.", isError: false)
        await session.machine.send(.userRequestedRetry)
    }

    private func verify(_ profile: NASProfile, using engine: RcloneNFSMountEngine) async -> [(route: RouteID, result: ProbeResult)] {
        var results: [(route: RouteID, result: ProbeResult)] = []
        for route in profile.routes {
            results.append((route.id, await engine.probe(route.id, profile: profile)))
        }
        return results
    }

    /// The stored Connect or Disconnect choice of a disk, read again at every launch.
    func autoConnect(for id: ProfileID) -> Bool {
        defaults.object(forKey: Self.autoConnectKey(for: id)) as? Bool
            ?? defaults.object(forKey: Self.legacyAutoConnectKey) as? Bool
            ?? true
    }

    private func rememberConnectChoice(_ keepConnected: Bool, for id: ProfileID) {
        defaults.set(keepConnected, forKey: Self.autoConnectKey(for: id))
        updateDisk(id) { $0.keepConnected = keepConnected }
    }

    @discardableResult
    private func replaceSession(with profile: NASProfile) -> ProfileSession {
        if let previous = sessions[profile.id] {
            Task { await previous.machine.stop() }
        }
        snapshotObservations[profile.id]?.cancel()

        let session = composition.makeSession(for: profile, timing: timing)
        sessions[profile.id] = session
        let presentation = DiskPresentation(
            profile: profile,
            snapshot: Snapshot(profile: profile, lastGoodRoute: nil),
            keepConnected: autoConnect(for: profile.id)
        )
        if let index = disks.firstIndex(where: { $0.id == profile.id }) {
            disks[index] = presentation
        } else {
            disks.append(presentation)
            disks.sort { $0.name.localizedLowercase < $1.name.localizedLowercase }
        }

        let id = profile.id
        snapshotObservations[id] = Task { [weak self] in
            for await update in session.machine.snapshots {
                self?.apply(update, to: id)
            }
        }
        return session
    }

    private func apply(_ update: Snapshot, to id: ProfileID) {
        updateDisk(id) { $0.snapshot = update }
        updates.disksChanged()
        if update.state == .needsAttention(.configUnlockFailed), !recoveredConfigs.contains(id) {
            Task { await recoverUnlockFailure(of: id) }
        }
    }

    private func observeSleepAndWake() {
        let events = composition.sleepWake.events
        sleepWakeObservation = Task { [weak self] in
            for await event in events {
                guard let machines = self?.sessions.values.map(\.machine) else { continue }
                for machine in machines {
                    switch event {
                    case .systemWillSleep: await machine.systemWillSleep()
                    case .systemDidWake: await machine.systemDidWake()
                    default: break
                    }
                }
            }
        }
    }

    private func send(_ event: ConnectionEvent, to id: ProfileID) {
        guard let machine = sessions[id]?.machine else { return }
        Task { await machine.send(event) }
    }

    private static func wipe(_ bytes: inout [UInt8]) {
        for index in bytes.indices { bytes[index] = 0 }
        bytes.removeAll()
    }

    static func autoConnectKey(for id: ProfileID) -> String {
        autoConnectKeyPrefix + id.rawValue
    }

    static func verificationSummary(_ results: [(route: RouteID, result: ProbeResult)], routes: [RouteConfig]) -> String {
        results
            .map { entry in
                let mountProtocol = StatusText.mountProtocol(of: entry.route, in: routes)
                return "\(StatusText.routeName(entry.route, in: routes)): \(StatusText.probeResult(entry.result, mountProtocol))"
            }
            .joined(separator: " · ")
    }

    /// The verification summary, led by a note when the disk was saved without connecting.
    static func saveSummary(_ results: [(route: RouteID, result: ProbeResult)], profile: NASProfile, keepConnected: Bool) -> String {
        let summary = verificationSummary(results, routes: profile.routes)
        guard !keepConnected else { return summary }
        let saved = "Saved “\(profile.displayName)” (disconnected)."
        return summary.isEmpty ? saved : "\(saved) \(summary)"
    }

    /// Names the failing step by exit code so a report is diagnosable without exposing any secret.
    static func encryptionMessage(for failure: EncryptionFailure) -> String {
        if failure.timedOut { return "Config encryption timed out (rclone took too long)" }
        switch failure.helperExitCode {
        case ConfigSecretHelper.ExitCode.unavailable.rawValue:
            return "Config encryption failed: LOFT couldn’t read its config password from the keychain (helper exit \(ConfigSecretHelper.ExitCode.unavailable.rawValue))"
        case let code?:
            return "Config encryption failed: password helper exit \(code)"
        case nil:
            return "Config encryption failed (rclone exit \(failure.rcloneExitCode))"
        }
    }

    static func message(for error: ConfigWriterError) -> String {
        switch error {
        case .layout: "Couldn’t create the config folder"
        case .cannotCreateConfigFile: "Couldn’t create the config file"
        case .encryptionFailed(let failure): encryptionMessage(for: failure)
        case .encryptionMarkerMissing: "rclone left the config unencrypted, so it was removed"
        case .configLocked: "Couldn’t unlock config"
        case .controlDaemonUnavailable, .controlDaemonAlreadyRunning: "Couldn’t start the rclone control process"
        case .remoteRejected: "rclone rejected the input"
        }
    }
}
