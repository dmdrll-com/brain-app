import Combine
import ServiceManagement

public enum LaunchAtLoginStatus: Equatable, Sendable {
    case disabled
    case enabled
    case requiresApproval
    case unavailable
}

@MainActor
public protocol LaunchAtLoginServicing: AnyObject {
    var status: LaunchAtLoginStatus { get }

    func register() throws
    func unregister() throws
}

@MainActor
public final class SystemLaunchAtLoginService: LaunchAtLoginServicing {
    private let service: SMAppService

    public init(service: SMAppService = .mainApp) {
        self.service = service
    }

    public var status: LaunchAtLoginStatus {
        switch service.status {
        case .notRegistered:
            .disabled
        case .enabled:
            .enabled
        case .requiresApproval:
            .requiresApproval
        case .notFound:
            .unavailable
        @unknown default:
            .unavailable
        }
    }

    public func register() throws {
        try service.register()
    }

    public func unregister() throws {
        try service.unregister()
    }
}

@MainActor
public final class LaunchAtLoginController: ObservableObject {
    public static let genericErrorMessage =
        "Brain could not update launch at login. Try again or use System Settings."

    @Published public private(set) var status: LaunchAtLoginStatus
    @Published public private(set) var errorMessage: String?

    private let service: any LaunchAtLoginServicing

    public init(service: any LaunchAtLoginServicing = SystemLaunchAtLoginService()) {
        self.service = service
        self.status = service.status
    }

    public var isEnabled: Bool {
        status == .enabled
    }

    public var statusMessage: String {
        switch status {
        case .disabled:
            "Brain will not open automatically."
        case .enabled:
            "Brain opens in the menu bar when you sign in."
        case .requiresApproval:
            "Allow Brain in System Settings > General > Login Items."
        case .unavailable:
            "Launch at login is unavailable for this build."
        }
    }

    public func refresh() {
        status = service.status
    }

    public func setEnabled(_ enabled: Bool) {
        errorMessage = nil

        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            errorMessage = Self.genericErrorMessage
        }

        refresh()
    }
}
