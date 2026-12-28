import Combine
import Foundation

@MainActor
public final class MeetLocalConnectionController: ObservableObject {
    @Published public private(set) var isReady = false
    @Published public private(set) var isDisconnecting = false
    @Published public private(set) var errorMessage: String?
    private let workflow: MeetingWorkflowController
    private var router: MeetAuthenticatedRouter?
    private var server: MeetLocalHTTPServer?
    private let automaticConnectionAllowed: @MainActor () -> Bool

    public init(workflow: MeetingWorkflowController, extensionID: String, namespace: String, port: UInt16 = 49436, automaticConnectionAllowed: @escaping @MainActor () -> Bool = { false }, enabled: Bool = true) {
        self.workflow = workflow
        self.automaticConnectionAllowed = automaticConnectionAllowed
        guard enabled else { return }
        do {
            let store = try MeetKeychainCredentials(service: namespace + ".meet-loopback.v1",
                revocationFile: workflow.localChromeRoot.appendingPathComponent("revoked"))
            router = try MeetAuthenticatedRouter(extensionID: extensionID, port: port, credentials: store, pairingRequested: { [weak self] _, identifier in
                Task { @MainActor in await self?.confirmConnection(identifier) }
            }) { identity, body in
                try await workflow.acceptLocalChromeMessage(body, identity: identity)
            }
            guard let router else { return }
            server = try MeetLocalHTTPServer(port: port, extensionID: extensionID, state: { [weak self] ready in
                Task { @MainActor in
                    guard let self else { return }
                    do {
                        if ready { try self.workflow.prepareLocalChromeListener() }
                        self.isReady = ready
                        self.errorMessage = ready ? nil : "Chrome connection is unavailable. Quit other copies of Brain and try again."
                    } catch {
                        self.isReady = false
                        self.errorMessage = "Chrome connection could not be prepared. Try reopening Brain."
                        self.server?.stop()
                    }
                }
            }, handler: { [weak self] request in
                guard await self?.isReady == true else { return MeetLocalResponse(status: 503, body: Data("{}".utf8)) }
                return await router.respond(to: request)
            })
            server?.start()
        } catch {
            errorMessage = "Chrome connection could not be started. Try reopening Brain."
        }
    }

    private func confirmConnection(_ identifier: String) async {
        let allowed = automaticConnectionAllowed() && canPair
        let reason = automaticConnectionAllowed() ? "busy" : "setup-needed"
        do { try await router?.resolveApproval(identifier, allowed: allowed, denialState: reason) }
        catch { errorMessage = "Chrome could not be connected. Try again from the extension." }
    }

    public var canPair: Bool {
        isReady && !isDisconnecting && !workflow.isTerminating && !workflow.canStop &&
            workflow.phase != .starting && (workflow.phase != .processing || workflow.canStart)
    }

    public func disconnect() async {
        guard !isDisconnecting else { return }
        isDisconnecting = true
        defer { isDisconnecting = false }
        var failed = false
        do { try await router?.revoke() } catch { failed = true }
        do { try await workflow.disconnectLocalChrome() } catch { failed = true }
        errorMessage = failed ? "Chrome could not be fully disconnected. Try again." : nil
    }

    /// Quit stops accepting requests while retaining the owner's paired credentials.
    public func stop() {
        isReady = false
        Task { await router?.cancelPairing() }
        server?.stop()
    }
}
