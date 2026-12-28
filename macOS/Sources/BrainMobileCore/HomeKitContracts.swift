import CryptoKit
import Foundation

public enum HomeKitAuthorizationState: String, Codable, Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case restricted
    case unavailable
}

/// Stable HomeKit identifiers only. Display names and topology stay transient.
public struct HomeKitLightReference: Codable, Equatable, Hashable, Sendable {
    public let homeID: String
    public let roomID: String
    public let accessoryID: String
    public let serviceID: String

    public init(homeID: String, roomID: String, accessoryID: String, serviceID: String) {
        self.homeID = homeID
        self.roomID = roomID
        self.accessoryID = accessoryID
        self.serviceID = serviceID
    }
}

public struct HomeKitLightAllowlist: Codable, Equatable, Sendable {
    public let homeID: String
    public let roomID: String
    public let allowedLightServiceIDs: Set<String>

    public init(homeID: String, roomID: String, allowedLightServiceIDs: Set<String>) {
        self.homeID = homeID
        self.roomID = roomID
        self.allowedLightServiceIDs = allowedLightServiceIDs
    }

    public func contains(_ reference: HomeKitLightReference) -> Bool {
        reference.homeID == homeID && reference.roomID == roomID && allowedLightServiceIDs.contains(reference.serviceID)
    }
}

public struct HomeKitActionProposal: Codable, Equatable, Sendable {
    public let id: UUID
    public let target: HomeKitLightReference
    public let desiredPowerState: Bool
    public let observedPowerState: Bool
    public let observedAt: Date
    public let idempotencyKey: String

    public init(
        id: UUID = UUID(),
        target: HomeKitLightReference,
        desiredPowerState: Bool,
        observedPowerState: Bool,
        observedAt: Date,
        idempotencyKey: String
    ) {
        self.id = id
        self.target = target
        self.desiredPowerState = desiredPowerState
        self.observedPowerState = observedPowerState
        self.observedAt = observedAt
        self.idempotencyKey = idempotencyKey
    }
}

public struct HomeKitActionApproval: Equatable, Sendable {
    public let proposalID: UUID
    public let confirmedAt: Date

    public init(proposalID: UUID, confirmedAt: Date) {
        self.proposalID = proposalID
        self.confirmedAt = confirmedAt
    }
}

public enum HomeKitActionDecision: Equatable, Sendable {
    case confirmationRequired
    case approved
    case blocked(reason: HomeKitActionBlockReason)
}

public enum HomeKitActionBlockReason: String, Equatable, Sendable {
    case permissionDenied
    case notAllowlisted
    case staleObservedState
    case invalidTarget
    case invalidAction
    case duplicateDelivery
    case providerFailure
    case verificationFailed
}

public enum HomeKitActionPolicy {
    public static let observedStateValidity: TimeInterval = 30
    public static let approvalValidity: TimeInterval = 60

    public static func evaluate(
        proposal: HomeKitActionProposal,
        authorization: HomeKitAuthorizationState,
        allowlist: HomeKitLightAllowlist?,
        approval: HomeKitActionApproval?,
        now: Date
    ) -> HomeKitActionDecision {
        guard authorization == .authorized else { return .blocked(reason: .permissionDenied) }
        guard proposal.desiredPowerState,
              proposal.target.homeID.isEmpty == false,
              proposal.target.roomID.isEmpty == false,
              proposal.target.serviceID.isEmpty == false else {
            return .blocked(reason: .invalidAction)
        }
        guard allowlist?.contains(proposal.target) == true else {
            return .blocked(reason: .notAllowlisted)
        }
        guard now.timeIntervalSince(proposal.observedAt) >= 0,
              now.timeIntervalSince(proposal.observedAt) <= observedStateValidity else {
            return .blocked(reason: .staleObservedState)
        }
        guard let approval,
              approval.proposalID == proposal.id,
              now.timeIntervalSince(approval.confirmedAt) >= 0,
              now.timeIntervalSince(approval.confirmedAt) <= approvalValidity else {
            return .confirmationRequired
        }
        return .approved
    }

    public static func idempotencyKey(for target: HomeKitLightReference, desiredPowerState: Bool) -> String {
        let input = [target.homeID, target.roomID, target.accessoryID, target.serviceID, desiredPowerState ? "on" : "off"].joined(separator: ":")
        let digest = SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
        return "homekit-action:" + digest
    }
}

public struct HomeKitActionLedger: Codable, Equatable, Sendable {
    public private(set) var completedIdempotencyKeys: Set<String> = []

    public init() {}

    public func isCompleted(_ key: String) -> Bool {
        completedIdempotencyKeys.contains(key)
    }

    public mutating func complete(_ key: String) -> Bool {
        guard !completedIdempotencyKeys.contains(key) else { return false }
        completedIdempotencyKeys.insert(key)
        return true
    }
}
