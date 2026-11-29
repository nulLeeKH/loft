import LOFTCore
import SwiftUI

/// Three tabs: disks and their prioritized routes, the account vault, and timings.
/// It renders purely from `SetupState`, so fixtures can draw every tab without a live system.
/// Each tab sizes the window to its own content, so no tab carries another tab's empty space.
struct SetupWindowView: View {
    static let windowID = "setup"
    typealias Tab = SettingsTab

    let state: SetupState
    let actions: SetupActions
    let request: SettingsRequest?
    @State private var tab: Tab
    /// Held here rather than in the Disks tab, so switching tabs never drops or reverts unsaved edits.
    @State private var editor: DiskEditor

    init(
        state: SetupState,
        actions: SetupActions = .inert,
        initialTab: Tab = .disks,
        initialDisk: ProfileID? = nil,
        request: SettingsRequest? = nil
    ) {
        self.state = state
        self.actions = actions
        self.request = request
        let initial = SettingsRoute(tab: initialTab, disk: initialDisk ?? state.disks.first?.id)
        let route = request?.target.route(from: initial, disks: state.disks.map(\.id)) ?? initial
        _tab = State(initialValue: route.tab)
        _editor = State(initialValue: DiskEditor(selection: route.disk, disks: state.disks))
    }

    var body: some View {
        TabView(selection: $tab) {
            DisksTab(state: state, actions: actions, editor: $editor)
                .tabItem { Label("Disks", systemImage: "externaldrive") }
                .tag(Tab.disks)
            AccountsTab(state: state, actions: actions)
                .tabItem { Label("Accounts", systemImage: "person.crop.circle") }
                .tag(Tab.accounts)
            TimingTab(state: state, actions: actions)
                .tabItem { Label("Timing", systemImage: "timer") }
                .tag(Tab.timing)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if state.environment.hasProblem {
                RcloneMissingBanner(isChecking: state.isCheckingEnvironment) {
                    Task { await actions.recheckEnvironment() }
                }
            }
        }
        .safeAreaInset(edge: .bottom) { FeedbackBar(feedback: state.feedback, isBusy: state.isSaving) }
        .frame(size: Self.contentSize(for: tab, state: state, draftRoutes: editor.draft.routes.map(\.mountProtocol)))
        .onChange(of: tab) { actions.clearFeedback() }
        .onChange(of: request?.id) { route(request) }
        .onChange(of: state.disks.map(\.id)) { editor.disksChanged(state.disks) }
        .onChange(of: editor.draft) { previous, current in actions.draftChanged(previous, current) }
        .onAppear(perform: actions.resetRouteTests)
    }

    private func route(_ request: SettingsRequest?) {
        guard let request else { return }
        let next = request.target.route(from: SettingsRoute(tab: tab, disk: editor.selection), disks: state.disks.map(\.id))
        tab = next.tab
        editor.select(next.disk, in: state.disks)
    }

    /// The window size that fits a tab's content: wide enough for its longest row and only as
    /// tall as its rows, so the Accounts list or a short disk never leaves an empty band below.
    static func contentSize(for tab: Tab, state: SetupState, draftRoutes: [MountProtocol]) -> CGSize {
        let (width, height): (CGFloat, CGFloat) = switch tab {
        case .disks:
            (500, Layout.disksBase + (draftRoutes.isEmpty ? Layout.noRoutes : draftRoutes.map(Layout.routeHeight).reduce(0, +)))
        case .accounts:
            (460, Layout.accountsBase + Layout.perAccount * CGFloat(max(state.accounts.count, 1)))
        case .timing:
            (480, Layout.timingBase)
        }
        let banner = state.environment.hasProblem ? Layout.problemBanner : 0
        let feedback = state.feedback != nil || state.isSaving ? Layout.feedbackBar : 0
        return CGSize(width: width, height: min(height + banner + feedback, Layout.maxHeight))
    }

    enum Layout {
        static let disksBase: CGFloat = 358
        static let noRoutes: CGFloat = 40
        static let accountsBase: CGFloat = 156
        static let perAccount: CGFloat = 46
        static let timingBase: CGFloat = 600
        static let problemBanner: CGFloat = 36
        static let feedbackBar: CGFloat = 44
        static let maxHeight: CGFloat = 760

        /// Each route shows only Address and Account; the WebDAV scheme and FTP security pickers make its Address row taller.
        static func routeHeight(_ mountProtocol: MountProtocol) -> CGFloat {
            switch mountProtocol {
            case .smb: 90
            case .webDAV, .ftp: 94
            }
        }
    }
}

private extension View {
    func frame(size: CGSize) -> some View {
        frame(width: size.width, height: size.height)
    }
}

/// Tracks the live model so the window re-renders on every change.
struct LiveSetupWindow: View {
    let model: LOFTViewModel

    var body: some View {
        SetupWindowView(state: model.setupState, actions: model.setupActions(), request: model.settingsRequest)
            .onAppear {
                model.refreshLoginItemStatus()
                SettingsWindowFocus.bringForward()
            }
            .onChange(of: model.isSaving) { _, isSaving in
                if !isSaving { SettingsWindowFocus.keepForward() }
            }
            .onChange(of: model.routeTests) { SettingsWindowFocus.keepForward() }
    }
}

// MARK: - Disks

private struct DisksTab: View {
    private static let newAccountTag = AccountID(rawValue: "new-account")!

    let state: SetupState
    let actions: SetupActions
    @Binding var editor: DiskEditor
    @State private var accountRequest: AccountRequest?
    @State private var isConfirmingRemoval = false

    private var draft: DiskDraft {
        get { editor.draft }
        nonmutating set { editor.draft = newValue }
    }

    private var selection: ProfileID? { editor.selection }

    private var selectionBinding: Binding<ProfileID?> {
        Binding(get: { editor.selection }, set: { editor.select($0, in: state.disks) })
    }

    private var selectedDisk: DiskPresentation? {
        selection.flatMap { id in state.disks.first { $0.id == id } }
    }

    private var canRemove: Bool { selectedDisk?.isIdle ?? false }

    var body: some View {
        Form {
            diskPicker
            Section("General") {
                TextField("Volume Name", text: $editor.draft.volumeName, prompt: Text("NAS"))
                TextField("Folder", text: $editor.draft.folder, prompt: Text("Optional — all folders"))
            }
            routesSection
        }
        .formStyle(.grouped)
        .disableAutocorrection(true)
        .disabled(state.isSaving)
        .sheet(item: $accountRequest) { request in
            AccountEditorSheet(draft: AccountDraft(), hasStoredPassword: false, feedback: state.feedback) { account, password in
                guard let id = await actions.saveAccount(account, password) else { return false }
                if let index = draft.routes.firstIndex(where: { $0.id == request.route }) {
                    draft.routes[index].accountID = id
                }
                return true
            }
        }
        .confirmationDialog("Remove “\(selectedDisk?.name ?? "")” from the list?", isPresented: $isConfirmingRemoval) {
            Button("Remove from List", role: .destructive) {
                guard let id = selection else { return }
                Task { _ = await actions.removeDisk(id) }
            }
        } message: {
            Text("Files on the NAS and the cache on this Mac are kept.")
        }
    }

    private var diskPicker: some View {
        Section {
            HStack(spacing: 10) {
                Picker("Disk", selection: selectionBinding) {
                    ForEach(state.disks) { disk in
                        Text(disk.name).tag(Optional(disk.id))
                    }
                    Divider()
                    Text("New Disk").tag(ProfileID?.none)
                }
                Button("Add Disk", systemImage: "plus") { editor.select(nil, in: state.disks) }
                    .disabled(selection == nil)
                    .help("Add Disk")
                Button("Remove Disk", systemImage: "minus", role: .destructive) { isConfirmingRemoval = true }
                    .disabled(!canRemove)
                    .help(selectedDisk == nil || canRemove ? "Remove Disk" : "Safely disconnect before removing")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            statusRow
        }
    }

    private var statusRow: some View {
        LabeledContent("Status") {
            HStack(spacing: 10) {
                Text(selectedDisk?.headline ?? "Not saved yet")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let disk = selectedDisk {
                    Button(disk.primaryAction.title) { actions.performPrimaryAction(disk.id) }
                        .controlSize(.small)
                        .fixedSize()
                }
            }
        }
    }

    private var routesSection: some View {
        Section {
            if draft.routes.isEmpty {
                Text("Add an SMB or WebDAV route.")
                    .foregroundStyle(.secondary)
            }
            ForEach($editor.draft.routes) { $route in
                RouteEditor(
                    route: $route,
                    onAddressPasted: { draft.absorbPastedAddress(in: route.id) },
                    position: (draft.routes.firstIndex(of: route) ?? 0) + 1,
                    accounts: state.accounts,
                    accountLabel: state.accountLabel,
                    newAccountTag: Self.newAccountTag,
                    canMoveUp: draft.canMoveRoute(route.id, by: -1),
                    canMoveDown: draft.canMoveRoute(route.id, by: 1),
                    onMove: { draft.moveRoute(route.id, by: $0) },
                    onRemove: { draft.removeRoute(route.id) },
                    onRequestNewAccount: { accountRequest = AccountRequest(route: route.id) },
                    testStatus: state.routeTests.status(of: route.id),
                    onTest: { test(route.id) }
                )
            }
        } header: {
            Text("Routes — Tried Top to Bottom")
        } footer: {
            HStack(alignment: .firstTextBaseline) {
                Menu("Add Route") {
                    Button("SMB") { draft.addRoute(.smb, accountID: state.accounts.first?.id) }
                    Button("WebDAV") { draft.addRoute(.webDAV, accountID: state.accounts.first?.id) }
                    Button("FTP") { draft.addRoute(.ftp, accountID: state.accounts.first?.id) }
                }
                .fixedSize()
                Spacer()
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.isSaving)
                    .help(selectedDisk?.isIdle == false ? "Safely disconnects, saves and reconnects" : "")
            }
            .padding(.top, 4)
        }
    }

    /// Adopts the profile the save hands back. Reading `state` here would see the list as it was when
    /// Save was pressed, and a route deleted in this save would come back into the draft.
    private func save() {
        let submitted = draft
        let editor = $editor
        Task {
            if let saved = await actions.saveDisk(submitted) {
                editor.wrappedValue.didSave(saved)
            }
        }
    }

    /// Tests the draft as it is now, including unsaved edits.
    private func test(_ route: RouteID) {
        let submitted = draft
        Task { await actions.testRoute(route, submitted) }
    }

    private struct AccountRequest: Identifiable {
        let route: RouteID
        var id: RouteID { route }
    }
}

private struct RouteEditor: View {
    @Binding var route: RouteDraft
    let onAddressPasted: () -> Void
    let position: Int
    let accounts: [StoredAccount]
    let accountLabel: (AccountID) -> String
    let newAccountTag: AccountID
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onMove: (Int) -> Void
    let onRemove: () -> Void
    let onRequestNewAccount: () -> Void
    let testStatus: RouteTestStatus?
    let onTest: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("\(position). \(route.mountProtocol.displayName)")
                    .font(.headline)
                    .fixedSize()
                Spacer(minLength: 8)
                if let testStatus {
                    RouteTestBadge(status: testStatus)
                }
                Button("Test", action: onTest)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(testStatus?.isTesting == true)
                    .help("Try this route without saving or touching the connected disk")
                Button("Move Up", systemImage: "chevron.up") { onMove(-1) }
                    .disabled(!canMoveUp)
                Button("Move Down", systemImage: "chevron.down") { onMove(1) }
                    .disabled(!canMoveDown)
                Button("Remove Route", systemImage: "trash", role: .destructive, action: onRemove)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)

            addressRow
                .onChange(of: route.address) { previous, current in
                    if current.count - previous.count > 1 { onAddressPasted() }
                }
                .onSubmit(onAddressPasted)
            Picker("Account", selection: accountSelection) {
                Text("Choose…").tag(AccountID?.none)
                ForEach(accounts) { account in
                    Text("\(account.label) (\(account.username))").tag(Optional(account.id))
                }
                if let current = route.accountID, !accounts.contains(where: { $0.id == current }) {
                    Text(accountLabel(current)).tag(Optional(current))
                }
                Divider()
                Text("Add Account…").tag(Optional(newAccountTag))
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var addressRow: some View {
        switch route.mountProtocol {
        case .smb:
            TextField("Address", text: $route.address, prompt: Text("nas.local"))
        case .webDAV:
            LabeledContent("Address") {
                HStack(spacing: 6) {
                    Picker("Scheme", selection: $route.scheme) {
                        ForEach(WebScheme.allCases, id: \.self) { scheme in
                            Text(scheme.displayName).tag(scheme)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    TextField("Address", text: $route.address, prompt: Text("nas.example.com:5006"))
                        .labelsHidden()
                }
            }
        case .ftp:
            LabeledContent("Address") {
                HStack(spacing: 6) {
                    Picker("Security", selection: $route.ftpSecurity) {
                        ForEach(FTPSecurity.allCases, id: \.self) { security in
                            Text(security.displayName).tag(security)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    TextField("Address", text: $route.address, prompt: Text("nas.example.com"))
                        .labelsHidden()
                }
            }
        }
    }

    private var accountSelection: Binding<AccountID?> {
        Binding(
            get: { route.accountID },
            set: { selected in
                if selected == newAccountTag {
                    onRequestNewAccount()
                } else {
                    route.accountID = selected
                }
            }
        )
    }
}

private struct RouteTestBadge: View {
    let status: RouteTestStatus

    var body: some View {
        Text(status.label)
            .font(.callout)
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(status.label)
    }

    private var color: AnyShapeStyle {
        switch status {
        case .testing: AnyShapeStyle(.secondary)
        case .ok: AnyShapeStyle(.green)
        case .failed: AnyShapeStyle(.red)
        }
    }
}

// MARK: - Accounts

private struct AccountsTab: View {
    let state: SetupState
    let actions: SetupActions
    @State private var editing: EditingAccount?

    var body: some View {
        Form {
            Section {
                if state.accounts.isEmpty {
                    Text("No accounts yet. One account can serve every disk and route.")
                        .foregroundStyle(.secondary)
                }
                ForEach(state.accounts) { account in
                    accountRow(account)
                }
            } header: {
                Text("Saved Accounts")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Button("Add Account", systemImage: "plus") { editing = EditingAccount(draft: AccountDraft()) }
                        Spacer()
                    }
                    .buttonStyle(.borderless)
                    Text(StatusText.keychainTip)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(state.isSaving)
        .sheet(item: $editing) { item in
            AccountEditorSheet(
                draft: item.draft,
                hasStoredPassword: item.draft.existingID.map(state.accountsWithPassword.contains) ?? false,
                feedback: state.feedback
            ) { draft, password in
                await actions.saveAccount(draft, password) != nil
            }
        }
    }

    private func accountRow(_ account: StoredAccount) -> some View {
        let users = state.disks(using: account.id).map(\.name)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(account.label)
                Text(users.isEmpty ? account.username : "\(account.username) · \(users.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !state.accountsWithPassword.contains(account.id) {
                Label("No Password", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.caption)
            }
            Button("Edit", systemImage: "pencil") { editing = EditingAccount(draft: AccountDraft(account)) }
            Button("Delete", systemImage: "trash", role: .destructive) {
                Task { await actions.removeAccount(account.id) }
            }
            .disabled(!users.isEmpty)
            .help(users.isEmpty ? "" : "Accounts in use can’t be deleted")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }

    private struct EditingAccount: Identifiable {
        let id = UUID()
        let draft: AccountDraft
    }
}

/// Focuses the first field worth typing in, and shows a failed save inside the sheet, where it is
/// seen, rather than only in the window behind it.
struct AccountEditorSheet: View {
    enum Field: Hashable {
        case label, username, password
    }

    @Environment(\.dismiss) private var dismiss
    @State private var draft: AccountDraft
    @State private var password = ""
    @State private var isSaving = false
    @State private var hasFailedSave = false
    @FocusState private var focusedField: Field?
    let hasStoredPassword: Bool
    let feedback: SetupFeedback?
    let onSave: @MainActor (AccountDraft, [UInt8]) async -> Bool

    init(
        draft: AccountDraft,
        hasStoredPassword: Bool,
        feedback: SetupFeedback? = nil,
        onSave: @escaping @MainActor (AccountDraft, [UInt8]) async -> Bool
    ) {
        _draft = State(initialValue: draft)
        self.hasStoredPassword = hasStoredPassword
        self.feedback = feedback
        self.onSave = onSave
    }

    static func initialFocus(isNew: Bool, username: String) -> Field {
        guard isNew else { return .password }
        return username.isEmpty ? .username : .password
    }

    static func inlineError(_ feedback: SetupFeedback?, afterFailedSave hasFailedSave: Bool) -> String? {
        guard hasFailedSave, let feedback, feedback.isError else { return nil }
        return feedback.text
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Form {
                Section(draft.isNew ? "New Account" : "Edit Account") {
                    TextField("Label", text: $draft.label, prompt: Text("Defaults to username"))
                        .focused($focusedField, equals: .label)
                    TextField("Username", text: $draft.username)
                        .focused($focusedField, equals: .username)
                    SecureField("Password", text: $password, prompt: Text(hasStoredPassword ? "Leave blank to keep" : ""))
                        .focused($focusedField, equals: .password)
                }
            }
            .formStyle(.grouped)
            .disableAutocorrection(true)
            if let error = Self.inlineError(feedback, afterFailedSave: hasFailedSave) {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .accessibilityAddTraits(.isStaticText)
            }
            HStack {
                if isSaving { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSaving)
            }
            .padding()
        }
        .frame(width: 380)
        .onAppear { focusedField = Self.initialFocus(isNew: draft.isNew, username: draft.username) }
        .onDisappear { SettingsWindowFocus.keepForward() }
    }

    private func save() {
        let bytes = Array(password.utf8)
        password = ""
        isSaving = true
        hasFailedSave = false
        Task {
            let saved = await onSave(draft, bytes)
            isSaving = false
            SettingsWindowFocus.keepForward()
            if saved {
                dismiss()
            } else {
                hasFailedSave = true
                focusedField = draft.username.isEmpty ? .username : .password
            }
        }
    }
}

// MARK: - Timing

private struct TimingTab: View {
    let state: SetupState
    let actions: SetupActions
    @State private var timing: TimingPolicy

    init(state: SetupState, actions: SetupActions) {
        self.state = state
        self.actions = actions
        _timing = State(initialValue: state.timing)
    }

    var body: some View {
        Form {
            Section {
                SecondsStepper(title: "Initial retry delay", value: $timing.retryInitialDelaySeconds, range: TimingPolicy.retryInitialDelayRange)
                SecondsStepper(title: "Max retry delay", value: $timing.retryMaxDelaySeconds, range: TimingPolicy.retryMaxDelayRange, step: 10)
                SecondsStepper(title: "Max retries", value: $timing.maxRetryAttempts, range: TimingPolicy.maxRetryAttemptsRange, unit: "")
            } header: {
                Text("Retry")
            }
            Section {
                SecondsStepper(title: "After network change", value: $timing.networkDebounceSeconds, range: TimingPolicy.networkDebounceRange)
                SecondsStepper(title: "After wake", value: $timing.wakeDebounceSeconds, range: TimingPolicy.wakeDebounceRange)
            } header: {
                Text("Settle Delay")
            } footer: {
                HStack {
                    Button("Reset Defaults") { timing = .standard }
                        .disabled(timing == .standard)
                    Spacer()
                    Button("Apply") { actions.saveTiming(timing) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(timing == state.timing)
                }
                .padding(.top, 2)
            }
            UpdatesSection(updates: state.updates, actions: actions)
            Section {
            } footer: {
                Text(AppInfo.footer)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
        .onChange(of: state.timing) { timing = state.timing }
    }
}

/// The update mode, one status line, and only the buttons that fit the current stage.
private struct UpdatesSection: View {
    let updates: UpdatePresentation
    let actions: SetupActions

    var body: some View {
        Section {
            Picker("Automatic updates", selection: modeBinding) {
                ForEach(UpdateMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .disabled(updates.locksModePicker)
            .help(updates.mode.explanation)
            HStack(spacing: 8) {
                if updates.isInProgress { ProgressView().controlSize(.small) }
                Text(updates.status)
                    .foregroundStyle(updates.isError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(updates.status)
                Spacer(minLength: 0)
            }
            if let hint = updates.installLocationHint {
                Label(hint, systemImage: "folder.badge.questionmark")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Updates")
        } footer: {
            HStack {
                Spacer()
                ForEach(updates.actions) { action in
                    Button(action.title) { actions.performUpdateAction(action) }
                        .disabled(!action.isEnabled)
                }
            }
            .padding(.top, 2)
        }
    }

    private var modeBinding: Binding<UpdateMode> {
        Binding(get: { updates.mode }, set: { mode in Task { await actions.setUpdateMode(mode) } })
    }
}

private struct SecondsStepper: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step = 1
    var unit = " s"

    var body: some View {
        Stepper(value: $value, in: range, step: step) {
            LabeledContent(title, value: "\(value)\(unit)")
        }
    }
}

/// Shown above every tab only when the bundled rclone is missing; a healthy install shows nothing.
private struct RcloneMissingBanner: View {
    let isChecking: Bool
    let recheck: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Label("Bundled rclone not found. Reinstall LOFT.app.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .lineLimit(1)
            Spacer()
            if isChecking { ProgressView().controlSize(.small) }
            Button("Check Again", action: recheck)
                .buttonStyle(.link)
                .disabled(isChecking)
        }
        .font(.callout)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

private struct FeedbackBar: View {
    let feedback: SetupFeedback?
    let isBusy: Bool

    var body: some View {
        if feedback != nil || isBusy {
            HStack(alignment: .firstTextBaseline) {
                if isBusy { ProgressView().controlSize(.small) }
                if let feedback {
                    Text(feedback.text)
                        .font(.callout)
                        .foregroundStyle(feedback.isError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }
}

struct SetupWindowView_Previews: PreviewProvider {
    static var previews: some View {
        ForEach(SetupWindowView.Tab.allCases, id: \.self) { tab in
            SetupWindowView(state: PreviewFixtures.setup, initialTab: tab)
                .previewDisplayName("\(tab)")
        }
    }
}
