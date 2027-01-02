#if os(iOS) || os(macOS)
import Foundation
import CryptoKit
import Security
import StoreKit
import SwiftUI

// A random key shared through the user's Keychain. The server derives the same
// appAccountToken and checks it against Apple's signed subscription transaction.
private struct TriggerKey {
    let bearer: String
    let account: UUID
    init() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Brain.Trigger.Drive.v2",
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccount as String: "Drive",
            kSecAttrSynchronizable as String: true
        ]
        var result: CFTypeRef?
        var lookup = query
        lookup[kSecReturnData as String] = true
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        let bytes: Data
        if status == errSecItemNotFound {
            var buffer = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, buffer.count, &buffer) == errSecSuccess else { throw TriggerFailure() }
            var attributes = query
            bytes = Data(buffer)
            attributes[kSecValueData as String] = bytes
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw TriggerFailure() }
        } else if status == errSecSuccess, let key = result as? Data, key.count == 32 {
            bytes = key
        } else { throw TriggerFailure() }
        bearer = bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        var hash = Array(SHA256.hash(data: Data(bearer.utf8)))
        hash[6] = (hash[6] & 15) | 64
        hash[8] = (hash[8] & 63) | 128
        account = UUID(uuid: (hash[0],hash[1],hash[2],hash[3],hash[4],hash[5],hash[6],hash[7],
                              hash[8],hash[9],hash[10],hash[11],hash[12],hash[13],hash[14],hash[15]))
    }
}

private struct TriggerFailure: Error {}
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor public final class BrainTrigger: ObservableObject {
    static let shared = BrainTrigger()
    static let ids = ["monthly", "yearly"].map { "com.deemidroll.brain.ios.trigger." + $0 }
    private static let enabled = "brain.verifiedTrigger.optedInAt"
    private static let deleted = "brain.verifiedTrigger.deleted"
    private static let pending = "brain.verifiedTrigger.pending"
    private let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
    @Published var products: [Product] = []
    @Published var status = ""
    @Published var active = false
    @Published var busy = false
    @Published private(set) var chatConnected = false
    let loginOptions = ["apple", "google"]
    private static let signedIn = "brain.mcp.hasIdentity"
    @Published private(set) var linked: [String] = []
    var isTestFlightAccount: Bool { sandbox }
    @Published var connected = UserDefaults.standard.double(forKey: enabled) > 0
    private var sending = false
    private var nextAttempt: Task<Void,Never>?
    private static let sandboxKey = "brain.verifiedTrigger.testflight"
    private var sandbox: Bool { UserDefaults.standard.bool(forKey:Self.sandboxKey) }
    func stopLocal() {
        generation += 1
        nextAttempt?.cancel()
        UserDefaults.standard.removeObject(forKey: Self.enabled)
        queue = []
        connected = false
    }
    public static func start() {
        shared.observe()
        Task { await shared.flush() }
    }
    private var listener: Task<Void, Never>?
    private var generation = 0
    private struct Signal: Codable, Equatable {
        let session: String
        let part: Int
        let final: Bool
    }
    private var queue: [Signal] {
        get { (try? JSONDecoder().decode([Signal].self, from: UserDefaults.standard.data(forKey: Self.pending) ?? Data())) ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: Self.pending) }
    }

    func observe() {
        guard listener == nil else { return }
        listener = Task {
            for await result in StoreKit.Transaction.updates where Self.ids.contains(result.unsafePayloadValue.productID) {
                guard !UserDefaults.standard.bool(forKey: Self.deleted) else { continue }
                do { try await self.verify(result) }
                catch { status = "Check your purchase with Restore Purchases." }
            }
        }
    }
    private func post(_ path: String, _ body: Data, test: Bool? = nil) async throws -> [String: Any] {
        let base = (test ?? sandbox) ? "https://brain.dmdrll.com/api/trigger/testflight/" : "https://brain.dmdrll.com/api/trigger/"
        var request = URLRequest(url: URL(string: base)!.appending(path: path))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + (try TriggerKey()).bearer, forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw TriggerFailure() }
        return result
    }
    private func verify(_ result: VerificationResult<StoreKit.Transaction>) async throws {
        guard case .verified(let tx) = result, Self.ids.contains(tx.productID),
              tx.appAccountToken == (try TriggerKey()).account else { throw TriggerFailure() }
        let data = try JSONEncoder().encode(["signedTransaction":result.jwsRepresentation])
        let test = tx.environment == .sandbox
        let reply = try await post("receipt", data, test:test)
        if test != sandbox { stopLocal() }
        UserDefaults.standard.set(test,forKey:Self.sandboxKey)
        guard let paid = reply["active"] as? Bool else { throw TriggerFailure() }
        active = paid
        await loadIdentity()
        if reply["enabled"] as? Bool == false { stopLocal() }
        UserDefaults.standard.removeObject(forKey: Self.deleted)
        if !paid { queue = [] }
        await tx.finish()
        if paid { await flush() }
    }
    func refresh(restore: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if UserDefaults.standard.bool(forKey: Self.signedIn) { await loadIdentity() }
            if restore { try await AppStore.sync() }
            if !restore && UserDefaults.standard.bool(forKey: Self.deleted) {
                status = "Brain MCP data deleted. Use Restore Purchases to reconnect."
                return
            }
            products = try await Product.products(for: Self.ids).sorted { $0.price < $1.price }
            for await result in StoreKit.Transaction.currentEntitlements where Self.ids.contains(result.unsafePayloadValue.productID) {
                try await verify(result)
                status = active ? "" : "Subscription inactive"
                return
            }
            active = false
            status = products.isEmpty ? "Plans unavailable" : restore ? "No active purchase found." : ""
        } catch { status = "Could not verify purchases. Check your connection and iCloud Keychain." }
    }
    func purchase(_ product: Product) async {
        guard !busy, Self.ids.contains(product.id) else { return }
        busy = true
        defer { busy = false }
        do {
            switch try await product.purchase(options: [.appAccountToken(try TriggerKey().account)]) {
            case .success(let result): try await verify(result)
            case .pending: status = "Purchase pending."
            case .userCancelled: break
            @unknown default: break
            }
        } catch { status = "Purchase not verified. Try Restore Purchases." }
    }
    private func loadIdentity() async {
        guard let result = try? await post("identity/status", Data("{}".utf8)),
              let providers = result["linked"] as? [String] else { return }
        chatConnected = result["chatConnected"] as? Bool == true
        linked = loginOptions.filter(providers.contains)
        UserDefaults.standard.set(!linked.isEmpty, forKey: Self.signedIn)
    }

    // Before a purchase there is no subscription transaction to select the realm.
    private func chooseLoginEnvironment() async throws {
        guard !active else { return }
        let test: Bool
        #if DEBUG
        test = true
        #else
        guard case let .verified(app) = try await AppTransaction.shared else { throw TriggerFailure() }
        test = app.environment == .sandbox
        #endif
        if sandbox != test {
            stopLocal()
            linked = []
            chatConnected = false
            UserDefaults.standard.set(test, forKey: Self.sandboxKey)
        }
    }

    func signIn(_ provider: String) async {
        guard !busy, loginOptions.contains(provider), !linked.contains(provider) else { return }
        busy = true
        defer { busy = false }
        do {
            try await chooseLoginEnvironment()
            let state = try DriveOAuth.random(), verifier = try DriveOAuth.random()
            let challenge = DriveOAuth.base64(Data(SHA256.hash(data: Data(verifier.utf8))))
            let result = try await post("identity/start", JSONEncoder().encode([
                "provider": provider, "state": state, "challenge": challenge
            ]))
            guard let ticket = result["ticket"] as? String else { throw TriggerFailure() }
            let reply: String
            do { reply = try await DriveLogin().signInToBrain(ticket: ticket, state: state) }
            catch {
                status = "Sign-in did not return to Brain. Please try again."
                return
            }
            let finish = try await post("identity/finish", JSONEncoder().encode(["code": reply, "verifier": verifier]))
            guard finish["provider"] as? String == provider else { throw TriggerFailure() }
            linked.append(provider)
            UserDefaults.standard.set(true, forKey: Self.signedIn)
            UserDefaults.standard.removeObject(forKey: Self.deleted)
            await loadIdentity()
            status = ""
        } catch { status = "Could not sign in to Brain MCP. Try again with the same account." }
    }

    func signOut() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        stopLocal()
        do {
            _ = try await post("identity/logout", Data("{}".utf8))
            linked = []
            chatConnected = false
            UserDefaults.standard.removeObject(forKey: Self.signedIn)
            status = "Signed out. Drive export is unchanged."
        } catch { status = "Alerts stopped here. Retry sign out to revoke access on the server." }
    }

    func enableAlerts() async {
        guard !busy, active, !linked.isEmpty, DriveTranscriptCopies.verifiedMode else { return }
        busy = true
        defer { busy = false }
        do {
            let reply = try await post("identity/enable", JSONEncoder().encode(["consent":true]))
            guard reply["enabled"] as? Bool == true else { throw TriggerFailure() }
            if !connected { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.enabled) }
            connected = true
            status = ""
        } catch { status = "Could not enable alerts. Check your sign-in and subscription." }
    }
    func disconnect(delete: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        stopLocal()
        do {
            if delete {
                _ = try await post("delete", JSONEncoder().encode(["confirm":true]))
                UserDefaults.standard.set(true, forKey: Self.deleted)
                linked = []
                UserDefaults.standard.removeObject(forKey: Self.signedIn)
                products = []
                active = false
            } else {
                _ = try await post("disconnect", Data("{}".utf8))
            }
            connected = false
            chatConnected = false
            status = delete ? "Brain MCP data deleted. Manage your subscription separately." : "Disconnected. Manage your subscription separately."
        } catch { status = "Local alerts stopped. Retry disconnect to revoke server access." }
    }
    func saved(_ part: DriveWatchUpdate) async {
        let since = UserDefaults.standard.double(forKey: Self.enabled)
        guard since > 0, part.started.timeIntervalSince1970 >= since, DriveTranscriptCopies.verifiedMode else { return }
        let item = Signal(session: part.id.uuidString.lowercased(), part: part.number, final: part.final)
        if !queue.contains(item) { queue.append(item) }
        await flush()
    }
    func flush() async {
        guard !sending, UserDefaults.standard.double(forKey: Self.enabled) > 0 else { return }
        guard DriveTranscriptCopies.verifiedMode else { queue = []; return }
        let current = generation
        sending = true
        defer { sending = false }
        while current == generation, let item = queue.first, DriveTranscriptCopies.verifiedMode {
            do {
                let response = try await post("signal", JSONEncoder().encode(item))
                guard response["ok"] as? Bool == true else { throw TriggerFailure() }
                if current == generation, queue.first == item { queue.removeFirst() }
            } catch {
                guard current == generation else { return }
                status = "Alerts pending. Check your subscription or connection."
                nextAttempt?.cancel()
                nextAttempt = Task { [weak self] in
                    do { try await Task.sleep(for:.seconds(60)) } catch { return }
                    await self?.flush()
                }
                return
            }
        }
    }
}

struct BrainTriggerView: View {
    @ObservedObject private var model = BrainTrigger.shared
    @AppStorage(DriveTranscriptCopies.pathKey) private var drivePath = ""
    private var driveReady: Bool { !drivePath.isEmpty && DriveTranscriptCopies.verifiedMode }
    @State private var consent = false
    @State private var plans = false
    @State private var disconnecting = false
    @State private var deleting = false
    @State private var choosingProvider = false

    private var state: String {
        if model.busy { return "Checking…" }
        if model.linked.isEmpty { return "Disconnected" }
        if !driveReady { return "Connect Google Drive" }
        if !model.active { return "Subscription required" }
        if !model.chatConnected { return "Connect ChatGPT" }
        return model.connected ? "Alerts on" : "Alerts off"
    }

    var body: some View {
        Section("Brain MCP") {
            Button { plans = true } label: {
                LabeledContent("Subscription", value: model.active ? "Active" : "View plans")
            }
            .accessibilityIdentifier("brain.mcp.subscription")
            .sheet(isPresented: $plans) { subscription }

            if model.linked.isEmpty {
                Button("Connect") { choosingProvider = true }
                    .accessibilityIdentifier("brain.mcp.connect")
                    .confirmationDialog("Connect Brain MCP", isPresented: $choosingProvider) {
                        Button("Sign in with Apple") { Task { await model.signIn("apple") } }
                        Button("Sign in with Google") { Task { await model.signIn("google") } }
                        Button("Cancel", role: .cancel) {}
                    } message: { Text("Use the same account as in ChatGPT.") }
            } else if !model.chatConnected {
                Link("Connect ChatGPT", destination: URL(string: "https://chatgpt.com/plugins")!)
                if model.isTestFlightAccount {
                    Text("Select I use TestFlight in ChatGPT.").font(.caption)
                }
            }
            if !model.linked.isEmpty && driveReady && model.active && !model.connected {
                Button("Enable Transcript Alerts") { consent = true }
            }
            LabeledContent("Status", value: state)
                .accessibilityIdentifier("brain.mcp.status")
            if !model.status.isEmpty { Text(model.status).font(.caption).foregroundStyle(.secondary) }
            if !model.linked.isEmpty || model.connected || model.chatConnected {
                Button("Disconnect", role: .destructive) { disconnecting = true }
                    .accessibilityIdentifier("brain.mcp.disconnect")
                    .confirmationDialog("Disconnect Brain MCP?", isPresented: $disconnecting, titleVisibility: .visible) {
                        Button("Disconnect", role: .destructive) {
                            Task {
                                if model.linked.isEmpty { await model.disconnect() }
                                else { await model.signOut() }
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This signs you out and disconnects ChatGPT on all devices. Your Drive files and subscription stay in place.")
                    }
            }
        }
        .disabled(model.busy)
        .task { await model.refresh() }
        .confirmationDialog("Send session IDs, timestamps of updates, phrase numbers and stop markers to Brain and connected assistants for new sessions on this device and its paired Watch? No audio or text is sent by this alert.", isPresented: $consent, titleVisibility: .visible) {
            Button("Allow Transcript Alerts") { Task { await model.enableAlerts() } }
        }
    }

    private var subscription: some View {
        NavigationStack {
            Form {
                Section("Subscription") {
                    if !model.active {
                        ForEach(model.products, id: \.id) { product in
                            let monthly = product.id.hasSuffix(".monthly")
                            let plan = monthly ? "Brain MCP Monthly" : "Brain MCP Yearly"
                            Button(plan + " · " + product.displayPrice + (monthly ? " / month" : " / year")) {
                                Task { await model.purchase(product) }
                            }
                        }
                        Text("Renews automatically until canceled. Buying a plan does not connect an assistant.").font(.footnote)
                    }
                    Button("Restore Purchases") { Task { await model.refresh(restore: true) } }
                    Link("Manage Subscription", destination: URL(string:"https://apps.apple.com/account/subscriptions")!)
                    Link("Privacy", destination: URL(string:"https://brain.dmdrll.com/privacy")!)
                    Link("Terms of Use", destination: URL(string:"https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                }
                Section("Brain MCP") {
                    Text("Alerts notify ChatGPT after Drive confirms a new transcript or update. Connect the same Google Drive account to ChatGPT to read files.")
                    Link("ChatGPT Plugin", destination: URL(string:"https://chatgpt.com/plugins/google-drive")!)
                    Link("Claude Connector", destination: URL(string:"https://claude.com/marketplace/plugins/google-drive")!)
                    Text(verbatim: "https://brain.dmdrll.com/mcp").font(.callout.monospaced()).textSelection(.enabled)
                    if !model.status.isEmpty { Text(model.status).font(.footnote) }
                    Button("Delete Brain MCP Data", role: .destructive) { deleting = true }
                        .confirmationDialog("Delete sign-in links, alerts and billing records? This keeps your Drive files and does not cancel your App Store subscription.", isPresented: $deleting, titleVisibility: .visible) {
                            Button("Delete Brain MCP Data", role: .destructive) { Task { await model.disconnect(delete: true) } }
                        }
                }
            }
            .formStyle(.grouped)
            .disabled(model.busy)
            .navigationTitle("Brain MCP")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { plans = false } } }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }
}
#endif
