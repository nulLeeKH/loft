import Foundation
import LOFTCore
import SwiftUI
import Testing
@testable import LOFT

struct MenuBarIconTests {
    @Test(arguments: [
        (ConnectionState.disconnected, MenuBarIcon.disconnected),
        (.connecting, .connecting),
        (.connected(.smb), .localSMB),
        (.connected(.webDAV), .offsiteWebDAV),
        (.uploading, .uploading),
        (.needsAttention(.rcloneMissing), .needsAttention),
    ])
    func mapsEveryStateToItsGlyph(state: ConnectionState, expected: MenuBarIcon) {
        #expect(MenuBarIcon(state) == expected)
    }

    @Test func everyGlyphShipsThreeScalesInTheSwiftPMResources() throws {
        let folder = try #require(Self.packagedIconFolder())
        for icon in MenuBarIcon.allCases {
            for name in icon.fileNames() {
                #expect(FileManager.default.fileExists(atPath: folder.appending(path: name).path(percentEncoded: false)), "\(name)")
            }
        }
    }

    @Test func loadsATemplateImageWithAllScales() throws {
        let folder = try #require(Self.packagedIconFolder())
        let image = try #require(MenuBarIcon.localSMB.loadTemplate(from: [folder]))
        #expect(image.isTemplate)
        #expect(image.size == MenuBarIcon.pointSize)
        #expect(image.representations.count == 3)
    }

    @Test func missingResourcesYieldNoTemplate() {
        let nowhere = URL(filePath: NSTemporaryDirectory()).appending(path: "loft-no-icons-\(UUID().uuidString)")
        #expect(MenuBarIcon.uploading.loadTemplate(from: [nowhere]) == nil)
    }

    @Test func fallsBackToASymbolWhenResourcesAreMissing() {
        let nowhere = URL(filePath: NSTemporaryDirectory()).appending(path: "loft-no-icons-\(UUID().uuidString)")
        let image = MenuBarIcon.needsAttention.image(searching: [nowhere])
        #expect(image.isTemplate)
    }

    @Test func appBundleLooksInContentsResourcesIcons() throws {
        let app = URL(filePath: NSTemporaryDirectory()).appending(path: "loft-\(UUID().uuidString)/LOFT.app")
        let resources = app.appending(path: "Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let bundle = try #require(Bundle(url: app))

        let folders = MenuBarIcon.resourceFolders(main: bundle).map { $0.standardizedFileURL.path(percentEncoded: false) }
        #expect(folders.first?.hasSuffix("LOFT.app/Contents/Resources/icons/") == true)
    }

    @Test func packagedIconsMatchTheDesignAssets() throws {
        let packaged = try #require(Self.packagedIconFolder())
        let assets = Self.packageRoot.appending(path: "assets/icons")
        for name in MenuBarIcon.allCases.flatMap({ $0.fileNames() }) {
            let packagedData = try Data(contentsOf: packaged.appending(path: name))
            let assetData = try Data(contentsOf: assets.appending(path: name))
            #expect(packagedData == assetData, "\(name) differs from assets/icons")
        }
    }

    static let packageRoot = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static func packagedIconFolder() -> URL? {
        let folder = packageRoot.appending(path: "Sources/LOFT/Resources/icons", directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) ? folder : nil
    }
}

struct MenuSummaryTests {
    @Test(arguments: [
        ([ConnectionState](), MenuBarIcon.disconnected),
        ([.disconnected, .connected(.smb)], .localSMB),
        ([.connected(.smb), .connected(.webDAV)], .offsiteWebDAV),
        ([.connected(.smb), .connecting, .disconnected], .connecting),
        ([.connecting, .uploading, .connected(.webDAV)], .uploading),
        ([.uploading, .needsAttention(.rcloneMissing), .disconnected], .needsAttention),
    ])
    func theMostUrgentDiskDecidesTheGlyph(states: [ConnectionState], expected: MenuBarIcon) {
        #expect(MenuBarIcon.summarizing(states) == expected)
    }

    @Test func urgencyFollowsTheDocumentedOrder() {
        let ordered: [MenuBarIcon] = [.needsAttention, .uploading, .connecting, .offsiteWebDAV, .localSMB, .disconnected]
        #expect(ordered.map(\.urgency) == ordered.map(\.urgency).sorted(by: >))
    }

    @Test func menuStateSummarisesEveryDisk() {
        #expect(PreviewFixtures.singleDiskMenu.icon == .localSMB)
        #expect(PreviewFixtures.multiDiskMenu.icon == .uploading)
        #expect(PreviewFixtures.emptyMenu.icon == .disconnected)
        #expect(PreviewFixtures.emptyMenu.headline == "Setup Needed")
        #expect(PreviewFixtures.singleDiskMenu.headline == "Connected via SMB")
        #expect(PreviewFixtures.multiDiskMenu.headline == "2 disks · 1 connected")
    }

    @Test func attentionNamesTheAffectedDisks() {
        var archive = PreviewFixtures.archiveOffline
        archive.snapshot.state = .needsAttention(.retriesExhausted(lastFailure: .timedOut))
        let state = MenuState(disks: [archive, PreviewFixtures.homeConnected], setupNeedsAttention: false)
        #expect(state.headline == "Needs attention: Archive")
        #expect(state.icon == .needsAttention)
    }

    @Test func modesOfferAutomaticAndEveryRouteOnlyWhenThereIsAChoice() {
        let home = PreviewFixtures.homeConnected
        #expect(home.availableModes == [.automatic, .pinned(PreviewFixtures.homeSMB.id), .pinned(PreviewFixtures.homeWebDAV.id)])
        #expect(home.modeTitle(.pinned(PreviewFixtures.homeWebDAV.id)) == "WebDAV only")
        #expect(PreviewFixtures.archiveOffline.availableModes.isEmpty)
    }
}

struct FTPPresentationTests {
    static let ftpRoute = RouteConfig(
        id: RouteID(rawValue: "ftp-0a1b2c")!,
        endpoint: .ftp(FTPEndpoint(host: "ftp.example.com", security: .implicitTLS)),
        accountID: PreviewFixtures.owner.id
    )

    @Test func securityModesReadAsTheyDoInTheForm() {
        #expect(FTPSecurity.allCases.map(\.displayName) == ["FTPS (Explicit TLS)", "FTPS (Implicit TLS)", "FTP (Plain)"])
        #expect(MountProtocol.ftp.displayName == "FTP")
    }

    @Test func connectedFTPReadsLikeAnyOtherRoute() {
        let second = RouteConfig(id: RouteID(rawValue: "ftp-2")!, endpoint: .ftp(FTPEndpoint(host: "b.example")), accountID: PreviewFixtures.owner.id)
        let routes = [PreviewFixtures.homeSMB, Self.ftpRoute, second]
        let snapshot = Snapshot(state: .connected(.ftp), configuredRoutes: routes.map(\.route), activeRoute: second.id)
        #expect(StatusText.headline(for: snapshot, routes: routes) == "Connected via FTP 2")
        #expect(StatusText.headline(for: Snapshot(state: .connected(.ftp)), routes: []) == "Connected via FTP")
        #expect(StatusText.routeName(Self.ftpRoute.id, in: routes) == "FTP 1")
    }

    @Test func ftpProblemsNameFTPRemedies() {
        let routes = [Self.ftpRoute]
        #expect(StatusText.summary(of: .endpointRejected(Self.ftpRoute.id, .tlsNotSpoken), routes: routes) == "FTP: No TLS on this port, try another FTP mode")
        #expect(StatusText.summary(of: .authenticationRejected(Self.ftpRoute.id), routes: routes) == "FTP: Authentication rejected")
        #expect(StatusText.probeResult(.rejected(.endpoint(.tlsNotSpoken)), .webDAV) == "No HTTPS on this port, try HTTP")
        #expect(StatusText.routeTest(.rejected(.endpoint(.tlsNotSpoken)), .ftp) == .failed("No TLS on this port, try another FTP mode"))
    }

    @Test func connectedFTPShowsTheRemoteGlyph() {
        #expect(MenuBarIcon(.connected(.ftp)) == .offsiteWebDAV)
        #expect(MenuBarIcon.summarizing([.connected(.smb), .connected(.ftp)]) == .offsiteWebDAV)
    }

    @Test func draftBuildsAnFTPRouteFromHostAndMode() throws {
        var draft = DiskDraft()
        draft.volumeName = "Archive"
        draft.addRoute(.ftp, accountID: PreviewFixtures.owner.id)
        #expect(draft.routes[0].id.rawValue.hasPrefix("ftp-"))
        #expect(draft.routes[0].ftpSecurity == .explicitTLS)
        draft.routes[0].ftpSecurity = .plain
        draft.routes[0].address = " ftp.example.com:2121 "
        let profile = try draft.makeProfile(otherDisks: [], knownAccounts: [PreviewFixtures.owner.id])
        #expect(profile.routes[0].endpoint == .ftp(FTPEndpoint(host: "ftp.example.com", port: 2121, security: .plain)))
        #expect(profile.routes[0].accountID == PreviewFixtures.owner.id)
    }

    @Test func pastedFTPSAddressSetsModeAndFolder() throws {
        var draft = DiskDraft()
        draft.addRoute(.ftp, accountID: PreviewFixtures.owner.id)
        draft.routes[0].address = "ftps://ftp.example.com/backups/"
        draft.absorbPastedAddress(in: draft.routes[0].id)
        #expect(draft.routes[0].address == "ftp.example.com")
        #expect(draft.routes[0].ftpSecurity == .implicitTLS)
        #expect(draft.folder == "backups")
    }

    @Test func savedFTPRouteReopensWithItsMode() {
        let route = RouteDraft(Self.ftpRoute)
        #expect(route.mountProtocol == .ftp)
        #expect(route.ftpSecurity == .implicitTLS)
        #expect(route.address == "ftp.example.com")
    }

    @Test func anFTPRouteWithoutAHostIsRejected() {
        var draft = DiskDraft()
        draft.addRoute(.ftp, accountID: PreviewFixtures.owner.id)
        #expect(throws: DiskDraftError.ftpHostMissing(position: 1)) {
            try draft.makeProfile(otherDisks: [], knownAccounts: [PreviewFixtures.owner.id])
        }
        #expect(DiskDraftError.ftpHostMissing(position: 1).message == "Route 1: enter an FTP address such as nas.example.com.")
    }

    @Test func ftpRoutesSizeLikeWebDAVRoutes() {
        #expect(SetupWindowView.Layout.routeHeight(.ftp) == SetupWindowView.Layout.routeHeight(.webDAV))
    }
}

struct UpdateFailurePresentationTests {
    @Test func missingMetadataIsNotCalledUnreachable() {
        let missing = UpdatePresentation(stage: .failed(.noReleaseMetadata), mode: .notifyOnly, currentVersion: "0.1.0")
        #expect(missing.status == "No update metadata found for the latest release.")
        #expect(!missing.status.contains("reach"))
        #expect(!missing.isError)

        let offline = UpdatePresentation(stage: .failed(.networkUnavailable), mode: .notifyOnly, currentVersion: "0.1.0")
        #expect(offline.status == "Couldn’t reach GitHub. Try again later.")
        #expect(offline.isError)

        let server = UpdatePresentation(stage: .failed(.serverError(status: 503)), mode: .notifyOnly, currentVersion: "0.1.0")
        #expect(server.status == "GitHub answered with an error (HTTP 503). Try again later.")
        #expect(server.isError)
    }
}

struct GeneralTabTests {
    static func source(_ file: String) throws -> String {
        try String(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources/LOFT/\(file)"), encoding: .utf8)
    }

    @Test func generalNoLongerOffersAPeriodicPriorityCheck() throws {
        let source = try Self.source("SetupWindowView.swift")
        #expect(!source.contains("Check higher priority"))
        #expect(!source.contains("Priority Return"))
        #expect(source.contains("Button(\"FTP\")"))
    }

    @Test func theThirdTabIsGeneralAndHoldsLaunchAtLogin() throws {
        let source = try Self.source("SetupWindowView.swift")
        #expect(SettingsTab.allCases == [.disks, .accounts, .general])
        #expect(source.contains("Label(\"General\", systemImage: \"gearshape\")"))
        #expect(!source.contains("Label(\"Timing\""))
        #expect(source.contains("Toggle(\"Launch at Login\""))
    }

    @Test func theMenuBarNoLongerOffersLaunchAtLogin() throws {
        let source = try Self.source("LOFTMenuContent.swift")
        #expect(!source.contains("Launch at Login"))
        #expect(source.contains("Quit LOFT"))
    }

    @MainActor
    @Test func launchAtLoginIsPartOfTheGeneralTab() {
        #expect(!PreviewFixtures.setup.isLaunchAtLoginEnabled)
        var enabled = PreviewFixtures.setup
        enabled.isLaunchAtLoginEnabled = true
        var recorded: [Bool] = []
        var actions = SetupActions.inert
        actions.setLaunchAtLogin = { recorded.append($0) }
        let general = SetupWindowView(state: enabled, actions: actions, initialTab: .general)
        #expect(ImageRenderer(content: general).nsImage != nil)
        actions.setLaunchAtLogin(false)
        #expect(recorded == [false])
    }
}

struct StatusTextTests {
    static let routes = PreviewFixtures.home.routes

    @Test(arguments: [
        (ConnectionState.disconnected, "Offline"),
        (.connecting, "Connecting…"),
        (.connected(.smb), "Connected via SMB"),
        (.connected(.webDAV), "Connected via WebDAV"),
        (.uploading, "Uploading…"),
        (.needsAttention(.rcloneMissing), "Needs attention: rclone missing"),
    ])
    func headlineIsOneShortLine(state: ConnectionState, expected: String) {
        #expect(StatusText.headline(for: Snapshot(state: state), routes: Self.routes) == expected)
    }

    @Test func headlineNamesTheActiveRoute() {
        let snapshot = Snapshot(state: .connected(.webDAV), configuredRoutes: PreviewFixtures.home.configuredRoutes, activeRoute: PreviewFixtures.homeWebDAV.id)
        #expect(StatusText.headline(for: snapshot, routes: Self.routes) == "Connected via WebDAV")
    }

    @Test func reasonsNeverCarryHostsOrAccounts() {
        let summary = StatusText.summary(of: .authenticationRejected(PreviewFixtures.homeWebDAV.id), routes: Self.routes)
        #expect(summary == "WebDAV: Authentication rejected (401)")
        #expect(!summary.contains("example"))
        #expect(StatusText.summary(of: .authenticationRejected(.webDAV)) == "WebDAV: Authentication rejected (401)")
        #expect(StatusText.summary(of: .authenticationRejected(.smb)) == "SMB: Authentication rejected")
    }

    @Test func routesOfTheSameProtocolAreNumbered() {
        let second = RouteConfig(id: RouteID(rawValue: "smb-2")!, endpoint: .smb(SMBEndpoint(host: "vpn.example", shareRoot: "home")), accountID: PreviewFixtures.owner.id)
        let routes = [PreviewFixtures.homeSMB, PreviewFixtures.homeWebDAV, second]
        #expect(StatusText.routeName(PreviewFixtures.homeSMB.id, in: routes) == "SMB 1")
        #expect(StatusText.routeName(second.id, in: routes) == "SMB 2")
        #expect(StatusText.routeName(PreviewFixtures.homeWebDAV.id, in: routes) == "WebDAV")
        #expect(StatusText.routeName(RouteID(rawValue: "gone")!, in: routes) == "Legacy route")
    }
}

struct PrimaryActionTests {
    @Test func disconnectedOffersConnect() {
        #expect(PrimaryAction(Snapshot()) == .connect)
    }

    @Test func connectingOrMountedOffersSafeDisconnect() {
        #expect(PrimaryAction(Snapshot(state: .connecting, intent: .stayConnected)) == .disconnect)
        #expect(PrimaryAction(Snapshot(state: .connected(.smb), intent: .stayConnected, activeRoute: .smb)) == .disconnect)
    }

    @Test func attentionOffersRetry() {
        #expect(PrimaryAction(Snapshot(state: .needsAttention(.retriesExhausted(lastFailure: .timedOut)))) == .retry)
    }
}

private extension DiskDraft {
    func adding(_ protocols: [MountProtocol]) -> DiskDraft {
        var draft = self
        for mountProtocol in protocols { draft.addRoute(mountProtocol) }
        return draft
    }
}

struct DiskDraftTests {
    static let owner = PreviewFixtures.owner.id
    static let known: Set<AccountID> = [owner]

    static func draft(_ protocols: [MountProtocol]) -> DiskDraft {
        var draft = DiskDraft()
        draft.volumeName = "Home NAS"
        draft.folder = "/home/ "
        for mountProtocol in protocols {
            draft.addRoute(mountProtocol, accountID: owner)
        }
        for index in draft.routes.indices {
            switch draft.routes[index].mountProtocol {
            case .smb:
                draft.routes[index].address = " nas.local "
            case .webDAV:
                draft.routes[index].address = "nas.example"
            case .ftp:
                draft.routes[index].address = "ftp.example"
            }
        }
        return draft
    }

    @Test func webDAVOnlyDiskIsValid() throws {
        let profile = try Self.draft([.webDAV]).makeProfile(otherDisks: [], knownAccounts: Self.known)
        #expect(profile.routes.map(\.mountProtocol) == [.webDAV])
        #expect(profile.id.rawValue == "home-nas")
        #expect(profile.folder == "home")
    }

    @Test(arguments: [[MountProtocol.smb, .webDAV], [.webDAV, .smb], [.smb], [.webDAV, .webDAV, .smb]])
    func routeOrderIsTheUsersPriority(order: [MountProtocol]) throws {
        let profile = try Self.draft(order).makeProfile(otherDisks: [], knownAccounts: Self.known)
        #expect(profile.routes.map(\.mountProtocol) == order)
        #expect(Set(profile.routes.map(\.id)).count == order.count)
    }

    @Test func movingRoutesChangesPriority() throws {
        var draft = Self.draft([.smb, .webDAV])
        let webDAV = draft.routes[1].id
        #expect(!draft.canMoveRoute(webDAV, by: 1))
        draft.moveRoute(webDAV, by: -1)
        #expect(draft.routes.first?.id == webDAV)
        #expect(!draft.canMoveRoute(webDAV, by: -1))
        let profile = try draft.makeProfile(otherDisks: [], knownAccounts: Self.known)
        #expect(profile.routes.map(\.mountProtocol) == [.webDAV, .smb])
    }

    @Test func removingAPinnedRouteFallsBackToAutomatic() {
        var draft = Self.draft([.smb, .webDAV])
        let pinned = draft.routes[1].id
        draft.mode = .pinned(pinned)
        draft.removeRoute(pinned)
        #expect(draft.mode == .automatic)
    }

    @Test func newRoutesNeverReuseLegacyCacheIdentifiers() {
        let draft = Self.draft([.smb, .webDAV])
        #expect(!draft.routes.map(\.id).contains(.smb))
        #expect(!draft.routes.map(\.id).contains(.webDAV))
    }

    @Test func oneAccountCanServeEveryRoute() throws {
        let profile = try Self.draft([.smb, .webDAV]).makeProfile(otherDisks: [], knownAccounts: Self.known)
        #expect(Set(profile.routes.map(\.accountID)) == [Self.owner])
        #expect(profile.uses(Self.owner))
    }

    @Test func everyRouteNeedsAKnownAccount() {
        var draft = Self.draft([.smb, .webDAV])
        draft.routes[1].accountID = nil
        #expect(throws: DiskDraftError.accountMissing(position: 2)) {
            try draft.makeProfile(otherDisks: [], knownAccounts: Self.known)
        }
        draft.routes[1].accountID = AccountID(rawValue: "account-deleted")!
        #expect(throws: DiskDraftError.accountMissing(position: 2)) {
            try draft.makeProfile(otherDisks: [], knownAccounts: Self.known)
        }
    }

    @Test func aDiskNeedsAtLeastOneRoute() {
        #expect(throws: DiskDraftError.noRoutes) {
            try Self.draft([]).makeProfile(otherDisks: [], knownAccounts: Self.known)
        }
    }

    static func endpoint(_ draft: DiskDraft, at index: Int = 0) throws -> RouteEndpoint {
        try draft.makeProfile(otherDisks: [], knownAccounts: Self.known).routes[index].endpoint
    }

    @Test func newRoutesDefaultToHTTPSAndAWholeServer() throws {
        let fresh = Self.draft([]).adding([.smb, .webDAV])
        #expect(fresh.routes.allSatisfy { $0.address.isEmpty })
        #expect(fresh.routes[1].scheme == .https)
        #expect(DiskDraft().folder.isEmpty)
        var draft = Self.draft([.smb, .webDAV])
        draft.folder = ""
        #expect(try draft.makeProfile(otherDisks: [], knownAccounts: Self.known).folder.isEmpty)
    }

    @Test func webDAVNeedsAnAddress() {
        var draft = Self.draft([.smb, .webDAV])
        draft.routes[1].address = " "
        #expect(throws: DiskDraftError.webDAVAddressInvalid(position: 2)) {
            try draft.makeProfile(otherDisks: [], knownAccounts: Self.known)
        }
    }

    @Test func routesKeepOnlyTheHostAndTheDiskKeepsTheFolder() throws {
        var draft = Self.draft([.smb, .webDAV])
        draft.routes[1].address = "nas.example.com:5006"
        let profile = try draft.makeProfile(otherDisks: [], knownAccounts: Self.known)
        #expect(profile.folder == "home")
        #expect(profile.routes[0].endpoint == .smb(SMBEndpoint(host: "nas.local", shareRoot: "")))
        #expect(profile.routes[1].endpoint == .webDAV(WebDAVEndpoint(url: URL(string: "https://nas.example.com:5006/")!, vendor: "other")))
        draft.routes[1].scheme = .http
        #expect(try Self.endpoint(draft, at: 1) == .webDAV(WebDAVEndpoint(url: URL(string: "http://nas.example.com:5006/")!, vendor: "other")))
    }

    @Test func aPastedWebDAVURLFillsAnEmptyDiskFolder() throws {
        var draft = Self.draft([.webDAV])
        draft.folder = ""
        draft.routes[0].address = "https://nas.example.com:5006/home"
        let saved = try draft.makeProfile(otherDisks: [], knownAccounts: Self.known)
        #expect(saved.folder == "home")
        #expect(saved.routes[0].endpoint == .webDAV(WebDAVEndpoint(url: URL(string: "https://nas.example.com:5006/")!, vendor: "other")))

        draft.absorbPastedAddress(in: draft.routes[0].id)
        #expect(draft.routes[0].scheme == .https)
        #expect(draft.routes[0].address == "nas.example.com:5006")
        #expect(draft.folder == "home")
    }

    @Test func aPastedHTTPURLSwitchesTheScheme() {
        var draft = Self.draft([.webDAV])
        draft.folder = ""
        draft.routes[0].address = "http://nas.local:5005"
        draft.absorbPastedAddress(in: draft.routes[0].id)
        #expect(draft.routes[0].scheme == .http)
        #expect(draft.routes[0].address == "nas.local:5005")
        #expect(draft.folder.isEmpty)
    }

    @Test func smbNeedsAnAddressButNotAFolder() throws {
        var draft = Self.draft([.smb])
        draft.folder = " "
        #expect(try Self.endpoint(draft) == .smb(SMBEndpoint(host: "nas.local", shareRoot: "")))
        #expect(try draft.makeProfile(otherDisks: [], knownAccounts: Self.known).folder.isEmpty)
        draft.routes[0].address = " "
        #expect(throws: DiskDraftError.smbHostMissing(position: 1)) {
            try draft.makeProfile(otherDisks: [], knownAccounts: Self.known)
        }
    }

    @Test func aPastedSMBURLSplitsIntoAddressAndDiskFolder() throws {
        var draft = Self.draft([.smb])
        draft.folder = ""
        draft.routes[0].address = "smb://nas.local:4450/personal"
        draft.absorbPastedAddress(in: draft.routes[0].id)
        #expect(draft.routes[0].address == "nas.local:4450")
        #expect(draft.folder == "personal")
        #expect(try Self.endpoint(draft) == .smb(SMBEndpoint(host: "nas.local", shareRoot: "", port: 4450)))
    }

    @Test func aPastedURLNeverOverwritesAFolderTheUserTyped() throws {
        var draft = Self.draft([.smb, .webDAV])
        draft.folder = "photos"
        draft.routes[0].address = "smb://nas.local/personal"
        draft.routes[1].address = "https://nas.example.com/dav"
        draft.absorbPastedAddress(in: draft.routes[0].id)
        #expect(draft.routes[0].address == "nas.local")
        #expect(draft.folder == "photos")
        #expect(try draft.makeProfile(otherDisks: [], knownAccounts: Self.known).folder == "photos")
    }

    @Test func plainTypingIsLeftAlone() {
        var draft = Self.draft([.smb])
        draft.routes[0].address = "nas.lo"
        draft.absorbPastedAddress(in: draft.routes[0].id)
        #expect(draft.routes[0].address == "nas.lo")
        #expect(draft.folder == "/home/ ")
    }

    @Test func savedRoutesLoadBackIntoTheirFields() throws {
        let profile = PreviewFixtures.home
        let draft = DiskDraft(profile)
        let webDAV = try #require(draft.routes.first { $0.mountProtocol == .webDAV })
        #expect(webDAV.scheme == .https)
        #expect(webDAV.address == "nas.example.com:5006")
        #expect(draft.folder == "home")
        let saved = try draft.makeProfile(otherDisks: [], knownAccounts: [PreviewFixtures.owner.id])
        #expect(saved.routes == profile.routes)
        #expect(saved.folder == profile.folder)
    }

    @Test func aFolderSavedPerRouteByAnOlderVersionBecomesTheDiskFolder() throws {
        let legacy = NASProfile(
            id: ProfileID(rawValue: "home")!,
            displayName: "Home",
            routes: [
                RouteConfig(id: .smb, endpoint: .smb(SMBEndpoint(host: "nas.local", shareRoot: "home")), accountID: Self.owner),
                RouteConfig(id: .webDAV, endpoint: .webDAV(WebDAVEndpoint(url: URL(string: "https://nas.example.com:5006/home")!, vendor: "other")), accountID: Self.owner),
            ],
            modePreference: .automatic
        )
        let draft = DiskDraft(legacy)
        #expect(draft.folder == "home")
        let saved = try draft.makeProfile(otherDisks: [], knownAccounts: Self.known)
        #expect(saved.folder == "home")
        #expect(saved.routes[0].endpoint == .smb(SMBEndpoint(host: "nas.local", shareRoot: "")))
        #expect(saved.routes[1].endpoint == .webDAV(WebDAVEndpoint(url: URL(string: "https://nas.example.com:5006/")!, vendor: "other")))
        #expect(saved.routes.map(\.id) == [.smb, .webDAV])
    }

    @Test func editingKeepsIDsAndRoundTrips() throws {
        let original = try Self.draft([.smb, .webDAV]).makeProfile(otherDisks: [], knownAccounts: Self.known)
        var edit = DiskDraft(original)
        edit.volumeName = "Renamed"
        let edited = try edit.makeProfile(otherDisks: [], knownAccounts: Self.known)
        #expect(edited.id == original.id)
        #expect(edited.routes == original.routes)
        #expect(edited.displayName == "Renamed")
    }

    @Test func secondDiskGetsItsOwnIDAndMayNotReuseAName() throws {
        let first = try Self.draft([.smb]).makeProfile(otherDisks: [], knownAccounts: Self.known)
        #expect(throws: DiskDraftError.volumeNameTaken) {
            try Self.draft([.smb]).makeProfile(otherDisks: [first], knownAccounts: Self.known)
        }
        var other = Self.draft([.webDAV])
        other.volumeName = "Home-NAS"
        let second = try other.makeProfile(otherDisks: [first], knownAccounts: Self.known)
        #expect(second.id.rawValue == "home-nas-2")
    }

    @Test(arguments: [("Home NAS", "home-nas"), ("\u{C9D1} NAS", "nas"), ("\u{D55C}\u{AE00}", "nas"), ("A-very-long-volume-name", "a-very-long-volu")])
    func profileIDIsASafeSlug(name: String, expected: String) {
        #expect(DiskDraft.profileID(for: name).rawValue == expected)
    }

    @Test func volumeNameMayNotContainPathSeparators() {
        var draft = Self.draft([.smb])
        draft.volumeName = "a/b"
        #expect(throws: DiskDraftError.volumeNameInvalid) {
            try draft.makeProfile(otherDisks: [], knownAccounts: Self.known)
        }
    }
}

struct AccountDraftTests {
    @Test func labelFallsBackToTheUsername() throws {
        var draft = AccountDraft()
        draft.username = " owner "
        let account = try draft.makeAccount(hasPassword: true, taken: [])
        #expect(account.label == "owner")
        #expect(account.username == "owner")
        #expect(account.id.rawValue.hasPrefix("account-"))
    }

    @Test func newAccountsNeedUsernameAndPassword() {
        #expect(throws: AccountDraftError.usernameMissing) { try AccountDraft().makeAccount(hasPassword: true, taken: []) }
        var draft = AccountDraft()
        draft.username = "owner"
        #expect(throws: AccountDraftError.passwordMissing) { try draft.makeAccount(hasPassword: false, taken: []) }
    }

    @Test func editingKeepsTheAccountID() throws {
        let edited = try AccountDraft(PreviewFixtures.owner).makeAccount(hasPassword: true, taken: [PreviewFixtures.owner.id])
        #expect(edited.id == PreviewFixtures.owner.id)
    }
}

@MainActor
struct PreviewFixtureTests {
    @Test func fixturesAreSelfConsistent() {
        let setup = PreviewFixtures.setup
        for disk in setup.disks {
            for route in disk.profile.routes {
                #expect(setup.accounts.contains { $0.id == route.accountID })
            }
        }
        #expect(setup.disks(using: PreviewFixtures.owner.id).map(\.name) == ["Home"])
        #expect(setup.accountLabel(AccountID(rawValue: "legacy")!) == "Legacy account")
    }

    @Test func everyViewRendersFromFixturesAlone() {
        let menus = [PreviewFixtures.singleDiskMenu, PreviewFixtures.multiDiskMenu, PreviewFixtures.emptyMenu]
        for menu in menus {
            #expect(ImageRenderer(content: VStack { LOFTMenuContent(state: menu) }).nsImage != nil)
        }
        for tab in SetupWindowView.Tab.allCases {
            for state in [PreviewFixtures.setup, PreviewFixtures.setupWithProblems] {
                let renderer = ImageRenderer(content: SetupWindowView(state: state, initialTab: tab))
                #expect(renderer.nsImage != nil)
            }
        }
        for target in [SettingsTarget.disks, .editDisk(PreviewFixtures.home.id), .accounts, .general] {
            let routed = SetupWindowView(state: PreviewFixtures.setup, request: SettingsRequest(target: target))
            #expect(ImageRenderer(content: routed).nsImage != nil)
        }
    }
}

struct MenuLayoutTests {
    @Test func everyDiskHeaderIsOneLine() {
        #expect(PreviewFixtures.homeConnected.menuTitle == "Home · Connected via SMB")
        #expect(PreviewFixtures.archiveOffline.menuTitle == "Archive · Offline")
        for disk in PreviewFixtures.multiDiskMenu.disks {
            #expect(!disk.menuTitle.contains("\n"))
        }
    }

    @Test func settingsEntriesOpenWhereTheyPoint() {
        let items = PreviewFixtures.singleDiskMenu.settingsItems
        #expect(items.map(\.title) == ["Manage Disks…", "Accounts…", "Settings…"])
        #expect(items.map(\.target) == [.disks, .accounts, .general])
    }

    @Test func settingsCarriesNoCommandCommaShortcutThatTheSettingsSceneWouldSwallow() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let menu = try String(contentsOf: root.appending(path: "Sources/LOFT/LOFTMenuContent.swift"), encoding: .utf8)
        let presentation = try String(contentsOf: root.appending(path: "Sources/LOFT/Presentation.swift"), encoding: .utf8)
        #expect(!menu.contains(#"keyboardShortcut(",")"#))
        #expect(!presentation.contains(#"shortcut: ",""#))
        #expect(menu.components(separatedBy: ".keyboardShortcut(").count == 2)
        #expect(menu.contains(#".keyboardShortcut("q")"#))
    }

    @Test func manageDisksWarnsWhenSetupNeedsAttention() {
        #expect(PreviewFixtures.emptyMenu.settingsItems.first?.title == "Manage Disks… ⚠︎")
        #expect(PreviewFixtures.emptyMenu.settingsItems.last?.title == "Settings…")
        #expect(PreviewFixtures.emptyMenu.settingsItems.last?.target == .general)
    }
}

struct SettingsRoutingTests {
    static let home = PreviewFixtures.home.id
    static let archive = PreviewFixtures.archive.id
    static let disks = [archive, home]

    @Test func manageDisksOpensTheListWithoutAnEditor() {
        #expect(SettingsTarget.disks.route(disks: Self.disks) == SettingsRoute(tab: .disks, editingDisk: nil))
        #expect(SettingsTarget.disks.route(disks: []) == SettingsRoute(tab: .disks, editingDisk: nil))
    }

    @Test func editDiskOpensTheEditorOfThatDisk() {
        #expect(SettingsTarget.editDisk(Self.home).route(disks: Self.disks) == SettingsRoute(tab: .disks, editingDisk: Self.home))
    }

    @Test func editingADiskThatIsGoneOpensOnlyTheList() {
        let gone = ProfileID(rawValue: "gone")!
        #expect(SettingsTarget.editDisk(gone).route(disks: Self.disks) == SettingsRoute(tab: .disks, editingDisk: nil))
    }

    @Test func accountsOpensTheAccountsTab() {
        #expect(SettingsTarget.accounts.route(disks: Self.disks) == SettingsRoute(tab: .accounts))
    }

    @Test func settingsOpensTheGeneralTab() {
        #expect(SettingsTarget.general.route(disks: Self.disks) == SettingsRoute(tab: .general))
    }

    @Test func pressingTheSameItemTwiceRoutesAgain() {
        #expect(SettingsRequest(target: .disks) != SettingsRequest(target: .disks))
        #expect(SettingsRequest(target: .editDisk(Self.home)) != SettingsRequest(target: .editDisk(Self.home)))
    }

    @Test func everyDiskSectionInTheMenuOffersEditDisk() throws {
        let source = try GeneralTabTests.source("LOFTMenuContent.swift")
        #expect(DiskPresentation.editMenuTitle == "Edit Disk…")
        #expect(source.contains("Button(DiskPresentation.editMenuTitle) { openSettings(.editDisk(disk.id)) }"))
    }
}

@MainActor
struct SettingsWindowSizeTests {
    typealias Layout = SetupWindowView.Layout

    static func size(_ tab: SettingsTab, _ state: SetupState = PreviewFixtures.setup, editing routes: [MountProtocol]? = nil) -> CGSize {
        SetupWindowView.contentSize(for: tab, state: state, editingRoutes: routes)
    }

    @Test func eachTabHasItsOwnCompactWidth() {
        #expect(Self.size(.disks).width == 500)
        #expect(Self.size(.accounts).width == 460)
        #expect(Self.size(.general).width == 480)
    }

    @Test func accountsIsOnlyAsTallAsItsList() {
        let two = Self.size(.accounts).height
        #expect(two <= 340)
        var three = PreviewFixtures.setup
        three.accounts.append(StoredAccount(id: AccountID(rawValue: "account-third")!, label: "Third", username: "third"))
        #expect(Self.size(.accounts, three).height == two + Layout.perAccount)
    }

    @Test func theDisksListIsOnlyAsTallAsItsRows() {
        let two = Self.size(.disks).height
        #expect(two <= 260)
        var three = PreviewFixtures.setup
        three.disks.append(DiskPresentation(profile: PreviewFixtures.home, snapshot: Snapshot()))
        #expect(Self.size(.disks, three).height == two + Layout.perDisk)
        var none = PreviewFixtures.setup
        none.disks = []
        #expect(Self.size(.disks, none).height == Self.size(.disks, PreviewFixtures.setupWithProblems).height - Layout.problemBanner - Layout.feedbackBar)
    }

    @Test func theWindowGrowsToHoldTheEditorSheetAndItsRoutes() {
        let list = Self.size(.disks)
        let none = Self.size(.disks, editing: [])
        let webDAV = Self.size(.disks, editing: [.webDAV])
        let both = Self.size(.disks, editing: [.webDAV, .smb])
        #expect(list.height < none.height && none.height < webDAV.height && webDAV.height < both.height)
        #expect(both.height == Layout.diskSheetHeight([.webDAV, .smb]) + Layout.sheetMargin)
        #expect(both.height <= 640)
        #expect(both.width >= Layout.diskSheetWidth)
        #expect(Self.size(.accounts, editing: [.smb]) == Self.size(.accounts))
    }

    @Test func aFailedSaveMakesRoomForItsErrorInsideTheSheet() {
        let quiet = Layout.diskSheetHeight([.smb])
        #expect(Layout.diskSheetHeight([.smb], showsError: true) == quiet + Layout.inlineError)
        #expect(Layout.diskSheetHeight(Array(repeating: .ftp, count: 9)) == Layout.maxHeight - Layout.sheetMargin)
    }

    @Test func generalIsCompactAndOnlyAMissingRcloneAddsABanner() {
        let healthy = Self.size(.general).height
        #expect((660...720).contains(healthy))
        var broken = PreviewFixtures.setup
        broken.environment = PreviewFixtures.brokenEnvironment
        #expect(Self.size(.general, broken).height == healthy + Layout.problemBanner)
        #expect(Self.size(.accounts, broken).height == Self.size(.accounts).height + Layout.problemBanner)
    }

    @Test func feedbackGetsItsOwnRoomAndNothingOutgrowsTheCap() {
        var state = PreviewFixtures.setup
        let quiet = Self.size(.accounts, state).height
        state.feedback = SetupFeedback(text: "Saved.", isError: false)
        #expect(Self.size(.accounts, state).height == quiet + Layout.feedbackBar)
        let crowded = Self.size(.disks, state, editing: Array(repeating: .smb, count: 8))
        #expect(crowded.height == Layout.maxHeight)
    }

    @Test func onlyAMissingRcloneIsAProblem() {
        #expect(!PreviewFixtures.healthyEnvironment.hasProblem)
        #expect(PreviewFixtures.brokenEnvironment.hasProblem)
    }
}

@MainActor
struct DisksListTests {
    @Test func eachRowNamesItsStatusAndRoutesInOneLine() {
        #expect(PreviewFixtures.homeConnected.listSubtitle == "Connected via SMB · SMB, WebDAV")
        #expect(PreviewFixtures.archiveOffline.listSubtitle == "Offline · WebDAV")
        let three = NASProfile(
            id: ProfileID(rawValue: "three")!,
            displayName: "Three",
            routes: [PreviewFixtures.homeSMB, PreviewFixtures.homeWebDAV, FTPPresentationTests.ftpRoute],
            modePreference: .automatic
        )
        let disk = DiskPresentation(profile: three, snapshot: Snapshot(configuredRoutes: three.configuredRoutes))
        #expect(disk.listSubtitle == "Offline · SMB, WebDAV, FTP")
    }

    @Test func theRowActionIsShortAndMatchesTheMenu() {
        #expect(PreviewFixtures.homeConnected.primaryAction.compactTitle == "Disconnect")
        #expect(PreviewFixtures.archiveOffline.primaryAction.compactTitle == "Connect")
        #expect(PrimaryAction.retry.compactTitle == "Retry")
    }

    @Test func onlyAnIdleDiskCanBeDeleted() {
        #expect(PreviewFixtures.archiveOffline.isIdle)
        #expect(PreviewFixtures.archiveOffline.removalHelp == "Delete Disk")
        #expect(!PreviewFixtures.homeUploading.isIdle)
        #expect(PreviewFixtures.homeUploading.removalHelp == "Safely disconnect before deleting")
    }

    @Test func theEmptyListInvitesTheFirstDisk() {
        #expect(StatusText.noDisks == "No disks yet. Add a NAS disk to mount it from the menu bar.")
        var empty = PreviewFixtures.setup
        empty.disks = []
        #expect(ImageRenderer(content: SetupWindowView(state: empty, initialTab: .disks)).nsImage != nil)
    }

    @Test func theEditorSheetRendersForANewAndAnExistingDisk() {
        for selection in [nil, PreviewFixtures.home.id] {
            let editor = DiskEditor(selection: selection, disks: PreviewFixtures.setup.disks)
            let sheet = DiskEditorSheet(state: PreviewFixtures.setup, actions: .inert, editor: .constant(editor))
            #expect(ImageRenderer(content: sheet).nsImage != nil)
        }
        #expect(DiskEditorSheet.title(isNew: true) == "New Disk")
        #expect(DiskEditorSheet.title(isNew: false) == "Edit Disk")
        #expect(DiskEditorSheet.saveHelp(for: PreviewFixtures.homeConnected) == "Safely disconnects, saves and reconnects")
        #expect(DiskEditorSheet.saveHelp(for: nil).isEmpty)
    }

    @Test func anEditRequestOpensTheWindowOnTheDisksTab() {
        let request = SettingsRequest(target: .editDisk(PreviewFixtures.home.id))
        let window = SetupWindowView(state: PreviewFixtures.setup, initialTab: .general, request: request)
        #expect(ImageRenderer(content: window).nsImage != nil)
        #expect(request.target.route(disks: PreviewFixtures.setup.disks.map(\.id)).tab == .disks)
    }
}

@MainActor
struct KeepConnectedDraftTests {
    @Test func aNewDiskKeepsConnectedByDefault() {
        #expect(DiskDraft().keepConnected)
        #expect(DiskEditor(selection: nil, disks: []).draft.keepConnected)
    }

    @Test func anExistingDiskStartsFromItsStoredChoice() {
        var disconnected = PreviewFixtures.archiveOffline
        disconnected.keepConnected = false
        #expect(!DiskEditor(selection: disconnected.id, disks: [disconnected]).draft.keepConnected)
        #expect(DiskEditor(selection: PreviewFixtures.home.id, disks: [PreviewFixtures.homeConnected]).draft.keepConnected)
    }

    @Test func aSaveKeepsTheChoiceTheUserMade() {
        var editor = DiskEditor(selection: nil, disks: [])
        editor.draft.keepConnected = false
        editor.didSave(PreviewFixtures.archive)
        #expect(!editor.draft.keepConnected)
        #expect(editor.selection == PreviewFixtures.archive.id)
    }

    @Test func aDisconnectedSaveSaysSo() {
        let summary = LOFTViewModel.saveSummary([(PreviewFixtures.archiveWebDAV.id, .ok)], profile: PreviewFixtures.archive, keepConnected: false)
        #expect(summary.hasPrefix("Saved “Archive” (disconnected)."))
        let connected = LOFTViewModel.saveSummary([(PreviewFixtures.archiveWebDAV.id, .ok)], profile: PreviewFixtures.archive, keepConnected: true)
        #expect(!connected.contains("disconnected"))
    }
}

@MainActor
struct AccountSheetTests {
    @Test func aNewAccountStartsAtTheUsernameAndAnEditAtThePassword() {
        #expect(AccountEditorSheet.initialFocus(isNew: true, username: "") == .username)
        #expect(AccountEditorSheet.initialFocus(isNew: false, username: "owner") == .password)
    }

    @Test func onlyAFailedSaveShowsItsErrorInsideTheSheet() {
        let error = SetupFeedback(text: "Couldn’t save the account.", isError: true)
        #expect(AccountEditorSheet.inlineError(error, afterFailedSave: true) == "Couldn’t save the account.")
        #expect(AccountEditorSheet.inlineError(error, afterFailedSave: false) == nil)
        #expect(AccountEditorSheet.inlineError(SetupFeedback(text: "Saved.", isError: false), afterFailedSave: true) == nil)
        #expect(AccountEditorSheet.inlineError(nil, afterFailedSave: true) == nil)
    }

    @Test func theKeychainTipIsOneShortLine() {
        #expect(StatusText.keychainTip == "After an update, choose Always Allow on macOS Keychain prompts.")
        #expect(!StatusText.keychainTip.contains("\n"))
    }
}
