import Foundation
import Testing
@testable import BrainCore

@Test("capture state rejects overlapping recordings and finalizes explicitly")
func captureTransitions() throws {
    var machine = CaptureStateMachine()
    let id = MeetingID(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)

    try machine.start(at: Date(timeIntervalSince1970: 100), meetingID: id)
    #expect(throws: CaptureTransitionError.recordingAlreadyActive) {
        try machine.start()
    }

    try machine.stop()
    #expect(machine.state == .finalizing(meetingID: id))
    try machine.finish()
    #expect(machine.state == .ready(meetingID: id))
}

@Test("Brain paths cannot escape the configured vault")
func pathConfinement() {
    #expect(throws: BrainDraftError.absolutePathNotAllowed) {
        try BrainPathPolicy.validate(relativePath: "/tmp/meeting.md")
    }
    #expect(throws: BrainDraftError.pathTraversalNotAllowed) {
        try BrainPathPolicy.validate(relativePath: "02 Projects/../../Secrets.md")
    }
    #expect(throws: BrainDraftError.markdownFileRequired) {
        try BrainPathPolicy.validate(relativePath: "02 Projects/Brain/meeting.json")
    }
}

@Test("derived insights require transcript evidence")
func citationsAreRequired() {
    let insight = MeetingInsight(kind: .decision, text: "Ship the MVP", citations: [])
    let record = MeetingRecord(
        title: "Planning",
        startedAt: Date(timeIntervalSince1970: 100),
        synthesis: MeetingSynthesis(
            overview: "Planning meeting",
            insights: [insight],
            generatedAt: Date(timeIntervalSince1970: 200),
            modelIdentifier: "fixture"
        )
    )

    #expect(throws: MeetingValidationError.missingCitation(insightID: insight.id)) {
        try MeetingValidator.validate(record)
    }
}

@Test("Brain draft is deterministic and cites evidence timestamps")
func deterministicBrainDraft() throws {
    let meetingID = MeetingID(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)
    let segmentID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
    let segment = TranscriptSegment(
        id: segmentID,
        channel: .microphone,
        speakerLabel: "Me",
        startTime: 62,
        endTime: 67,
        text: "We will ship the local prototype."
    )
    let citation = TranscriptCitation(segmentIDs: [segmentID], startTime: 62, endTime: 67)
    let insight = MeetingInsight(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000004")!,
        kind: .decision,
        text: "Ship the local prototype",
        citations: [citation]
    )
    let record = MeetingRecord(
        id: meetingID,
        title: "Brain planning",
        startedAt: Date(timeIntervalSince1970: 0),
        transcript: [segment],
        synthesis: MeetingSynthesis(
            overview: "The local-first MVP was scoped.",
            insights: [insight],
            generatedAt: Date(timeIntervalSince1970: 100),
            modelIdentifier: "fixture"
        )
    )

    let first = try BrainDraftRenderer.proposal(
        for: record,
        relativePath: "02 Projects/Brain/Meetings/1970-01-01 Planning.md"
    )
    let second = try BrainDraftRenderer.proposal(
        for: record,
        relativePath: "02 Projects/Brain/Meetings/1970-01-01 Planning.md"
    )

    #expect(first == second)
    #expect(first.markdown.contains("00:01:02–00:01:07"))
    #expect(first.markdown.contains("<!-- brain:\(meetingID.description) -->"))
    #expect(first.markdown.contains("microphone Me: We will ship the local prototype."))
    #expect(first.approvalKey.contains("brain:\(meetingID.description):schema-1:"))
}

@Test("extractive synthesis creates only timestamp-cited decisions and actions")
func extractiveSummaryIsEvidenceLinked() async throws {
    let segment = TranscriptSegment(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000040")!,
        channel: .microphone,
        startTime: 1,
        endTime: 4,
        text: "Мы решили запустить Brain, Дима подготовит тест.",
        confidence: 0.9
    )
    var record = MeetingRecord(
        id: MeetingID(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000041")!),
        title: "Fixture",
        startedAt: Date(timeIntervalSince1970: 100),
        transcript: [segment]
    )

    record.synthesis = try await ExtractiveSummaryProvider().synthesize(record: record)
    try MeetingValidator.validate(record)

    #expect(record.synthesis?.insights.map(\.kind) == [.decision, .actionItem])
    #expect(record.synthesis?.insights.allSatisfy { $0.citations.first?.segmentIDs == [segment.id] } == true)
}

@Test("adjacent Whisper segments form one complete cited decision")
func splitDecisionIsReassembled() async throws {
    let firstID = UUID(uuidString: "00000000-0000-0000-0000-000000000043")!
    let secondID = UUID(uuidString: "00000000-0000-0000-0000-000000000044")!
    let record = MeetingRecord(
        title: "Split fixture",
        startedAt: Date(timeIntervalSince1970: 100),
        transcript: [
            TranscriptSegment(
                id: firstID,
                channel: .systemAudio,
                startTime: 11.4,
                endTime: 14,
                text: "Мы решили хранить новую",
                confidence: 0.8
            ),
            TranscriptSegment(
                id: secondID,
                channel: .systemAudio,
                startTime: 14,
                endTime: 16,
                text: "заметку в базе знаний.",
                confidence: 0.9
            )
        ]
    )

    let synthesis = try await ExtractiveSummaryProvider().synthesize(record: record)
    let decision = try #require(synthesis.insights.first)

    #expect(synthesis.overview == "Мы решили хранить новую заметку в базе знаний.")
    #expect(decision.kind == .decision)
    #expect(decision.text == "Мы решили хранить новую заметку в базе знаний.")
    #expect(decision.citations.first?.segmentIDs == [firstID, secondID])
    #expect(decision.citations.first?.startTime == 11.4)
    #expect(decision.citations.first?.endTime == 16)
}

@Test("an empty trusted transcript reports that no audible speech was transcribed")
func emptyTranscriptHasExplicitSummary() async throws {
    let record = MeetingRecord(
        title: "Silent fixture",
        startedAt: Date(timeIntervalSince1970: 100)
    )

    let synthesis = try await ExtractiveSummaryProvider().synthesize(record: record)

    #expect(synthesis.overview == "No audible speech was transcribed.")
    #expect(synthesis.insights.isEmpty)
}

@Test("meeting packages persist every derived stage deterministically")
func meetingPackageRoundTrip() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MeetingPackageStore(rootURL: root)
    var record = MeetingRecord(title: "Round trip", startedAt: Date(timeIntervalSince1970: 100))
    let packageURL = try store.create(record)
    record.endedAt = Date(timeIntervalSince1970: 200)
    try store.save(record, packageURL: packageURL)

    #expect(try store.load(record.id) == record)
    #expect(FileManager.default.fileExists(atPath: packageURL.appendingPathComponent("record.json").path))
}

@Test("Brain publication previews without mutation and publishes one new idempotent note")
func reviewedBrainPublicationIsSafe() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let record = MeetingRecord(
        id: MeetingID(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000042")!),
        title: "Publication fixture",
        startedAt: Date(timeIntervalSince1970: 100)
    )
    let proposal = try BrainDraftRenderer.proposal(
        for: record,
        relativePath: "02 Projects/Brain/Meetings/1970/fixture.md"
    )
    let publisher = BrainVaultPublisher(vaultRoot: root)
    let preview = try publisher.preview(proposal)

    #expect(preview.status == .readyToCreate)
    #expect(!FileManager.default.fileExists(atPath: preview.destinationURL.path))
    #expect(throws: BrainVaultPublisherError.approvalMismatch) {
        try publisher.publish(preview, approvedKey: "wrong")
    }

    let publishedURL = try publisher.publish(preview, approvedKey: proposal.approvalKey)
    #expect(try String(contentsOf: publishedURL, encoding: .utf8) == proposal.markdown)
    #expect(try publisher.preview(proposal).status == .alreadyPublished)
    #expect(try publisher.publish(preview, approvedKey: proposal.approvalKey) == publishedURL)
}

@Test("calendar and application context produce one explainable meeting candidate")
func contextSignalsProduceCandidate() throws {
    let now = Date(timeIntervalSince1970: 1_000)
    let calendar = MeetingContextSignal(
        source: .calendarEvent,
        observedAt: now.addingTimeInterval(-60),
        expiresAt: now.addingTimeInterval(1_800),
        confidence: 0.7,
        titleHint: "Brain planning",
        participantHints: ["Dima"],
        projectHints: ["Brain"],
        reason: "An active calendar event overlaps the current time"
    )
    let application = MeetingContextSignal(
        source: .conferenceApplication,
        observedAt: now.addingTimeInterval(-10),
        expiresAt: now.addingTimeInterval(120),
        confidence: 0.4,
        reason: "A conference application is active"
    )

    let candidate = try MeetingContextEngine().candidate(from: [calendar, application], at: now)

    #expect(candidate?.title == "Brain planning")
    #expect(candidate?.participantHints == ["Dima"])
    #expect(candidate?.projectHints == ["Brain"])
    #expect(candidate?.signals.map(\.source) == [.calendarEvent, .conferenceApplication])
    #expect(abs((candidate?.confidence ?? 0) - 0.82) < 0.000_001)
}

@Test("ambient activity can suggest an offline meeting without retaining speech content")
func ambientActivitySuggestsOfflineMeeting() throws {
    let now = Date(timeIntervalSince1970: 2_000)
    let signal = MeetingContextSignal(
        source: .ambientVoiceActivity,
        observedAt: now.addingTimeInterval(-5),
        expiresAt: now.addingTimeInterval(15),
        confidence: 0.75,
        reason: "Local voice activity crossed the configured duration threshold"
    )

    let candidate = try MeetingContextEngine().candidate(from: [signal], at: now)

    #expect(candidate?.title == "Possible in-person meeting")
    #expect(candidate?.signals.map(\.source) == [.ambientVoiceActivity])
}

@Test("background awareness cannot silently enable recording")
func backgroundAwarenessRejectsAutomaticRecording() {
    let policy = BackgroundAwarenessPolicy(automaticRecordingEnabled: true)

    #expect(throws: BackgroundAwarenessPolicyError.automaticRecordingNotAllowed) {
        try BackgroundAwarenessPolicyValidator.validate(policy)
    }
}

@Test("ambient voice activity uses a short bounded in-memory window")
func ambientBufferIsBounded() throws {
    let safePolicy = BackgroundAwarenessPolicy(
        ambientVoiceActivityEnabled: true,
        ambientBufferDuration: 5
    )
    try BackgroundAwarenessPolicyValidator.validate(safePolicy)

    let unsafePolicy = BackgroundAwarenessPolicy(
        ambientVoiceActivityEnabled: true,
        ambientBufferDuration: 5.1
    )
    #expect(throws: BackgroundAwarenessPolicyError.invalidAmbientBufferDuration) {
        try BackgroundAwarenessPolicyValidator.validate(unsafePolicy)
    }
}

private func deviceEvent(
    id: UUID,
    key: String = "shopping:add:bread",
    digest: String = String(repeating: "a", count: 64),
    createdAt: Date = Date(timeIntervalSince1970: 100)
) -> DeviceEventEnvelope {
    DeviceEventEnvelope(
        id: id,
        originDeviceID: "watch-owner-1",
        origin: .appleWatch,
        kind: .shoppingListAdd,
        createdAt: createdAt,
        payloadSHA256: digest,
        idempotencyKey: key
    )
}

@Test("device-event retries do not duplicate an accepted action")
func deviceEventRetryIsIdempotent() throws {
    let id = UUID(uuidString: "00000000-0000-0000-0000-000000000020")!
    let event = deviceEvent(id: id)
    var queue = DeviceEventQueue()

    #expect(try queue.enqueue(event) == .inserted(eventID: id))
    #expect(try queue.enqueue(event) == .duplicate(existingEventID: id))
    #expect(queue.entries.count == 1)
    #expect(queue.pendingEvents == [event])
}

@Test("idempotency keys reject conflicting mobile payloads")
func deviceEventIdempotencyConflict() throws {
    let first = deviceEvent(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000021")!
    )
    let conflict = deviceEvent(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000022")!,
        digest: String(repeating: "b", count: 64)
    )
    var queue = DeviceEventQueue()

    try queue.enqueue(first)
    #expect(throws: DeviceEventQueueError.idempotencyConflict(first.idempotencyKey)) {
        try queue.enqueue(conflict)
    }
}

@Test("delivery and undo are explicit terminal states")
func deviceEventDeliveryAndUndo() throws {
    let id = UUID(uuidString: "00000000-0000-0000-0000-000000000023")!
    let event = deviceEvent(id: id)
    let deliveredAt = Date(timeIntervalSince1970: 200)
    let undoneAt = Date(timeIntervalSince1970: 300)
    var queue = DeviceEventQueue()

    try queue.enqueue(event)
    try queue.markDelivered(eventID: id, at: deliveredAt)
    #expect(queue.entries.first?.state == .delivered(at: deliveredAt))
    #expect(queue.pendingEvents.isEmpty)

    try queue.undo(eventID: id, at: undoneAt)
    #expect(queue.entries.first?.state == .undone(at: undoneAt))
    #expect(throws: DeviceEventQueueError.invalidTransition(eventID: id)) {
        try queue.markDelivered(eventID: id)
    }
}

@Test("device-event queue survives deterministic persistence round trips")
func deviceEventQueueRoundTrip() throws {
    let first = deviceEvent(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000024")!,
        key: "capture:first",
        createdAt: Date(timeIntervalSince1970: 200)
    )
    let second = deviceEvent(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000025")!,
        key: "capture:second",
        createdAt: Date(timeIntervalSince1970: 100)
    )
    var queue = DeviceEventQueue()
    try queue.enqueue(first)
    try queue.enqueue(second)

    let data = try JSONEncoder().encode(queue)
    let restored = try JSONDecoder().decode(DeviceEventQueue.self, from: data)

    #expect(restored == queue)
    #expect(restored.pendingEvents == [second, first])
}

@Test("corrupt persisted queues cannot bypass event validation")
func invalidPersistedDeviceEventQueueIsRejected() throws {
    let invalid = deviceEvent(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000026")!,
        digest: "not-a-sha256"
    )
    let encodedEntry = try JSONEncoder().encode(QueuedDeviceEvent(event: invalid))
    let entryJSON = try #require(String(data: encodedEntry, encoding: .utf8))
    let queueJSON = Data("{\"entries\":[\(entryJSON)]}".utf8)

    #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(DeviceEventQueue.self, from: queueJSON)
    }
}

private func homeProposal(
    kind: HomeEntityKind,
    action: HomeAction,
    fingerprint: String? = "state-v1"
) -> HomeActionProposal {
    HomeActionProposal(
        target: HomeEntityReference(
            source: .homeAssistant,
            stableID: "fixture.entity",
            kind: kind,
            displayName: "Fixture entity",
            areaName: "Test room"
        ),
        action: action,
        observedStateFingerprint: fingerprint,
        idempotencyKey: "fixture-action-1"
    )
}

@Test("home state reads are allowed without granting action authority")
func homeStateReadIsAllowed() {
    let proposal = homeProposal(kind: .sensor, action: .readState, fingerprint: nil)
    #expect(HomeActionPolicy.evaluate(proposal) == .allowedRead)
}

@Test("home mutations require confirmation by default")
func homeMutationRequiresConfirmation() {
    let proposal = homeProposal(kind: .light, action: .setPower(true))
    #expect(
        HomeActionPolicy.evaluate(proposal) == .confirmationRequired(risk: .low)
    )
}

@Test("access and security reductions require fresh explicit approval")
func criticalHomeActionsRequireFreshApproval() {
    let unlock = homeProposal(kind: .lock, action: .unlock)
    let disarm = homeProposal(kind: .alarm, action: .disarm)

    #expect(
        HomeActionPolicy.evaluate(unlock) == .freshExplicitApprovalRequired(risk: .critical)
    )
    #expect(
        HomeActionPolicy.evaluate(disarm) == .freshExplicitApprovalRequired(risk: .critical)
    )
}

@Test("approved home actions still require observed-state verification")
func approvedHomeActionRequiresVerification() {
    let proposal = homeProposal(kind: .lock, action: .unlock)
    let confirmedAt = Date(timeIntervalSince1970: 1_000)
    let context = HomeActionPolicyContext(
        evaluatedAt: confirmedAt.addingTimeInterval(10),
        approval: HomeActionApproval(proposalID: proposal.id, confirmedAt: confirmedAt)
    )

    #expect(
        HomeActionPolicy.evaluate(proposal, context: context)
            == .approved(risk: .critical, stateVerificationRequired: true)
    )
}

@Test("home approval is bound to one exact proposal and expires")
func homeApprovalIsBoundAndFresh() {
    let proposal = homeProposal(kind: .lock, action: .unlock)
    let confirmedAt = Date(timeIntervalSince1970: 1_000)
    let wrongProposalContext = HomeActionPolicyContext(
        evaluatedAt: confirmedAt.addingTimeInterval(10),
        approval: HomeActionApproval(proposalID: UUID(), confirmedAt: confirmedAt)
    )
    let expiredContext = HomeActionPolicyContext(
        evaluatedAt: confirmedAt.addingTimeInterval(HomeActionPolicy.approvalValidity + 1),
        approval: HomeActionApproval(proposalID: proposal.id, confirmedAt: confirmedAt)
    )

    #expect(
        HomeActionPolicy.evaluate(proposal, context: wrongProposalContext)
            == .freshExplicitApprovalRequired(risk: .critical)
    )
    #expect(
        HomeActionPolicy.evaluate(proposal, context: expiredContext)
            == .freshExplicitApprovalRequired(risk: .critical)
    )
}

@Test("home actions reject stale state, invalid values, and mismatched entity kinds")
func invalidHomeActionsAreBlocked() {
    let stale = homeProposal(kind: .light, action: .setPower(true), fingerprint: nil)
    let invalidBrightness = homeProposal(kind: .light, action: .setBrightness(percent: 101))
    let mismatched = homeProposal(kind: .sensor, action: .unlock)

    #expect(
        HomeActionPolicy.evaluate(stale) == .blocked(reason: .staleOrMissingObservedState)
    )
    #expect(
        HomeActionPolicy.evaluate(invalidBrightness) == .blocked(reason: .invalidValue)
    )
    #expect(
        HomeActionPolicy.evaluate(mismatched) == .blocked(reason: .invalidActionForEntity)
    )
}

private func foodPhotoCandidate(confidence: Double = 0.9) -> FoodPhotoCandidate {
    FoodPhotoCandidate(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000030")!,
        source: .userSelected,
        assetFingerprint: String(repeating: "c", count: 64),
        capturedAt: Date(timeIntervalSince1970: 1_000),
        foodConfidence: confidence,
        classifierIdentifier: "fixture-food-v1"
    )
}

private func foodEstimate() -> FoodPhotoNutritionEstimate {
    FoodPhotoNutritionEstimate(
        mealDescription: "Rice bowl, approximate portions",
        calories: .init(minimum: 450, expected: 600, maximum: 800, unit: "kcal"),
        protein: .init(minimum: 20, expected: 30, maximum: 45, unit: "g"),
        fat: .init(minimum: 10, expected: 18, maximum: 30, unit: "g"),
        carbohydrates: .init(minimum: 55, expected: 75, maximum: 105, unit: "g"),
        estimatorIdentifier: "fixture-estimator-v1"
    )
}

@Test("non-food photos do not create GymLog proposals")
func nonFoodPhotoIsIgnored() {
    let decision = FoodPhotoReviewPolicy.evaluate(
        candidate: foodPhotoCandidate(confidence: 0.2),
        match: .none,
        estimate: foodEstimate()
    )
    #expect(decision == .ignoredNotFood)
}

@Test("existing GymLog records stop duplicate photo logging")
func exactGymLogMealMatchStopsDuplicate() {
    let decision = FoodPhotoReviewPolicy.evaluate(
        candidate: foodPhotoCandidate(),
        match: .exact(existingRecordID: "health-record-1"),
        estimate: foodEstimate()
    )
    #expect(decision == .alreadyLogged(existingRecordID: "health-record-1"))
}

@Test("possible time-window matches require reconciliation before logging")
func possibleGymLogMealMatchRequiresReconciliation() {
    let decision = FoodPhotoReviewPolicy.evaluate(
        candidate: foodPhotoCandidate(),
        match: .possible(existingRecordIDs: ["record-b", "record-a", "record-a"]),
        estimate: foodEstimate()
    )
    #expect(decision == .reconcilePossibleLogs(existingRecordIDs: ["record-a", "record-b"]))
}

@Test("food photo produces an editable review proposal, not an automatic write")
func foodPhotoRequiresReview() throws {
    let candidate = foodPhotoCandidate()
    let decision = FoodPhotoReviewPolicy.evaluate(
        candidate: candidate,
        match: .none,
        estimate: foodEstimate()
    )
    guard case let .reviewRequired(proposal) = decision else {
        Issue.record("Expected review proposal")
        return
    }
    #expect(proposal.sourceCandidateID == candidate.id)
    #expect(proposal.measuredAt == candidate.capturedAt)
    #expect(proposal.estimate.calories.minimum < proposal.estimate.calories.maximum)
    #expect(proposal.idempotencyKey.contains(candidate.assetFingerprint))
}

@Test("invalid nutrition ranges are blocked before GymLog handoff")
func invalidFoodEstimateIsBlocked() {
    let invalid = FoodPhotoNutritionEstimate(
        mealDescription: "Meal",
        calories: .init(minimum: 800, expected: 600, maximum: 400, unit: "kcal"),
        protein: .init(minimum: 10, expected: 20, maximum: 30, unit: "g"),
        fat: .init(minimum: 5, expected: 10, maximum: 15, unit: "g"),
        carbohydrates: .init(minimum: 20, expected: 30, maximum: 40, unit: "g"),
        estimatorIdentifier: "fixture"
    )
    let decision = FoodPhotoReviewPolicy.evaluate(
        candidate: foodPhotoCandidate(),
        match: .none,
        estimate: invalid
    )
    #expect(decision == .blocked(.invalidNutritionEstimate))
}
