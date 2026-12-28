import Foundation

public enum HomeIntegrationSource: String, Codable, CaseIterable, Sendable {
    case homeKit
    case homeAssistant
}

public enum HomeEntityKind: String, Codable, CaseIterable, Sendable {
    case sensor
    case light
    case switchDevice
    case scene
    case climate
    case lock
    case door
    case garageDoor
    case alarm
    case camera
    case unknown
}

public struct HomeEntityReference: Codable, Equatable, Hashable, Sendable {
    public let source: HomeIntegrationSource
    public let stableID: String
    public let kind: HomeEntityKind
    public let displayName: String
    public let areaName: String?

    public init(
        source: HomeIntegrationSource,
        stableID: String,
        kind: HomeEntityKind,
        displayName: String,
        areaName: String? = nil
    ) {
        self.source = source
        self.stableID = stableID
        self.kind = kind
        self.displayName = displayName
        self.areaName = areaName
    }
}

public enum HomeAction: Codable, Equatable, Sendable {
    case readState
    case setPower(Bool)
    case setBrightness(percent: Int)
    case setTemperatureCelsius(Double)
    case runScene
    case lock
    case unlock
    case open
    case close
    case arm
    case disarm
    case setCameraStreaming(Bool)
}

public enum HomeActionRisk: String, Codable, Equatable, Comparable, Sendable {
    case readOnly
    case low
    case sensitive
    case critical

    public static func < (lhs: HomeActionRisk, rhs: HomeActionRisk) -> Bool {
        let order: [HomeActionRisk] = [.readOnly, .low, .sensitive, .critical]
        return order.firstIndex(of: lhs)! < order.firstIndex(of: rhs)!
    }
}

public struct HomeActionProposal: Codable, Equatable, Sendable {
    public let id: UUID
    public let target: HomeEntityReference
    public let action: HomeAction
    public let createdAt: Date
    public let observedStateFingerprint: String?
    public let idempotencyKey: String

    public init(
        id: UUID = UUID(),
        target: HomeEntityReference,
        action: HomeAction,
        createdAt: Date = Date(),
        observedStateFingerprint: String? = nil,
        idempotencyKey: String
    ) {
        self.id = id
        self.target = target
        self.action = action
        self.createdAt = createdAt
        self.observedStateFingerprint = observedStateFingerprint
        self.idempotencyKey = idempotencyKey
    }
}

public enum HomeActionPolicyDecision: Equatable, Sendable {
    case allowedRead
    case confirmationRequired(risk: HomeActionRisk)
    case freshExplicitApprovalRequired(risk: HomeActionRisk)
    case approved(risk: HomeActionRisk, stateVerificationRequired: Bool)
    case blocked(reason: HomeActionPolicyBlockReason)
}

public enum HomeActionPolicyBlockReason: String, Equatable, Sendable {
    case invalidTarget
    case invalidActionForEntity
    case invalidValue
    case staleOrMissingObservedState
}

public struct HomeActionApproval: Equatable, Sendable {
    public let proposalID: UUID
    public let confirmedAt: Date

    public init(proposalID: UUID, confirmedAt: Date) {
        self.proposalID = proposalID
        self.confirmedAt = confirmedAt
    }
}

public struct HomeActionPolicyContext: Equatable, Sendable {
    public let evaluatedAt: Date
    public let approval: HomeActionApproval?

    public init(evaluatedAt: Date = Date(), approval: HomeActionApproval? = nil) {
        self.evaluatedAt = evaluatedAt
        self.approval = approval
    }
}

public enum HomeActionPolicy {
    public static let approvalValidity: TimeInterval = 60

    public static func evaluate(
        _ proposal: HomeActionProposal,
        context: HomeActionPolicyContext = .init()
    ) -> HomeActionPolicyDecision {
        guard !proposal.target.stableID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !proposal.target.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !proposal.idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .blocked(reason: .invalidTarget)
        }

        guard isValid(proposal.action, for: proposal.target.kind) else {
            return .blocked(reason: .invalidActionForEntity)
        }
        guard hasValidValue(proposal.action) else {
            return .blocked(reason: .invalidValue)
        }

        let risk = risk(for: proposal.action)
        if risk == .readOnly {
            return .allowedRead
        }

        guard proposal.observedStateFingerprint?.isEmpty == false else {
            return .blocked(reason: .staleOrMissingObservedState)
        }

        if hasFreshApproval(for: proposal, context: context) {
            return .approved(risk: risk, stateVerificationRequired: true)
        }

        switch risk {
        case .low, .sensitive:
            return .confirmationRequired(risk: risk)
        case .critical:
            return .freshExplicitApprovalRequired(risk: risk)
        case .readOnly:
            return .allowedRead
        }
    }

    public static func risk(for action: HomeAction) -> HomeActionRisk {
        switch action {
        case .readState:
            return .readOnly
        case .setPower, .setBrightness, .runScene:
            return .low
        case .setTemperatureCelsius, .lock, .close, .arm:
            return .sensitive
        case .unlock, .open, .disarm, .setCameraStreaming:
            return .critical
        }
    }

    private static func isValid(_ action: HomeAction, for kind: HomeEntityKind) -> Bool {
        switch action {
        case .readState:
            return kind != .unknown
        case .setPower:
            return kind == .light || kind == .switchDevice
        case .setBrightness:
            return kind == .light
        case .setTemperatureCelsius:
            return kind == .climate
        case .runScene:
            return kind == .scene
        case .lock, .unlock:
            return kind == .lock
        case .open, .close:
            return kind == .door || kind == .garageDoor
        case .arm, .disarm:
            return kind == .alarm
        case .setCameraStreaming:
            return kind == .camera
        }
    }

    private static func hasValidValue(_ action: HomeAction) -> Bool {
        switch action {
        case let .setBrightness(percent):
            return (0...100).contains(percent)
        case let .setTemperatureCelsius(value):
            return value.isFinite && (-50...60).contains(value)
        default:
            return true
        }
    }

    private static func hasFreshApproval(
        for proposal: HomeActionProposal,
        context: HomeActionPolicyContext
    ) -> Bool {
        guard let approval = context.approval,
              approval.proposalID == proposal.id else {
            return false
        }
        let age = context.evaluatedAt.timeIntervalSince(approval.confirmedAt)
        return (0...approvalValidity).contains(age)
    }
}
