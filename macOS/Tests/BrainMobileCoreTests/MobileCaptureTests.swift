import BrainCore
import BrainMobileCore
import Foundation
import Testing

@Test("permission callbacks may complete off-main and resume safely")
@MainActor
func permissionCallbackCanCompleteFromBackgroundQueue() async {
    let granted = await MobilePermissionCallbackBridge.awaitCallback { completion in
        DispatchQueue.global(qos: .userInitiated).async {
            completion(true)
        }
    }
    #expect(granted)
}

@Test("crash breadcrumbs are bounded and cannot contain user text")
func crashBreadcrumbJournalIsBounded() throws {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("brain-crash-breadcrumbs-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let store = MobileCrashBreadcrumbStore(url: url, maximumCount: 2)
    store.record(.recordRequested, at: Date(timeIntervalSince1970: 1))
    store.record(.microphonePermissionRequested, at: Date(timeIntervalSince1970: 2))
    store.record(.microphonePermissionGranted, at: Date(timeIntervalSince1970: 3))
    #expect(store.snapshot().entries.map(\.event) == [.microphonePermissionRequested, .microphonePermissionGranted])
    #expect(!String(data: try Data(contentsOf: url), encoding: .utf8)!.contains("Buy milk"))
}

#if os(iOS)
import AVFoundation

@Test("voice capture rejects an unavailable audio input format before installing a tap")
func unavailableVoiceAudioFormatIsRejected() {
    #expect(!MobileVoiceAudioFormat.isUsable(sampleRate: 0, channelCount: 0))
    #expect(!MobileVoiceAudioFormat.isUsable(sampleRate: 0, channelCount: 1))
    #expect(MobileVoiceAudioFormat.isUsable(sampleRate: 16_000, channelCount: 1))
    #expect(!MobileVoiceAudioFormat.isInputUsable(isInputAvailable: false, inputChannelCount: 1, sampleRate: 16_000))
    #expect(!MobileVoiceAudioFormat.isInputUsable(isInputAvailable: true, inputChannelCount: 0, sampleRate: 16_000))
    #expect(!MobileVoiceAudioFormat.isInputUsable(isInputAvailable: true, inputChannelCount: 1, sampleRate: 0))
    #expect(MobileVoiceAudioFormat.isInputUsable(isInputAvailable: true, inputChannelCount: 1, sampleRate: 16_000))
}

@Test("audio tap callback can append from a realtime queue without actor access")
func audioTapCallbackIsNonisolated() async throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
    let callbackQueue = DispatchQueue(label: "brain.test.realtime-messenger")
    let callbackQueueLabel = "brain.test.realtime-messenger"
    let observedQueue = await withCheckedContinuation { continuation in
        let handler = MobileVoiceAudioTapHandler { _ in
            continuation.resume(returning: String(cString: __dispatch_queue_get_label(nil)))
        }
        callbackQueue.async {
            handler.append(buffer)
        }
    }
    #expect(observedQueue == callbackQueueLabel)
}

@Test("audio tap method reference stays nonisolated on a realtime queue")
func audioTapMethodReferenceIsNonisolated() async throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
    let callbackQueue = DispatchQueue(label: "brain.test.realtime-method-reference")
    let callbackQueueLabel = "brain.test.realtime-method-reference"
    let observedQueue = await withCheckedContinuation { continuation in
        let handler = MobileVoiceAudioTapHandler { _ in
            continuation.resume(returning: String(cString: __dispatch_queue_get_label(nil)))
        }
        callbackQueue.async {
            handler.handle(buffer, AVAudioTime(hostTime: 0))
        }
    }
    #expect(observedQueue == callbackQueueLabel)
}
#endif

@Test("mobile capture normalizes content and binds it to a privacy-safe hash")
func mobileCaptureHash() throws {
    let record = try MobileCaptureRecord.make(
        text: "  Buy milk  ", kind: .shoppingListAdd, origin: .iPhone,
        originDeviceID: "owner-phone", id: UUID(uuidString: "00000000-0000-0000-0000-000000000111")!
    )
    #expect(record.payload.text == "Buy milk")
    #expect(record.event.payloadSHA256 == record.payload.sha256)
    #expect(record.event.idempotencyKey.contains("owner-phone"))
}

@Test("mobile outbox persists pending content without duplicating retries")
func mobileOutboxRoundTrip() throws {
    let record = try MobileCaptureRecord.make(
        text: "Idea for tomorrow", kind: .quickCapture, origin: .appleWatch,
        originDeviceID: "owner-watch", id: UUID(uuidString: "00000000-0000-0000-0000-000000000222")!
    )
    var outbox = MobileCaptureOutbox()
    #expect(try outbox.enqueue(record) == .inserted(eventID: record.id))
    #expect(try outbox.enqueue(record) == .duplicate(existingEventID: record.id))

    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("brain-mobile-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    try MobileOutboxPersistence.save(outbox, to: url)
    let restored = try MobileOutboxPersistence.load(from: url)
    #expect(restored == outbox)
    #expect(restored.pendingRecords == [record])
}

@Test("watch acknowledgement is explicit and undo remains visible")
func watchAcknowledgementAndUndo() throws {
    let deliveredAt = Date(timeIntervalSince1970: 100)
    let undoneAt = Date(timeIntervalSince1970: 200)
    let record = try MobileCaptureRecord.make(
        text: "Bread", kind: .shoppingListAdd, origin: .appleWatch,
        originDeviceID: "owner-watch"
    )
    var outbox = MobileCaptureOutbox()
    try outbox.enqueue(record)
    try outbox.markDelivered(eventID: record.id, at: deliveredAt)
    #expect(outbox.state(for: record.id) == .delivered(at: deliveredAt))
    try outbox.undo(eventID: record.id, at: undoneAt)
    #expect(outbox.state(for: record.id) == .undone(at: undoneAt))
}

@Test("an undo arriving before its capture is applied exactly once after reordering")
func undoBeforeCapture() throws {
    let id = UUID(uuidString: "00000000-0000-0000-0000-000000000333")!
    let record = try MobileCaptureRecord.make(
        text: "Oranges", kind: .shoppingListAdd, origin: .appleWatch,
        originDeviceID: "owner-watch", id: id
    )
    var outbox = MobileCaptureOutbox()
    try outbox.requestUndo(eventID: id, at: Date(timeIntervalSince1970: 100))
    #expect(outbox.pendingUndoEventIDs == [id])
    try outbox.enqueue(record)
    #expect(outbox.pendingUndoEventIDs.isEmpty)
    guard case .undone = outbox.state(for: id) else {
        Issue.record("reordered undo was not applied")
        return
    }
}

@Test("capture rejects empty and oversized text")
func captureBounds() {
    #expect(throws: MobileCaptureError.emptyText) { try MobileCapturePayload(text: "   ") }
    #expect(throws: MobileCaptureError.textTooLong) {
        try MobileCapturePayload(text: String(repeating: "x", count: 501))
    }
}

@Test("mobile metrics are bounded and structurally cannot contain capture text")
func mobileMetricsBounds() {
    var journal = MobileMetricJournal()
    for index in 0..<350 {
        journal.append(MobileMetricEvent(
            platform: .appleWatch,
            action: .stepCompleted,
            step: "queued_\(index % 2)",
            outcome: "success",
            synthetic: true
        ))
    }
    #expect(journal.events.count == 300)
    let encoded = String(data: try! JSONEncoder().encode(journal), encoding: .utf8)!
    #expect(!encoded.contains("Bread"))
    #expect(!encoded.contains("text"))
}

@Test("glance state exposes counts and booleans but no note content")
func glanceStateIsPrivacyMinimized() throws {
    let snapshot = BrainGlanceSnapshot(pendingInboxCount: 3, meetingActive: false, nextActionAvailable: true)
    let encoded = String(data: try JSONEncoder().encode(snapshot), encoding: .utf8)!
    #expect(encoded.contains("pendingInboxCount"))
    #expect(!encoded.contains("note"))
    #expect(!encoded.contains("title"))
}

@Test("voice command capture has a deterministic ten second timeout")
func voiceCaptureTimeout() {
    var session = VoiceCommandCaptureSession()
    let start = Date(timeIntervalSince1970: 100)
    session.beginRecording(at: start)
    #expect(!session.hasTimedOut(at: start.addingTimeInterval(9.99)))
    #expect(session.hasTimedOut(at: start.addingTimeInterval(10)))
    session.beginProcessing()
    #expect(!session.hasTimedOut(at: start.addingTimeInterval(30)))
}

@Test("voice commands classify shopping prefixes without retaining the command in metrics")
func voiceCommandClassification() {
    #expect(MobileVoiceCommandClassification(text: "Buy oat milk") == .shoppingItem("oat milk"))
    #expect(MobileVoiceCommandClassification(text: "Remember to call Alex") == .thought("Remember to call Alex"))
    #expect(MobileVoiceCommandClassification(text: "купить хлеб") == .shoppingItem("хлеб"))
}

@Test("Russian voice examples route by semantic intent with bounded confidence")
func russianVoiceIntentExamples() {
    let home = MobileVoiceIntentRouter.route("включи свет в кабинете")
    #expect(home.confidence >= MobileVoiceIntentRouter.minimumConfidence)
    #expect(home.intent == .smartHomeLightOn(room: "кабинете"))

    let shopping = MobileVoiceIntentRouter.route("добавь хлеб в список покупок")
    #expect(shopping.intent == .shoppingAdd(item: "хлеб"))

    let meeting = MobileVoiceIntentRouter.route("запусти запись встречи")
    #expect(meeting.intent == .startMeetingRecording)
    #expect(MobileVoiceIntentRouter.route("положи молоко в список").intent == .shoppingAdd(item: "молоко"))
    #expect(MobileVoiceIntentRouter.route("включи запись совещания").intent == .startMeetingRecording)
}

@Test("voice intent routing refuses negation and mixed commands")
func voiceIntentSafety() {
    let negated = MobileVoiceIntentRouter.route("добавь хлеб, но хлеб не нужен")
    #expect(negated.intent == .ambiguous(reason: "shopping_negation"))

    let mixed = MobileVoiceIntentRouter.route("включи свет и добавь хлеб в список покупок")
    #expect(mixed.intent == .ambiguous(reason: "multiple_actions"))
}

@Test("voice intent idempotency keys are content-free and deterministic")
func voiceIntentIdempotency() {
    let first = MobileVoiceIntentRouter.route("запусти запись встречи")
    let second = MobileVoiceIntentRouter.route("  запусти запись встречи. ")
    #expect(first.idempotencyKey == second.idempotencyKey)
    #expect(!first.idempotencyKey.contains("встречи"))
}
