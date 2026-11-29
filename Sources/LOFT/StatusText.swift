import LOFTCore

/// One short line per state. Reasons carry only route kinds and counts, never hosts or accounts.
enum StatusText {
    static let setupNeeded = "Setup Needed"
    static let keychainTip = "After an update, choose Always Allow on macOS Keychain prompts."
    static let noDisks = "No disks yet. Add a NAS disk to mount it from the menu bar."
    static let keepConnectedHelp = "Connects after saving and at every launch."
    static let staysDisconnectedHelp = "Saves without connecting. Choose Connect when you need it."
    static let moveToApplications = "Move LOFT to Applications to install updates automatically."

    static func headline(for snapshot: Snapshot, routes: [RouteConfig]) -> String {
        switch snapshot.state {
        case .disconnected: "Offline"
        case .connecting: "Connecting…"
        case .connected: "Connected via \(connectedRouteName(snapshot, routes: routes))"
        case .uploading: "Uploading…"
        case .needsAttention(let reason): "Needs attention: \(summary(of: reason, routes: routes))"
        }
    }

    /// The menu bar line for every disk at once.
    static func overallHeadline(for disks: [DiskPresentation]) -> String {
        guard let first = disks.first else { return setupNeeded }
        guard disks.count > 1 else { return first.headline }
        let attention = disks.filter { $0.snapshot.state.attentionReason != nil }
        if !attention.isEmpty {
            return "Needs attention: " + attention.map(\.name).joined(separator: ", ")
        }
        let connected = disks.filter { $0.snapshot.state.isConnected }.count
        return "\(disks.count) disks · \(connected) connected"
    }

    static func summary(of reason: AttentionReason, routes: [RouteConfig] = []) -> String {
        switch reason {
        case .rcloneMissing: "rclone missing"
        case .rcloneLacksMountSupport: "rclone can’t mount"
        case .mountPointNotEmpty(let entryCount): "Mount folder has \(entryCount) items"
        case .mountPointOccupiedByForeignMount: "Mount folder in use"
        case .mountPointUnsafe: "Mount folder permissions unsafe"
        case .credentialsMissing: "Credentials missing"
        case .configUnlockFailed: "Couldn’t unlock config"
        case .authenticationRejected(let route):
            "\(routeName(route, in: routes)): \(authenticationRejected(mountProtocol(of: route, in: routes)))"
        case .expectedRootUnavailable(let route, let path):
            "\(routeName(route, in: routes)): \(folderNotFound(path, mountProtocol(of: route, in: routes)))"
        case .endpointRejected(let route, let problem):
            "\(routeName(route, in: routes)): \(endpointProblem(problem, mountProtocol(of: route, in: routes)))"
        case .unsentChangesAwaitingOrigin(let route, let pendingFiles): "\(routeName(route, in: routes)) has \(pendingFiles) unsent files"
        case .uploadErrors(_, let erroredFiles): "\(erroredFiles) upload errors"
        case .unmountRefusedBusy(let cause): busySummary(cause)
        case .retriesExhausted: "Can’t reach the NAS"
        }
    }

    /// `SMB`, or `SMB 2` when a disk has several SMB routes. Removed routes keep a neutral name.
    static func routeName(_ id: RouteID, in routes: [RouteConfig]) -> String {
        guard let route = routes.first(where: { $0.id == id }) else {
            switch id {
            case .smb: return MountProtocol.smb.displayName
            case .webDAV: return MountProtocol.webDAV.displayName
            default: return "Legacy route"
            }
        }
        let sameProtocol = routes.filter { $0.mountProtocol == route.mountProtocol }
        guard sameProtocol.count > 1, let ordinal = sameProtocol.firstIndex(of: route) else {
            return route.mountProtocol.displayName
        }
        return "\(route.mountProtocol.displayName) \(ordinal + 1)"
    }

    /// One short cause per probe verdict. HTTP status codes appear only for WebDAV, the route that has them.
    static func probeResult(_ result: ProbeResult, _ mountProtocol: MountProtocol) -> String {
        switch result {
        case .ok: "OK"
        case .unreachable: "Unreachable"
        case .rejected(.authentication): authenticationRejected(mountProtocol)
        case .rejected(.expectedRootUnavailable(let path)): folderNotFound(path, mountProtocol)
        case .rejected(.configUnlockFailed): "Couldn’t unlock config"
        case .rejected(.endpoint(let problem)): endpointProblem(problem, mountProtocol)
        }
    }

    /// One line per update failure. It names the step that failed, never a URL or a path.
    static func updateFailure(_ failure: UpdateFailure) -> String {
        switch failure {
        case .disabled: "Automatic checks are off."
        case .invalidURL: "The update address is invalid."
        case .networkUnavailable: "Couldn’t reach GitHub. Try again later."
        case .noReleaseMetadata: "No update metadata found for the latest release."
        case .serverError(let status): "GitHub answered with an error (HTTP \(status)). Try again later."
        case .malformedManifest: "The release information couldn’t be read."
        case .untrustedDownloadHost: "The update points to an untrusted host."
        case .checksumMismatch: "The download didn’t match its checksum."
        case .busyDisks(let disks): disks.count == 1 ? "A disk is busy. Try again once it’s idle." : "\(disks.count) disks are busy. Try again once they’re idle."
        case .bundleInvalid: "The downloaded app failed verification."
        case .installFailed: "Couldn’t install the update."
        }
    }

    /// Why a route test can't start, or the probe's own verdict.
    static func routeTest(_ result: ProbeResult, _ mountProtocol: MountProtocol) -> RouteTestStatus {
        result == .ok ? .ok : .failed(probeResult(result, mountProtocol))
    }

    static func installRefused(busy names: [String]) -> String {
        let list = names.map { "“\($0)”" }.joined(separator: ", ")
        return "Can’t install while \(list) \(names.count == 1 ? "is" : "are") busy. Try again once idle."
    }

    static func authenticationRejected(_ mountProtocol: MountProtocol) -> String {
        mountProtocol == .webDAV ? "Authentication rejected (401)" : "Authentication rejected"
    }

    static func folderNotFound(_ path: String, _ mountProtocol: MountProtocol) -> String {
        mountProtocol == .webDAV ? "Folder “\(path)” not found (404)" : "Folder “\(path)” not found"
    }

    static func endpointProblem(_ problem: EndpointProblem, _ mountProtocol: MountProtocol = .webDAV) -> String {
        switch problem {
        case .redirected(let status): "Redirected (\(status)), check the address and HTTPS/HTTP"
        case .tlsCertificateRejected: "TLS certificate error"
        case .tlsNotSpoken where mountProtocol == .ftp: "No TLS on this port, try another FTP mode"
        case .tlsNotSpoken: "No HTTPS on this port, try HTTP"
        case .notWebDAV: "Not a WebDAV server, check the address and port"
        case .forbidden: "Access forbidden (403)"
        }
    }

    static func mountProtocol(of id: RouteID, in routes: [RouteConfig]) -> MountProtocol {
        routes.first { $0.id == id }?.mountProtocol ?? (id == .webDAV ? .webDAV : .smb)
    }

    static func modeTitle(_ mode: ModePreference, routes: [RouteConfig]) -> String {
        switch mode {
        case .automatic: "Auto (by priority)"
        case .pinned(let route): "\(routeName(route, in: routes)) only"
        }
    }

    /// Problems the setup window can fix: missing components or a broken stored login.
    static func isFixableInSetup(_ reason: AttentionReason) -> Bool {
        isSystemComponentProblem(reason) || isLoginProblem(reason)
    }

    static func isSystemComponentProblem(_ reason: AttentionReason) -> Bool {
        switch reason {
        case .rcloneMissing, .rcloneLacksMountSupport:
            true
        default:
            false
        }
    }

    static func isLoginProblem(_ reason: AttentionReason) -> Bool {
        switch reason {
        case .credentialsMissing, .configUnlockFailed, .authenticationRejected, .expectedRootUnavailable, .endpointRejected:
            true
        default:
            false
        }
    }

    private static func connectedRouteName(_ snapshot: Snapshot, routes: [RouteConfig]) -> String {
        if let active = snapshot.activeRoute { return routeName(active, in: routes) }
        return (snapshot.state.connectedProtocol ?? .smb).displayName
    }

    private static func busySummary(_ cause: BusyCause) -> String {
        switch cause {
        case .openFiles: "Quit apps using its files"
        case .pendingUploads: "Disconnects after uploads finish"
        case .volumeBusy: "Volume in use"
        }
    }
}

extension MountProtocol {
    var displayName: String {
        switch self {
        case .smb: "SMB"
        case .webDAV: "WebDAV"
        case .ftp: "FTP"
        }
    }
}

extension FTPSecurity {
    var displayName: String {
        switch self {
        case .explicitTLS: "FTPS (Explicit TLS)"
        case .implicitTLS: "FTPS (Implicit TLS)"
        case .plain: "FTP (Plain)"
        }
    }
}
