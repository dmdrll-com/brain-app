import BrainMobileCore
import Foundation
import Testing

private let homeKitTarget = HomeKitLightReference(
    homeID: "home-1", roomID: "room-cabinet", accessoryID: "accessory-1", serviceID: "light-1"
)

@Test("HomeKit policy denies permission, missing allowlist, and stale state")
func homeKitPolicyDenials() {
    let now = Date(timeIntervalSince1970: 100)
    let proposal = HomeKitActionProposal(
        target: homeKitTarget,
        desiredPowerState: true,
        observedPowerState: false,
        observedAt: now,
        idempotencyKey: "homekit-action:test"
    )
    #expect(HomeKitActionPolicy.evaluate(proposal: proposal, authorization: .denied, allowlist: nil, approval: nil, now: now) == .blocked(reason: .permissionDenied))
    #expect(HomeKitActionPolicy.evaluate(proposal: proposal, authorization: .authorized, allowlist: nil, approval: nil, now: now) == .blocked(reason: .notAllowlisted))
    let allowlist = HomeKitLightAllowlist(homeID: "home-1", roomID: "room-cabinet", allowedLightServiceIDs: ["light-1"])
    #expect(HomeKitActionPolicy.evaluate(proposal: proposal, authorization: .authorized, allowlist: allowlist, approval: nil, now: now.addingTimeInterval(31)) == .blocked(reason: .staleObservedState))
}

@Test("HomeKit mutation requires exact approval and is idempotent")
func homeKitApprovalAndIdempotency() {
    let now = Date(timeIntervalSince1970: 100)
    let proposal = HomeKitActionProposal(
        target: homeKitTarget,
        desiredPowerState: true,
        observedPowerState: false,
        observedAt: now,
        idempotencyKey: HomeKitActionPolicy.idempotencyKey(for: homeKitTarget, desiredPowerState: true)
    )
    let allowlist = HomeKitLightAllowlist(homeID: "home-1", roomID: "room-cabinet", allowedLightServiceIDs: ["light-1"])
    #expect(HomeKitActionPolicy.evaluate(proposal: proposal, authorization: .authorized, allowlist: allowlist, approval: nil, now: now) == .confirmationRequired)
    let approval = HomeKitActionApproval(proposalID: proposal.id, confirmedAt: now)
    #expect(HomeKitActionPolicy.evaluate(proposal: proposal, authorization: .authorized, allowlist: allowlist, approval: approval, now: now) == .approved)

    var ledger = HomeKitActionLedger()
    let firstCompletion = ledger.complete(proposal.idempotencyKey)
    let duplicateCompletion = ledger.complete(proposal.idempotencyKey)
    #expect(firstCompletion)
    #expect(!duplicateCompletion)
    #expect(ledger.isCompleted(proposal.idempotencyKey))
}

@Test("HomeKit allowlist never matches another home or room")
func homeKitAllowlistExactness() {
    let allowlist = HomeKitLightAllowlist(homeID: "home-1", roomID: "room-cabinet", allowedLightServiceIDs: ["light-1"])
    #expect(allowlist.contains(homeKitTarget))
    #expect(!allowlist.contains(HomeKitLightReference(homeID: "home-2", roomID: "room-cabinet", accessoryID: "accessory-1", serviceID: "light-1")))
    #expect(!allowlist.contains(HomeKitLightReference(homeID: "home-1", roomID: "room-bedroom", accessoryID: "accessory-1", serviceID: "light-1")))
    #expect(!allowlist.contains(HomeKitLightReference(homeID: "home-1", roomID: "room-cabinet", accessoryID: "accessory-2", serviceID: "light-2")))
}

@Test("explicit approved power-off follows the same exact allowlist policy")
func homeKitPowerOffPolicy() {
    let now = Date(timeIntervalSince1970: 100)
    let proposal = HomeKitActionProposal(target: homeKitTarget, desiredPowerState: false,
        observedPowerState: true, observedAt: now, idempotencyKey: "fixture-off")
    let approval = HomeKitActionApproval(proposalID: proposal.id, confirmedAt: now)
    let allowlist = HomeKitLightAllowlist(homeID: "home-1", roomID: "room-cabinet", allowedLightServiceIDs: ["light-1"])
    #expect(HomeKitActionPolicy.evaluate(proposal: proposal, authorization: .authorized, allowlist: allowlist, approval: approval, now: now) == .approved)
    #expect(HomeKitActionPolicy.evaluate(proposal: proposal, authorization: .authorized, allowlist: nil, approval: approval, now: now) == .blocked(reason: .notAllowlisted))
}
