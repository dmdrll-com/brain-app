import Foundation
import BrainCore
import Testing
@testable import BrainAppSupport

@Test("internal QA requires an explicit existing dedicated temporary root")
func internalMeetQARootBoundary() throws {
    #expect(try InternalMeetQAConfiguration.resolve(environment: [:]) == nil)
    let root = URL(fileURLWithPath: "/private/tmp/brain-meet-qa.\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let resolved = try InternalMeetQAConfiguration.resolve(environment: ["BRAIN_INTERNAL_MEET_QA_ROOT": root.path])
    let configuration = try #require(resolved)
    #expect(configuration.applicationSupportRoot.path == root.resolvingSymlinksInPath().appendingPathComponent("ApplicationSupport").path)
    for invalid in ["relative", "/private/tmp", "/private/tmp/brain-meet-qa.not-a-uuid", "/Users/example/brain", root.appendingPathComponent("child").path] {
        #expect(throws: InternalMeetQAConfiguration.ConfigurationError.invalidRoot) {
            try InternalMeetQAConfiguration.resolve(environment: ["BRAIN_INTERNAL_MEET_QA_ROOT": invalid])
        }
    }
    #expect(throws: InternalMeetQAConfiguration.ConfigurationError.conflictingModes) {
        try InternalMeetQAConfiguration.resolve(environment: ["BRAIN_INTERNAL_MEET_QA_ROOT": root.path, "BRAIN_SMOKE_ROOT": root.path])
    }
    let alias = URL(fileURLWithPath: "/private/tmp/brain-meet-qa.\(UUID().uuidString)")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
    defer { try? FileManager.default.removeItem(at: alias) }
    #expect(throws: InternalMeetQAConfiguration.ConfigurationError.invalidRoot) {
        try InternalMeetQAConfiguration.resolve(environment: ["BRAIN_INTERNAL_MEET_QA_ROOT": alias.path])
    }
}


@MainActor
private final class NoQACapture: MeetingCaptureProviding {
    var starts = 0
    var hasCaptureFailure = false
    func start(packageURL: URL, offset: TimeInterval, automatic: Bool) async throws -> MeetingCaptureStart {
        starts += 1
        throw LocalMeetingCaptureError.noCaptureChannel("Unexpected fixture capture request")
    }
    func stop() async throws -> [BrainCore.AudioEvidence] { [] }
}

@MainActor
@Test("QA polling accepts isolated context but cannot bypass production readiness")
func internalMeetQAPollReadiness() async throws {
    let root = URL(fileURLWithPath: "/private/tmp/brain-meet-qa.\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let resolved = try InternalMeetQAConfiguration.resolve(environment: ["BRAIN_INTERNAL_MEET_QA_ROOT": root.path])
    let qa = try #require(resolved)
    let capture = NoQACapture()
    let workflow = MeetingWorkflowController(applicationSupportRoot: qa.applicationSupportRoot,
        useDefaultVaultRoot: false, productMetrics: ProductMetrics(url: root.appendingPathComponent("metrics.json")),
        capture: capture, permissionsReady: { false }, monitorMeet: false, internalQAConfiguration: qa)
    #expect(!workflow.isVaultConfigured && !workflow.meetAutomationEnabled)
    let inbox = qa.bridgeRoot.appendingPathComponent("BrainMeetSnapshots")
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    let profile = "00000000-0000-0000-0000-000000000007"
    let snapshot: [String: Any] = ["version": 1, "profile": profile, "tab": 7, "code": "abc-defg-hij",
        "state": "joined", "title": "Fixture", "participants": [], "receivedAt": Date().timeIntervalSince1970]
    try JSONSerialization.data(withJSONObject: snapshot).write(to: inbox.appendingPathComponent("\(profile)-7.json"))
    workflow.discoverMeetProfiles()
    #expect(workflow.meetProfiles == [profile])
    let fixtureVault = root.appendingPathComponent("FixtureVault")
    try FileManager.default.createDirectory(at: fixtureVault, withIntermediateDirectories: false)
    workflow.configureVault(fixtureVault)
    workflow.enableMeetAutomation(profile: profile)
    await workflow.pollMeet()
    #expect(capture.starts == 0 && workflow.phase == .idle)
    #expect(!workflow.recordingPermissionsReady)
    #expect(workflow.meetAutomationStatus.contains("audio permission"))
    #expect(!FileManager.default.fileExists(atPath: qa.applicationSupportRoot.appendingPathComponent("Meetings").path))
}
