#if os(iOS) || os(macOS)
import Foundation
import CryptoKit
import Security
import StoreKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

enum BrainPlan {
    // A second device can have a different Keychain key. Only a verified
    // Brain sign-in can identify its original StoreKit account on the server.
    static func purchaseAccount(local: UUID, linked: Bool, server: String?) -> UUID? {
        guard linked else { return local }
        return server.flatMap(UUID.init(uuidString:))
    }

    static func canQuote(store: String?, currency: String) -> Bool {
        guard let store else { return false }
        return store != "USA" || currency == "USD"
    }

    static func label(active: Bool, checked: Bool, checking: Bool, sandbox: Bool) -> String {
        if active { return sandbox ? "Active · TestFlight" : "Active" }
        if checking { return "Checking…" }
        return checked ? "Not active" : "Could not verify"
    }
}

#if os(iOS)
@MainActor private final class AlertDeliveryTime {
    private var task = UIBackgroundTaskIdentifier.invalid
    init() {
        task = UIApplication.shared.beginBackgroundTask(withName: "Deliver Brain alerts") { [weak self] in
            self?.finish()
        }
    }
    func finish() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}
#endif

private struct TriggerHTTP: Error { let code: Int }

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
    @Published private var localExpiry: Date?
    private var purchaseOwner: UUID?
    var hasStorePlan: Bool { (localExpiry ?? .distantPast) > Date() }
    @Published private(set) var store: String?
    @Published private(set) var checked = false
    @Published private(set) var identityChecked = false
    @Published private(set) var validUntil: Date?
    @Published private(set) var pendingAlerts = 0
    @Published private(set) var checking = true
    var planLabel: String {
        BrainPlan.label(active: active || hasStorePlan, checked: checked, checking: checking, sandbox: sandbox)
    }
    private var storefrontListener: Task<Void, Never>?
    private var failures = 0
    @Published var busy = false
    @Published private(set) var chatConnected = false
    let loginOptions = ["apple", "google"]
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
        nextAttempt = nil
        failures = 0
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
    struct Signal: Codable, Equatable, Sendable {
        let session: String
        let part: Int
        let final: Bool

        static func encodeBatch(_ prefix: [Signal]) throws -> Data {
            guard let first = prefix.first, prefix.count <= 8 else { throw TriggerFailure() }
            if prefix.count == 1 { return try JSONEncoder().encode(first) }
            return try JSONEncoder().encode(prefix)
        }
    }
    private var queue: [Signal] {
        get { (try? JSONDecoder().decode([Signal].self, from: UserDefaults.standard.data(forKey: Self.pending) ?? Data())) ?? [] }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: Self.pending)
            pendingAlerts = newValue.count
        }
    }

    // StoreKit supplies signed entitlements even when the user hasn't connected
    // ChatGPT. A purchase never implies consent to send metadata to an assistant.
    static func streamThrough() async -> Date? {
        for await entitlement in StoreKit.Transaction.currentEntitlements {
            guard case .verified(let tx) = entitlement, ids.contains(tx.productID),
                  tx.revocationDate == nil, !tx.isUpgraded else { continue }
            if let expiry = await streamExpiry(tx) { return expiry }
        }
        return nil
    }

    private static func streamExpiry(_ tx: StoreKit.Transaction) async -> Date? {
        guard tx.revocationDate == nil, !tx.isUpgraded else { return nil }
        if let expiry = tx.expirationDate, expiry > Date() { return expiry }
        if let status = await tx.subscriptionStatus, status.state == .inGracePeriod,
           case .verified(let renewal) = status.renewalInfo,
           let grace = renewal.gracePeriodExpirationDate, grace > Date() { return grace }
        return nil
    }

    func observe() {
        guard listener == nil else { return }
        storefrontListener = Task {
            for await _ in Storefront.updates { await self.reloadProducts() }
        }
        listener = Task {
            for await result in StoreKit.Transaction.updates where Self.ids.contains(result.unsafePayloadValue.productID) {
                if case .verified(let tx) = result, tx.revocationDate != nil {
                    NotificationCenter.default.post(name: DriveTranscriptCopies.watchRevocation, object: nil)
                }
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
        // Return the Drive grant even if MCP is slow. WatchConnectivity
        // has a five-second reply window for the whole handshake.
        switch path {
        case "watch-lease": request.timeoutInterval = 2
        case "signal": request.timeoutInterval = 5
        default: request.timeoutInterval = 20
        }
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + (try TriggerKey()).bearer, forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TriggerFailure() }
        guard (200..<300).contains(http.statusCode) else { throw TriggerHTTP(code: http.statusCode) }
        guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw TriggerFailure() }
        return result
    }
    private func verify(_ result: VerificationResult<StoreKit.Transaction>) async throws {
        guard case .verified(let tx) = result, Self.ids.contains(tx.productID),
              let owner = tx.appAccountToken else { throw TriggerFailure() }
        let test = tx.environment == .sandbox
        localExpiry = await Self.streamExpiry(tx)
        if owner != (try TriggerKey().account) {
            guard test == sandbox, await loadIdentity(), !linked.isEmpty,
                  purchaseOwner == owner else {
                throw TriggerHTTP(code: 409)
            }
        }
        let data = try JSONEncoder().encode(["signedTransaction":result.jwsRepresentation])
        let reply = try await post("receipt", data, test:test)
        if test != sandbox { stopLocal() }
        UserDefaults.standard.set(test,forKey:Self.sandboxKey)
        guard let paid = reply["active"] as? Bool else { throw TriggerFailure() }
        active = paid
        checked = true
        validUntil = paid ? tx.expirationDate : nil
        await loadIdentity()
        if reply["enabled"] as? Bool == false { stopLocal() }
        UserDefaults.standard.removeObject(forKey: Self.deleted)
        if !paid { queue = [] }
        await tx.finish()
        if paid { requestFlush() }
    }
    private func reloadProducts() async {
        let current = await Storefront.current?.countryCode
        store = current
        products = []
        let plans = try? await Product.products(for: Self.ids)
        guard store == current else { return }
        products = (plans ?? []).filter {
            BrainPlan.canQuote(store: current, currency: $0.priceFormatStyle.currencyCode)
        }.sorted { $0.price < $1.price }
    }

    func refresh(restore: Bool = false) async {
        guard !busy else { return }
        busy = true
        checking = true
        defer { busy = false; checking = false }
        status = ""
        if !restore && UserDefaults.standard.bool(forKey: Self.deleted) {
            status = "Brain MCP data deleted. Use Restore Purchases to reconnect."
            return
        }
        if restore {
            do { try await AppStore.sync() }
            catch { status = "Restore did not finish. Check your App Store account." }
        }
        if let expiry = validUntil, expiry <= Date() { active = false; checked = false }
        // Resolve the signed App Store environment independently of product prices.
        // A stale or absent local sign-in flag must not hide a linked account.
        do { try await chooseLoginEnvironment() }
        catch {
            guard UserDefaults.standard.object(forKey: Self.sandboxKey) != nil else {
                status = "Could not verify the App Store environment. Check your connection."
                return
            }
        }
        let lookup = Task { await self.loadIdentity() }
        let pricing = Task { await self.reloadProducts() }
        var entitlement: VerificationResult<StoreKit.Transaction>?
        for await result in StoreKit.Transaction.currentEntitlements where Self.ids.contains(result.unsafePayloadValue.productID) {
            entitlement = result
            break
        }
        let received = await lookup.value
        localExpiry = nil
        if let entitlement {
            do { try await verify(entitlement) }
            catch let error as TriggerHTTP where error.code == 409 {
                checked = false
                status = "Sign in to Brain MCP on the device you subscribed on, then use the same sign-in here and restore purchases."
            } catch {
                if !active { checked = false }
                status = active ? "Subscription active. Could not refresh the App Store receipt."
                                : "Purchase found. Verification pending. Try Restore Purchases."
            }
        } else if !received {
            if !active { checked = false }
            status = "Could not reach Brain MCP. Your Drive settings are unchanged."
        } else if restore && !active { status = "No active subscription found." }
        await pricing.value
    }
    func purchase(_ product: Product) async {
        guard !busy, !active, !hasStorePlan, checked, Self.ids.contains(product.id) else { return }
        busy = true
        defer { busy = false }
        guard let current = await Storefront.current, current.countryCode == store,
              BrainPlan.canQuote(store: store, currency: product.priceFormatStyle.currencyCode) else {
            await reloadProducts()
            return
        }
        do {
            guard await loadIdentity(), !active, let owner = purchaseOwner else {
                if !active { status = "Could not verify your account. Refresh before subscribing." }
                return
            }
            switch try await product.purchase(options: [.appAccountToken(owner)]) {
            case .success(let result): try await verify(result)
            case .pending: status = "Purchase pending."
            case .userCancelled: break
            @unknown default: break
            }
        } catch { status = "Purchase not verified. Try Restore Purchases." }
    }
    @discardableResult private func loadIdentity() async -> Bool {
        let realm = sandbox
        guard let result = try? await post("identity/status", Data("{}".utf8)),
              let providers = result["linked"] as? [String], sandbox == realm else { return false }
        identityChecked = true
        chatConnected = result["chatConnected"] as? Bool == true
        linked = loginOptions.filter(providers.contains)
        guard let local = try? TriggerKey().account else { return false }
        purchaseOwner = BrainPlan.purchaseAccount(local: local, linked: !linked.isEmpty,
                                                  server: result["purchaseAccount"] as? String)
        if let paid = result["active"] as? Bool {
            active = paid
            checked = true
            validUntil = (result["expiresAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        }
        if result["enabled"] as? Bool == false, connected { stopLocal() }
        return true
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
            identityChecked = false
        }
        UserDefaults.standard.set(test, forKey: Self.sandboxKey)
    }

    func signIn(_ provider: String) async {
        guard !busy, loginOptions.contains(provider), !linked.contains(provider) else { return }
        busy = true
        defer { busy = false }
        do {
            if !identityChecked {
                try await chooseLoginEnvironment()
                if await loadIdentity(), linked.contains(provider) { status = ""; return }
            }
            status = provider == "google" ? "Opening Google…" : "Opening Apple…"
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
            var credentials = ["code": reply, "verifier": verifier]
            // A restored purchase must not silently create a second account
            // when the original device hasn't linked its Brain sign-in yet.
            for await result in StoreKit.Transaction.currentEntitlements {
                guard case .verified(let tx) = result, Self.ids.contains(tx.productID),
                      (tx.environment == .sandbox) == sandbox, let owner = tx.appAccountToken,
                      owner != (try TriggerKey().account), await Self.streamExpiry(tx) != nil else { continue }
                credentials["expectedOwner"] = owner.uuidString.lowercased()
                break
            }
            let finish = try await post("identity/finish", JSONEncoder().encode(credentials))
            guard finish["provider"] as? String == provider else { throw TriggerFailure() }
            identityChecked = true
            linked = [provider]
            UserDefaults.standard.removeObject(forKey: Self.deleted)
            await loadIdentity()
            status = ""
            if !active || hasStorePlan {
                for await tx in StoreKit.Transaction.currentEntitlements where Self.ids.contains(tx.unsafePayloadValue.productID) {
                    do { try await verify(tx) }
                    catch { status = "Sign-in complete. Check your subscription with Restore Purchases." }
                    break
                }
            }
        } catch {
            // An OAuth finish response may be lost after the single-use code
            // was redeemed. Reconcile via the authenticated device before retrying.
            if await loadIdentity(), linked.contains(provider) { status = ""; return }
            switch (error as? TriggerHTTP)?.code {
            case 409: status = "Sign in on the device you subscribed on first. Use that same Brain MCP sign-in here."
            case 403: status = "Sign-in expired or was declined. Start a new sign-in."
            case 429: status = "Too many requests. Try again in a minute."
            default: status = "Could not reach Brain MCP. Check your connection and try again."
            }
        }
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
    #if os(iOS)
    public static func authorizeWatch(_ grant: WatchDriveGrant) async -> WatchDriveGrant {
        let since = UserDefaults.standard.double(forKey: enabled)
        guard since > 0, grant.started.timeIntervalSince1970 >= since, shared.connected,
              DriveTranscriptCopies.shared.valid(grant) else { return grant }
        let realm = shared.sandbox, epoch = shared.generation
        let binding = DriveOAuth.base64(Data(SHA256.hash(data: Data(grant.session.uuidString.lowercased().utf8))))
        let body = try? JSONEncoder().encode(["binding": binding])
        guard let body, let reply = try? await shared.post("watch-lease", body, test: realm),
              epoch == shared.generation, realm == shared.sandbox, shared.connected,
              let key = reply["key"] as? String, key.hasPrefix("w."), key.utf8.count == 45 else { return grant }
        var result = grant
        result.signalKey = key
        result.sandbox = realm
        return result
    }
    #endif

    func saved(_ part: DriveWatchUpdate) async {
        let since = UserDefaults.standard.double(forKey: Self.enabled)
        guard since > 0, part.started.timeIntervalSince1970 >= since, DriveTranscriptCopies.verifiedMode else { return }
        let item = Signal(session: part.id.uuidString.lowercased(), part: part.number, final: part.final)
        if !queue.contains(item) { queue.append(item) }
        requestFlush()
    }

    private func requestFlush() {
        guard !sending, nextAttempt == nil else { return }
        Task { await self.flush() }
    }

    func flush() async {
        guard !sending, UserDefaults.standard.double(forKey: Self.enabled) > 0 else { return }
        guard DriveTranscriptCopies.verifiedMode else { queue = []; return }
        nextAttempt?.cancel()
        nextAttempt = nil
        pendingAlerts = queue.count
        guard pendingAlerts > 0 else { return }
        let current = generation
        sending = true
        defer {
            sending = false
            if generation != current, !queue.isEmpty { requestFlush() }
        }
        // Keep the upload pipeline independent of webhook latency. The durable
        // prefix is removed only after the server accepted the complete batch.
        #if os(iOS)
        let background = AlertDeliveryTime()
        defer { background.finish() }
        #endif
        while current == generation, !queue.isEmpty, DriveTranscriptCopies.verifiedMode {
            let batch = Array(queue.prefix(8))
            do {
                let data = try Signal.encodeBatch(batch)
                let response = try await post("signal", data)
                guard response["ok"] as? Bool == true else { throw TriggerFailure() }
                guard current == generation, queue.starts(with: batch) else { return }
                queue.removeFirst(batch.count)
                failures = 0
            } catch {
                guard current == generation else { return }
                let http = (error as? TriggerHTTP)?.code
                let delay = http == 429 || http == 403 || http == 401 ? 60 : min(60, 2 << min(failures, 5))
                failures += 1
                nextAttempt = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    self?.nextAttempt = nil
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
    @State private var choosingProvider = false
    @State private var consent = false
    @State private var plans = false
    @State private var disconnecting = false
    @State private var deleting = false
    @Environment(\.scenePhase) private var phase

    private var state: String {
        if model.checking && !model.identityChecked { return "Checking…" }
        if !model.identityChecked { return "Could not verify" }
        if model.linked.isEmpty { return "Signed out" }
        if !driveReady { return "Connect Google Drive" }
        if !model.checked { return "Check subscription" }
        if !model.active { return "Subscription required" }
        if !model.chatConnected { return "Connect ChatGPT" }
        if !model.connected { return "Alerts off" }
        return model.pendingAlerts > 0 ? "Sending · \(model.pendingAlerts) queued" : "Alerts on"
    }

    var body: some View {
        Section("Brain MCP") {
            Button { plans = true } label: {
                LabeledContent("Subscription") { Text(LocalizedStringKey(model.planLabel)) }
            }
            .accessibilityIdentifier("brain.mcp.subscription")
            .sheet(isPresented: $plans) { subscription }

            if !model.linked.isEmpty {
                LabeledContent("Signed in with", value: model.linked.map {
                    $0 == "google" ? "Google" : "Apple"
                }.joined(separator: ", "))
                LabeledContent("ChatGPT") { Text(model.chatConnected ? "Connected" : "Not connected") }
            } else if model.identityChecked {
                if choosingProvider {
                    Button("Sign in with Apple") {
                        choosingProvider = false
                        Task { await model.signIn("apple") }
                    }
                    Button("Sign in with Google") {
                        choosingProvider = false
                        Task { await model.signIn("google") }
                    }
                    Button("Cancel") { choosingProvider = false }
                } else {
                    Button("Connect Brain MCP") { choosingProvider = true }
                        .accessibilityIdentifier("brain.mcp.connect")
                        .disabled(model.busy)
                }
            } else if !model.checking {
                Button("Check Connection") { Task { await model.refresh() } }
            }
            if !model.linked.isEmpty && !model.chatConnected {
                Link("Connect ChatGPT", destination: URL(string: "https://chatgpt.com/plugins")!)
                if model.isTestFlightAccount {
                    Text("Select I use TestFlight in ChatGPT.").font(.caption)
                }
            }
            if !model.linked.isEmpty && driveReady && model.active && !model.connected {
                Button("Enable Transcript Alerts") { consent = true }
            }
            LabeledContent("Status") { Text(LocalizedStringKey(state)) }
                .accessibilityIdentifier("brain.mcp.status")
            if !model.status.isEmpty { Text(model.status).font(.caption).foregroundStyle(.secondary) }
            if !model.linked.isEmpty || (model.connected && !model.identityChecked) {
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
        .disabled(model.busy && !model.checking)
        .task { await model.refresh() }
        .onChange(of: phase) { _, phase in
            if phase == .active && !model.busy { Task { await model.refresh() } }
        }
        .confirmationDialog("Enable transcript alerts?", isPresented: $consent, titleVisibility: .visible) {
            Button("Allow Transcript Alerts") { Task { await model.enableAlerts() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            #if os(iOS)
            Text("For new iPhone, iPad and paired Watch sessions, Brain and connected assistants receive a session ID, update time, part number and end flag after Google Drive confirms the save. Alerts contain no audio or transcript text.")
            #else
            Text("For new sessions on this Mac, Brain and connected assistants receive a session ID, update time, part number and end flag after Google Drive confirms the save. Alerts contain no audio or transcript text.")
            #endif
        }
    }

    private var subscription: some View {
        NavigationStack {
            Form {
                Section("Transcription Stream MCP") {
                    Text("Stream Watch text to one Google Drive file and trigger ChatGPT as you speak. On-device transcription and uploads after Stop are free.").font(.callout)
                    LabeledContent("Status") { Text(LocalizedStringKey(model.planLabel)) }
                    if model.active, let date = model.validUntil {
                        LabeledContent("Access through", value: date.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let store = model.store {
                        LabeledContent("App Store", value: store == "USA" ? "United States" : store)
                    }
                    if model.isTestFlightAccount {
                        Text("TestFlight purchases are free. Apple’s test store may show a different currency.").font(.footnote)
                    }
                    Text("One subscription covers iPhone, Apple Watch and Mac. Use the same App Store account and Brain MCP sign-in on both devices.").font(.footnote)
                    if !model.active && !model.hasStorePlan && model.checked && !model.checking {
                        if model.products.isEmpty {
                            Text("Prices unavailable for this App Store. Check your Media & Purchases account and refresh.")
                        }
                        ForEach(model.products, id: \.id) { product in
                            let monthly = product.id.hasSuffix(".monthly")
                            let plan = monthly ? String(localized: "Monthly") : String(localized: "Yearly")
                            Button(plan + " · " + product.displayPrice + (monthly ? String(localized: " / month") : String(localized: " / year"))) {
                                Task { await model.purchase(product) }
                            }
                        }
                        if !model.products.isEmpty {
                            Text("Renews automatically until canceled. Buying a plan does not connect an assistant.").font(.footnote)
                        }
                    }
                    if !model.status.isEmpty { Text(model.status).font(.footnote) }
                    Button("Refresh Status and Prices") { Task { await model.refresh() } }
                    Button("Restore Purchases") { Task { await model.refresh(restore: true) } }
                    Link("Manage Subscription", destination: URL(string:"https://apps.apple.com/account/subscriptions")!)
                    Link("Privacy", destination: URL(string:"https://brain.dmdrll.com/privacy")!)
                    Link("Terms of Use", destination: URL(string:"https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                }
                Section("Brain MCP") {
                    Text("In one Apple Watch test, the first seven alerts reached Dot 4–8 seconds after each phrase. The eighth took 2 minutes 54 seconds. Delays can be longer.").font(.footnote)
                    Text("Brain MCP alerts ChatGPT when Google Drive confirms a new transcript or update. To let ChatGPT read the text, connect the same Drive account in ChatGPT.")
                    Link("Google Drive for ChatGPT", destination: URL(string:"https://chatgpt.com/plugins/google-drive")!)
                    Link("Google Drive for Claude", destination: URL(string:"https://claude.com/marketplace/plugins/google-drive")!)
                    Text(verbatim: "https://brain.dmdrll.com/mcp").font(.callout.monospaced()).textSelection(.enabled)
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
