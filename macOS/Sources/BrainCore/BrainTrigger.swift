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
    @Published var code = ""
    @Published var active = false
    @Published var busy = false
    @Published private(set) var loginOptions: [String] = []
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
        code = ""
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
        if paid { await loadIdentity() }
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
            if restore { try await AppStore.sync() }
            if !restore && UserDefaults.standard.bool(forKey: Self.deleted) {
                status = "Brain MCP data deleted. Use Restore Purchases to reconnect."
                return
            }
            products = try await Product.products(for: Self.ids).sorted { $0.price < $1.price }
            for await result in StoreKit.Transaction.currentEntitlements where Self.ids.contains(result.unsafePayloadValue.productID) {
                try await verify(result)
                status = active ? "Subscription active" : "Subscription inactive"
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
        let result = try? await post("identity/status", Data("{}".utf8))
        loginOptions = (result?["available"] as? [String] ?? []).filter { ["apple", "google"].contains($0) }
        linked = result?["linked"] as? [String] ?? []
    }

    func signIn(_ provider: String) async {
        guard active, !busy, loginOptions.contains(provider) else { return }
        busy = true
        defer { busy = false }
        do {
            let state = try DriveOAuth.random(), verifier = try DriveOAuth.random()
            let challenge = DriveOAuth.base64(Data(SHA256.hash(data: Data(verifier.utf8))))
            let result = try await post("identity/start", JSONEncoder().encode([
                "provider": provider, "state": state, "challenge": challenge
            ]))
            guard let ticket = result["ticket"] as? String else { throw TriggerFailure() }
            let reply = try await DriveLogin().signInToBrain(ticket: ticket, state: state)
            let finish = try await post("identity/finish", JSONEncoder().encode(["code": reply, "verifier": verifier]))
            guard finish["provider"] as? String == provider else { throw TriggerFailure() }
            await loadIdentity()
            status = "Signed in. Allow alerts separately to connect ChatGPT."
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
            status = "Signed out. Drive export is unchanged."
        } catch { status = "Alerts stopped here. Retry sign out to revoke access on the server." }
    }

    func pair() async {
        guard !busy, active, DriveTranscriptCopies.verifiedMode else { return }
        busy = true
        defer { busy = false }
        do {
            let useCode = linked.isEmpty
            let reply = try await post(useCode ? "pair" : "identity/enable", JSONEncoder().encode(["consent":true]))
            let value = reply["code"] as? String ?? ""
            guard useCode ? !value.isEmpty : reply["enabled"] as? Bool == true else { throw TriggerFailure() }
            code = value
            connected = true
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.enabled)
            if !useCode {
                status = "Alerts enabled. Sign in to Brain in ChatGPT and ask Dot to monitor new transcripts and updates."
                return
            }
            Task {
                try? await Task.sleep(for: .seconds(300))
                if code == value { code = "" }
            }
        } catch { status = "Could not create a pairing code." }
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
                products = []
                active = false
            } else {
                _ = try await post("disconnect", Data("{}".utf8))
            }
            connected = false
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
    @State private var deleting = false
    @State private var loggingOut = false
    var body: some View {
        Form {
            Section("Read transcripts in Google Drive") {
                Text("Connect the same Google Drive account you use in Brain. Reading files on request is free in Brain.")
                Link("ChatGPT Plugin", destination: URL(string:"https://chatgpt.com/plugins/google-drive")!)
                Link("Claude Connector", destination: URL(string:"https://claude.com/marketplace/plugins/google-drive")!)
            }
            Section("Automatic alerts for ChatGPT") {
                Text("Brain sends an alert after Google Drive confirms each update. Watch sends phrases through iPhone. iPhone and Mac send one update after Stop.")
                if !driveReady {
                    Text("Connect Brain to Google Drive to enable alerts.")
                    if drivePath.isEmpty { DriveLoginButton(reconnecting:false) }
                }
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
                if !model.status.isEmpty { Text(model.status).font(.footnote) }
            }
            .disabled(model.busy)
            if model.active && (!model.loginOptions.isEmpty || !model.linked.isEmpty) {
                Section("Brain MCP account") {
                    Text("Use the same account when you connect Brain in ChatGPT. Signing in does not share files.")
                    ForEach(model.loginOptions, id: \.self) { provider in
                        let label = provider == "apple" ? "Apple" : "Google"
                        if model.linked.contains(provider) {
                            Label("Signed in with " + label, systemImage: "checkmark.circle")
                        } else {
                            Button("Sign in with " + label) { Task { await model.signIn(provider) } }
                        }
                    }
                    if !model.linked.isEmpty {
                        Button("Sign Out of Brain MCP", role: .destructive) { loggingOut = true }
                            .confirmationDialog("Unlink sign-ins and disconnect ChatGPT on all devices? Drive files and your subscription stay in place.", isPresented: $loggingOut, titleVisibility: .visible) {
                                Button("Sign Out", role: .destructive) { Task { await model.signOut() } }
                            }
                    }
                }.disabled(model.busy)
            }
            Section("Connect Brain MCP to ChatGPT") {
                Text("In ChatGPT Plugins, choose + → Add custom MCP server. Use the address below and select OAuth. Sign in or enter a pairing code only on brain.dmdrll.com.")
                Text(verbatim: "https://brain.dmdrll.com/mcp")
                    .font(.callout.monospaced()).textSelection(.enabled)
                Link("Open ChatGPT Plugins", destination: URL(string:"https://chatgpt.com/plugins")!)
                if model.active && driveReady {
                    if !model.linked.isEmpty && model.isTestFlightAccount {
                        Text("Select I use TestFlight when signing in from ChatGPT.")
                    }
                    Button(model.linked.isEmpty ? "Create Pairing Code" : "Enable Transcript Alerts") { consent = true }
                    if !model.code.isEmpty {
                        Text(model.code).font(.body.monospaced()).textSelection(.enabled).privacySensitive()
                        Text("Enter this code only on the Brain page opened from ChatGPT within five minutes. Connect the same Google Drive account to ChatGPT and request transcript alerts.").font(.footnote)
                    }
                }
                if model.connected { Button("Disconnect All Assistants", role: .destructive) { Task { await model.disconnect() } } }
            }
            .disabled(model.busy)
            Section {
                Button("Delete Brain MCP Data", role: .destructive) { deleting = true }
                    .disabled(model.busy)
                    .confirmationDialog("Delete sign-in links, pairing, alert and billing records from Brain? This does not cancel your App Store subscription or delete Drive files. Restoring purchases can recreate billing records.", isPresented: $deleting, titleVisibility: .visible) {
                        Button("Delete Brain MCP Data", role: .destructive) { Task { await model.disconnect(delete: true) } }
                    }
                Link("Privacy", destination: URL(string:"https://brain.dmdrll.com/privacy")!)
                Link("Terms of Use", destination: URL(string:"https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Brain MCP")
        .task { await model.refresh() }
        .confirmationDialog("Send session IDs, timestamps of updates, phrase numbers and stop markers to Brain and connected assistants for new sessions on this device and its paired Watch? No audio or text is sent by this alert.", isPresented: $consent, titleVisibility: .visible) {
            Button("Allow Transcript Alerts") { Task { await model.pair() } }
        }
    }
}
#endif
