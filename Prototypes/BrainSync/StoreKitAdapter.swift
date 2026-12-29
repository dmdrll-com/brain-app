#if BRAIN_SYNC_LAB && BRAIN_STOREKIT_SANDBOX
import StoreKit
import Foundation

// Not connected to the lab UI. A transaction is finished only after durable server acknowledgement.
@MainActor
struct StoreKitAdapter {
    enum Problem: Error { case unexpectedTransaction, unverified }
    static let identifiers = ["brain.sync.monthly", "brain.sync.yearly"]
    let account: UUID
    let submitVerifiedJWS: (String) async throws -> Void

    func products() async throws -> [Product] {
        try await Product.products(for: Self.identifiers)
    }

    func accept(_ result: VerificationResult<Transaction>) async throws {
        guard case .verified(let transaction) = result else { throw Problem.unverified }
        guard transaction.environment == .sandbox, transaction.appAccountToken == account,
              Self.identifiers.contains(transaction.productID) else { throw Problem.unexpectedTransaction }
        try await submitVerifiedJWS(result.jwsRepresentation)
        await transaction.finish()
    }

    func buy(_ product: Product) async throws -> Bool {
        guard Self.identifiers.contains(product.id) else { throw Problem.unexpectedTransaction }
        switch try await product.purchase(options: [.appAccountToken(account)]) {
        case .success(let result): try await accept(result); return true
        case .pending, .userCancelled: return false
        @unknown default: return false
        }
    }

    func restore() async throws {
        try await AppStore.sync()
        for await result in Transaction.currentEntitlements { try await accept(result) }
    }

    func observe(onError: (Error) -> Void) async {
        for await result in Transaction.updates {
            do { try await accept(result) } catch { onError(error) }
        }
    }
}
#endif
