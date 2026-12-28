import Testing
@testable import BrainAppSupport

@MainActor
@Test("enabling launch at login registers the app and reports the resulting state")
func enablingLaunchAtLogin() {
    let service = LaunchAtLoginServiceFixture(status: .disabled)
    let controller = LaunchAtLoginController(service: service)

    controller.setEnabled(true)

    #expect(service.registerCallCount == 1)
    #expect(service.unregisterCallCount == 0)
    #expect(controller.status == .enabled)
    #expect(controller.isEnabled)
    #expect(controller.errorMessage == nil)
}

@MainActor
@Test("disabling launch at login unregisters the app")
func disablingLaunchAtLogin() {
    let service = LaunchAtLoginServiceFixture(status: .enabled)
    let controller = LaunchAtLoginController(service: service)

    controller.setEnabled(false)

    #expect(service.registerCallCount == 0)
    #expect(service.unregisterCallCount == 1)
    #expect(controller.status == .disabled)
    #expect(!controller.isEnabled)
}

@MainActor
@Test("macOS approval remains visible instead of being reported as enabled")
func launchAtLoginRequiresApproval() {
    let service = LaunchAtLoginServiceFixture(
        status: .disabled,
        statusAfterRegister: .requiresApproval
    )
    let controller = LaunchAtLoginController(service: service)

    controller.setEnabled(true)

    #expect(controller.status == .requiresApproval)
    #expect(!controller.isEnabled)
    #expect(controller.errorMessage == nil)
}

@MainActor
@Test("registration errors are privacy-safe and leave the service status authoritative")
func launchAtLoginRegistrationFailure() {
    let service = LaunchAtLoginServiceFixture(status: .disabled)
    service.registerError = FixtureError.sensitiveDetails
    let controller = LaunchAtLoginController(service: service)

    controller.setEnabled(true)

    #expect(controller.status == .disabled)
    #expect(controller.errorMessage == LaunchAtLoginController.genericErrorMessage)
    #expect(!(controller.errorMessage?.contains("sensitive") ?? false))
}

@MainActor
private final class LaunchAtLoginServiceFixture: LaunchAtLoginServicing {
    var status: LaunchAtLoginStatus
    var statusAfterRegister: LaunchAtLoginStatus
    var registerError: (any Error)?
    var unregisterError: (any Error)?
    private(set) var registerCallCount = 0
    private(set) var unregisterCallCount = 0

    init(
        status: LaunchAtLoginStatus,
        statusAfterRegister: LaunchAtLoginStatus = .enabled
    ) {
        self.status = status
        self.statusAfterRegister = statusAfterRegister
    }

    func register() throws {
        registerCallCount += 1
        if let registerError {
            throw registerError
        }
        status = statusAfterRegister
    }

    func unregister() throws {
        unregisterCallCount += 1
        if let unregisterError {
            throw unregisterError
        }
        status = .disabled
    }
}

private enum FixtureError: Error {
    case sensitiveDetails
}
