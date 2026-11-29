import ServiceManagement

public enum LoginItemStatus: Sendable, Equatable {
    case enabled
    case disabled
    case requiresApproval
    case unavailable
}

/// Launch-at-login through `SMAppService.mainApp`. Works only from a signed `.app` bundle.
public struct LoginItemController: Sendable {
    public init() {}

    public var status: LoginItemStatus {
        switch SMAppService.mainApp.status {
        case .enabled: .enabled
        case .notRegistered: .disabled
        case .requiresApproval: .requiresApproval
        case .notFound: .unavailable
        @unknown default: .unavailable
        }
    }

    public func enable() throws {
        guard status != .enabled else { return }
        try SMAppService.mainApp.register()
    }

    public func disable() throws {
        guard status == .enabled || status == .requiresApproval else { return }
        try SMAppService.mainApp.unregister()
    }
}
