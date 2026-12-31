import AppKit
import BrainCore
import Combine
import Foundation

public enum MeetingWorkflowPhase: Equatable, Sendable {
    case idle
    case starting
    case recording
    case paused
    case processing
    case review
    case published
    case failed
}

public enum MeetingWorkflowError: Error, LocalizedError, Sendable {
    case vaultNotConfigured
    case bridgeVaultOverlap

    public var errorDescription: String? {
        switch self {
        case .vaultNotConfigured:
            "Choose the Brain folder in Settings before recording."
        case .bridgeVaultOverlap:
            "Choose separate local folders for the Chrome bridge and Brain vault. Neither folder may contain the other."
        }
    }
}

public enum TranscriptionLanguage: String, CaseIterable, Sendable {
    case automatic = "auto"
    case russian = "ru"
    case english = "en"

    public var displayName: String {
        switch self {
        case .automatic: "Detect automatically"
        case .russian: "Russian"
        case .english: "English"
        }
    }
}

public struct MeetLocalDraft: Identifiable, Sendable {
    public let id: MeetingID
    public let title: String
}

@MainActor
public final class MeetingWorkflowController: ObservableObject {
    @Published public private(set) var phase: MeetingWorkflowPhase = .idle {
        didSet { updateRecordingClock(from: oldValue) }
    }
    private var recordedDuration: Duration = .zero
    private var recordingSegmentStartedAt: ContinuousClock.Instant?
    @Published public private(set) var status = "Ready to record a meeting locally."
    @Published public private(set) var warnings: [String] = []
    @Published public private(set) var transcriptText = ""
    @Published public private(set) var summaryText = ""
    @Published public private(set) var draftMarkdown = ""
    @Published public private(set) var destinationPath = ""
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var currentTitle = ""
    @Published public private(set) var activeChannels: [AudioChannel] = []
    @Published public private(set) var insights: [MeetingInsight] = []
    @Published public private(set) var processingCount = 0
    @Published public private(set) var interruptedRecordingCount = 0
    public private(set) var isTerminating = false
    @Published public private(set) var isImporting = false
    @Published public private(set) var importStatus = ""

    @Published public private(set) var deletedDrafts: [MeetLocalDraft] = []
    @Published public private(set) var meetDrafts: [MeetLocalDraft] = []
    @Published public private(set) var unprocessedRecordings: [UnprocessedRecording] = []
    @Published public private(set) var enabledWebServices: Set<WebCallService> = []
    private var anyWebAutomation: Bool { meetAutomationEnabled || !enabledWebServices.isEmpty }

    public func setWebAutomation(_ service: WebCallService, enabled: Bool) {
        guard usesManagedMeetBridge else { return }
        if enabled { enabledWebServices.insert(service) } else { enabledWebServices.remove(service) }
        automationDefaults?.set(enabledWebServices.map(\.rawValue).sorted(), forKey: "BrainWebCalls")
        Task { await pollMeet() }
    }

    private func allowsWebCall(_ code: String) -> Bool {
        if let service = WebCallService(code: code) { return enabledWebServices.contains(service) }
        return meetAutomationEnabled
    }

    @Published public private(set) var meetAutomationEnabled = false
    @Published public private(set) var meetAutomationStatus = "Meet automation is off."
    @Published public private(set) var meetProfiles: [String] = []
    @Published public private(set) var selectedMeetProfile: String?
    @Published public private(set) var meetBridgePath: String
    @Published public private(set) var meetBridgeConfigured: Bool
    public let usesManagedMeetBridge: Bool
    @Published public private(set) var connectedExtensionVersion: String?
    @Published public private(set) var extensionConnectionStatus = "No extension signal yet"
    @Published public private(set) var recordingPermissionsReady = false
    private let automationDefaults: UserDefaults?
    private let bridgeAccess: VaultAccessController?
    private var usesLocalChromeConnection = false
    private var meetInbox: MeetBridgeInbox
    private var meetLifecycle = MeetSessionLifecycle()
    private var manuallyStoppedCalls: [String: (profile: String, policy: MeetSessionLifecycle)] = [:]
    private var meetContext: MeetCaptureContext?
    private var pendingMeetTitle: String?
    @Published public private(set) var faceTimeAutomationEnabled = false
    @Published public private(set) var zoomAutomationEnabled = false
    @Published public private(set) var telegramAutomationEnabled = false
    @Published public private(set) var nativeCallAutomationStatus = ""
    private var nativeCallPolicy = NativeCallRecordingPolicy()
    private var nativeCallApplication: NativeCallApplication?
    private var nativeCallPollInFlight = false
    private let nativeCallActivity: @MainActor () throws -> NativeCallAudioSnapshot
    private let faceTimeCallObservation: FaceTimeCallObserving?
    private let invalidateFaceTimeObservation: @MainActor () -> Void
    private var nativeCallObservationRevision = 0
    private var faceTimeVisualCallActive = false
    private var automaticMeeting = false
    private var pollInFlight = false
    private var lifecycleReady = true
    private var monitor: Timer?
    private var lifecycleObservers: [NSObjectProtocol] = []

    public var isAutomaticMeeting: Bool { automaticMeeting || nativeCallApplication != nil }
    public var isTranscriptsFolderReady: Bool {
        !requiresSelectedTranscriptsFolder || (transcriptsFolderIsAuthorized() && notesFolder.map(TranscriptsFolderLocationPolicy.isAvailable) == true)
    }
    // A processing failure after capture was saved leaves a recoverable draft.
    // Permit a fresh call without clearing failures from startup or capture.
    private var canReplaceFinishedSession: Bool {
        phase == .review || phase == .published ||
            (phase == .failed && captureFinalized && record?.endedAt != nil && !capture.hasCaptureFailure)
    }

    public var canStart: Bool {
        !isTerminating && isTranscriptsFolderReady && (phase == .idle || (phase == .processing && captureFinalized)) && (notesFolder != nil || vaultRoot != nil || usesManagedMeetBridge)
    }
    public var canStop: Bool { phase == .recording || phase == .paused }

    public func recordingElapsed(at now: ContinuousClock.Instant = .now) -> TimeInterval? {
        guard canStop else { return nil }
        let duration = recordedDuration + (recordingSegmentStartedAt?.duration(to: now) ?? .zero)
        let components = duration.components
        return max(0, Double(components.seconds) + Double(components.attoseconds) / 1e18)
    }

    private func updateRecordingClock(from previous: MeetingWorkflowPhase) {
        guard previous != phase else { return }
        let now = ContinuousClock.now
        if let startedAt = recordingSegmentStartedAt {
            recordedDuration += startedAt.duration(to: now)
            recordingSegmentStartedAt = nil
        }
        if phase == .idle { recordedDuration = .zero }
        if phase == .recording { recordingSegmentStartedAt = now }
    }
    public var hasPendingWork: Bool { isImporting || canStop || phase == .starting || phase == .processing || processingCount > 0 }
    public var canPublish: Bool { phase == .review && preview != nil && vaultRoot != nil && record.map { !isProcessing($0.id) } == true }
    public var reviewedRecordingID: MeetingID? { canDeleteReviewedRecording ? record?.id : nil }
    public var canDeleteReviewedRecording: Bool { (phase == .review || phase == .published || (phase == .failed && record?.endedAt != nil)) && record.map { !isProcessing($0.id) } == true }
    public var canShareReviewedNote: Bool { !isTerminating && isTranscriptsFolderReady && canDeleteReviewedRecording && !draftMarkdown.isEmpty }
    public var canRetranscribe: Bool { record?.audioEvidence.isEmpty == false && isTranscriptsFolderReady && (phase == .review || (phase == .failed && record?.endedAt != nil)) && record.map { !isProcessing($0.id) } == true }

    private let capture: any MeetingCaptureProviding
    private let permissionsReady: @MainActor () -> Bool
    private let transcriptionProvider: (any TranscriptionProvider)?
    private let requiresReviewBeforePublishing: Bool
    private let store: MeetingPackageStore
    private var vaultRoot: URL?
    public var driveCopies: DriveTranscriptCopies?
    public var connectedTranscriptFolders: [URL] = []
    private var notesFolder: URL?
    private let requiresSelectedTranscriptsFolder: Bool
    private let transcriptsFolderIsAuthorized: @MainActor () -> Bool
    private let productMetrics: ProductMetrics
    private var record: MeetingRecord?
    private var packageURL: URL?
    private var preview: BrainPublicationPreview?
    private var captureFinalized = false
    private var processingTail: Task<Void, Never>?
    private struct ProcessingMeeting {
        let profile: String?
        let code: String?
        var title: String?
        var acceptsMetadata = true
    }
    private var processingMeetings: [MeetingID: ProcessingMeeting] = [:]

    public init(
        applicationSupportRoot: URL? = nil,
        vaultRoot: URL? = nil,
        transcriptsFolderURL: URL? = nil,
        requiresSelectedTranscriptsFolder: Bool = false,
        transcriptsFolderIsAuthorized: @escaping @MainActor () -> Bool = { true },
        useDefaultVaultRoot: Bool = true,
        productMetrics: ProductMetrics = .shared,
        capture: (any MeetingCaptureProviding)? = nil,
        permissionsReady: @escaping @MainActor () -> Bool = { LocalMeetingCaptureService.automaticPermissionsReady },
        monitorMeet: Bool = true,
        nativeCallActivity: @escaping @MainActor () throws -> NativeCallAudioSnapshot = { try NativeCallAudioActivity.activeApplications() },
        faceTimeCallObservation: FaceTimeCallObserving? = nil,
        invalidateFaceTimeObservation: @escaping @MainActor () -> Void = {},
        resumeInterruptedProcessing: Bool = false,
        transcriptionProvider: (any TranscriptionProvider)? = nil,
        internalQAConfiguration: InternalMeetQAConfiguration? = nil,
        managedMeetBridge: Bool = false,
        requiresSelectedMeetBridge: Bool = false,
        automationDefaults: UserDefaults? = nil,
        requiresReviewBeforePublishing: Bool = Bundle.main.object(forInfoDictionaryKey: "BrainRequirePublicationReview") as? Bool ?? false
    ) {
        let supportRoot = applicationSupportRoot ?? Self.defaultApplicationSupportRoot()
        let localMode = managedMeetBridge && FileManager.default.fileExists(atPath: supportRoot
            .appendingPathComponent("MeetLocalConnection/active").path)
        usesLocalChromeConnection = localMode
        usesManagedMeetBridge = managedMeetBridge
        self.automationDefaults = automationDefaults
        self.nativeCallActivity = nativeCallActivity
        self.faceTimeCallObservation = faceTimeCallObservation
        self.invalidateFaceTimeObservation = invalidateFaceTimeObservation
        faceTimeAutomationEnabled = automationDefaults?.bool(forKey: NativeCallApplication.faceTime.preferenceKey) == true
        zoomAutomationEnabled = automationDefaults?.bool(forKey: NativeCallApplication.zoom.preferenceKey) == true
        telegramAutomationEnabled = automationDefaults?.bool(forKey: NativeCallApplication.telegram.preferenceKey) == true
        nativeCallPolicy = NativeCallRecordingPolicy(suppressed: Set(
            (automationDefaults?.stringArray(forKey: "BrainStoppedNativeCalls") ?? []).compactMap(NativeCallApplication.init(rawValue:))))
        faceTimeVisualCallActive = automationDefaults?.bool(forKey: "BrainFaceTimeVisualCallActive") == true
        if managedMeetBridge {
            enabledWebServices = Set((automationDefaults?.stringArray(forKey: "BrainWebCalls") ?? []).compactMap(WebCallService.init(rawValue:)))
            let savedAutomation = automationDefaults?.object(forKey: "BrainAutomaticallyRecordMeet")
            let hasLegacyFolder = automationDefaults?.object(forKey: "BrainMeetBridgeBookmark") != nil
            let legacyDefault = hasLegacyFolder
            meetAutomationEnabled = savedAutomation == nil ? legacyDefault : savedAutomation as? Bool == true
            var restored: [String: (profile: String, policy: MeetSessionLifecycle)] = [:]
            for identity in (automationDefaults?.stringArray(forKey: "BrainOwnerStoppedMeetCalls") ?? []).prefix(64) {
                let parts = identity.split(separator: "/", omittingEmptySubsequences: false)
                if parts.count == 2, UUID(uuidString: String(parts[0])) != nil,
                   let policy = MeetSessionLifecycle(suppressing: String(parts[1])) {
                    restored[identity] = (String(parts[0]), policy)
                }
            }
            manuallyStoppedCalls = restored
        }
        // Use a separate owner-selected folder/bookmark; the unsandboxed helper
        // never needs to enter the app's protected container or selected vault.
        let access = (requiresSelectedMeetBridge && !localMode) || (applicationSupportRoot == nil && !managedMeetBridge) ? VaultAccessController(defaults: automationDefaults ?? .standard, bookmarkKey: "BrainMeetBridgeBookmark") : nil
        bridgeAccess = access
        let selectedRoot = localMode ? supportRoot.appendingPathComponent("MeetLocalConnection", isDirectory: true)
            : (internalQAConfiguration?.bridgeRoot ?? access?.vaultURL ?? (managedMeetBridge ? supportRoot.appendingPathComponent("MeetBridge", isDirectory: true) : supportRoot))
        let inboxURL = selectedRoot.appendingPathComponent("BrainMeetSnapshots", isDirectory: true)
        meetInbox = MeetBridgeInbox(root: inboxURL)
        meetBridgePath = inboxURL.path
        meetBridgeConfigured = !localMode && (requiresSelectedMeetBridge ? access?.vaultURL != nil : (managedMeetBridge || applicationSupportRoot != nil || access?.vaultURL != nil))
        if requiresSelectedMeetBridge && !localMode && access?.vaultURL == nil { extensionConnectionStatus = "Set up Chrome connection" }
        store = MeetingPackageStore(rootURL: supportRoot.appendingPathComponent("Meetings", isDirectory: true))
        let configuredVault = vaultRoot ?? (useDefaultVaultRoot ? Self.defaultVaultRoot() : nil)
        self.vaultRoot = configuredVault
        self.requiresSelectedTranscriptsFolder = requiresSelectedTranscriptsFolder
        self.transcriptsFolderIsAuthorized = transcriptsFolderIsAuthorized
        notesFolder = transcriptsFolderURL.flatMap {
            !requiresSelectedTranscriptsFolder || TranscriptsFolderLocationPolicy.allows($0) ? $0.standardizedFileURL : nil
        }
        self.productMetrics = productMetrics
        self.capture = capture ?? LocalMeetingCaptureService()
        self.permissionsReady = permissionsReady
        self.transcriptionProvider = transcriptionProvider
        self.requiresReviewBeforePublishing = requiresReviewBeforePublishing
        if let configuredVault, meetBridgeConfigured, MeetBridgeFolderPolicy.overlaps(selectedRoot, configuredVault) {
            meetBridgeConfigured = false
            meetAutomationStatus = MeetingWorkflowError.bridgeVaultOverlap.localizedDescription
        }
        refreshMeetDrafts()
        if resumeInterruptedProcessing { resumeSavedProcessing() }
        if monitorMeet { startMeetMonitoring() }
    }

    public var canReportTranscriptionProblem: Bool {
        guard let record else { return false }
        return record.endedAt != nil && !canStop && phase != .starting && !isProcessing(record.id)
    }

    public var transcriptionProblemReportSource: TranscriptionProblemReportSource? {
        guard canReportTranscriptionProblem, let record, let packageURL else { return nil }
        return makeTranscriptionProblemReport(record: record, packageURL: packageURL)
    }

    public func transcriptionProblemReportSource(for id: MeetingID) -> TranscriptionProblemReportSource? {
        guard !isProcessing(id), let saved = try? store.load(id), saved.endedAt != nil else { return nil }
        return makeTranscriptionProblemReport(record: saved, packageURL: store.packageURL(for: id))
    }

    private func makeTranscriptionProblemReport(record: MeetingRecord, packageURL: URL) -> TranscriptionProblemReportSource {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = "\(info["CFBundleShortVersionString"] as? String ?? "unknown") (\(info["CFBundleVersion"] as? String ?? "unknown"))"
        let stateURL = packageURL.appendingPathComponent("processing-state.json")
        let state = (try? Data(contentsOf: stateURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return TranscriptionProblemReportSource(record: record, packageURL: packageURL, appVersion: version,
            model: transcriptionProvider?.identifier ?? (state?["model"] as? String) ?? "Unknown", language: state?["language"] as? String ?? "auto")
    }

    public var isVaultConfigured: Bool { vaultRoot != nil }

    private static let exportedMeetingsPath = "02 Projects/Brain/Meetings"

    public var transcriptsFolderURL: URL {
        notesFolder ?? vaultRoot?.appendingPathComponent(Self.exportedMeetingsPath, isDirectory: true) ?? store.rootURL
    }

    public func configureTranscriptsFolder(_ url: URL) {
        guard !canStop, phase != .starting, phase != .processing else { return }
        do { try validateVaultFolder(url) } catch { return }
        guard !requiresSelectedTranscriptsFolder || TranscriptsFolderLocationPolicy.isAvailable(url) else {
            errorMessage = TranscriptsFolderError.unavailable.localizedDescription
            return
        }
        notesFolder = url.standardizedFileURL
        if requiresSelectedTranscriptsFolder {
            if [TranscriptsFolderError.selectionRequired.localizedDescription,
                TranscriptsFolderError.unavailable.localizedDescription].contains(errorMessage ?? "") { errorMessage = nil }
            if phase == .idle { status = "Ready to record a meeting locally." }
            resumeSavedProcessing()
        }
    }

    public func validateVaultFolder(_ url: URL) throws {
        if meetBridgeConfigured, MeetBridgeFolderPolicy.overlaps(url, meetInbox.root.deletingLastPathComponent()) {
            errorMessage = usesManagedMeetBridge ? "Choose an export folder outside Brain's internal storage." : MeetingWorkflowError.bridgeVaultOverlap.localizedDescription
            throw MeetingWorkflowError.bridgeVaultOverlap
        }
    }

    public func configureVault(_ url: URL?) {
        guard phase != .recording && phase != .paused && phase != .starting && phase != .processing else { return }
        if let url {
            do { try validateVaultFolder(url) } catch { return }
        }
        vaultRoot = url?.standardizedFileURL
        if phase == .review, let record {
            preview = nil
            do {
                let proposal = try BrainDraftRenderer.proposal(for: record, relativePath: Self.meetingNotePath(for: record))
                preview = try vaultRoot.map { try BrainVaultPublisher(vaultRoot: $0).preview(proposal) }
            } catch { errorMessage = error.localizedDescription }
        }
        if phase == .idle {
            status = vaultRoot == nil && !usesManagedMeetBridge
                ? "Choose the Brain folder in Settings before recording."
                : "Ready to record a meeting locally."
        }
    }

    public func start(title: String, meet: MeetBridgeSnapshot? = nil, nativeApplication: NativeCallApplication? = nil) async {
        if phase == .processing && canStart { reset() }
        guard phase == .idle, !isTerminating else { return }
        guard isTranscriptsFolderReady else {
            errorMessage = TranscriptsFolderError.selectionRequired.localizedDescription
            status = "Choose an Inbox folder in Settings before recording."
            return
        }
        guard notesFolder != nil || vaultRoot != nil || usesManagedMeetBridge else {
            fail(MeetingWorkflowError.vaultNotConfigured)
            return
        }
        if meet == nil && nativeApplication == nil { invalidateNativeCallObservation() }
        automaticMeeting = meet != nil
        nativeCallApplication = nativeApplication
        captureFinalized = false
        pendingMeetTitle = meet.flatMap { _ in MeetMeetingTitle.metadata(title) }
        if let meet {
            meetContext = MeetCaptureContext(title: usesManagedMeetBridge ? (pendingMeetTitle ?? "") : meet.title, participants: meet.participants)
            if let service = meet.webService { meetContext?.source = service.name + " via Chrome" }
        } else if let nativeApplication {
            meetContext = MeetCaptureContext(title: "\(nativeApplication.name) meeting", participants: [])
        } else { meetContext = nil }
        resetVisibleOutput()
        phase = .starting
        productMetrics.record(.scenarioStarted, step: "recording_requested")
        status = "Requesting the selected local audio permissions…"

        let cleanTitle = usesManagedMeetBridge ? (MeetMeetingTitle.metadata(title) ?? "") : title.trimmingCharacters(in: .whitespacesAndNewlines)
        let newRecord = MeetingRecord(
            title: cleanTitle.isEmpty ? "Untitled meeting" : cleanTitle,
            startedAt: Date(),
            participants: meet?.participants ?? [],
            captureContext: meetContext
        )
        currentTitle = newRecord.title
        let nativeStartRevision = nativeCallObservationRevision
        do {
            let packageURL = try store.create(newRecord)
            record = newRecord
            self.packageURL = packageURL
            try saveMeetContext()
            let started = try await capture.start(offset: 0, automatic: isAutomaticMeeting)
            activeChannels = started.channels
            checkpoint(newRecord, package: packageURL, offset: 0)
            warnings = started.warnings
            if nativeApplication != nil { warnings.append("System audio can include other Mac applications. Automatic transcription follows local call detection.") }
            if automaticMeeting { warnings.append("System audio can include other Mac applications. Capture requires a confirmed browser call.") }
            phase = .recording
            productMetrics.record(.stepCompleted, step: "capture_started", outcome: "success")
            let channels = started.channels.map(Self.channelName).joined(separator: " + ")
            status = "Recording \(channels)."
            // Disable/lock/leave may arrive while platform capture startup is suspended.
            if let nativeApplication, !isTerminating, !lifecycleReady || !permissionsReady() || !enabledNativeCallApplications.contains(nativeApplication) {
                await stopAndProcess(ownerRequested: false, waitForProcessing: false)
            }
            if nativeApplication == .faceTime, let observer = faceTimeCallObservation,
               nativeCallApplication == .faceTime, canStop, !isTerminating {
                let proof = await observer { [weak self] in self?.faceTimeObservationAllowed == true }
                let attributedAudio = (try? nativeCallActivity().duplex.contains(.faceTime)) == true
                let callStillConfirmed = proof.state == .joined || (!proof.state.confirmsEnd && attributedAudio)
                if record?.id == newRecord.id, nativeCallApplication == .faceTime, canStop,
                   !callStillConfirmed || nativeStartRevision != nativeCallObservationRevision {
                    await stopAndProcess(ownerRequested: false, waitForProcessing: false)
                }
            }
            if automaticMeeting && !isTerminating && !automaticProofReady() { await pauseAutomaticCapture(reason: "Joined proof unavailable during startup") }
        } catch {
            productMetrics.record(.stepFailed, step: "capture_started", outcome: "failed", errorClass: "capture")
            fail(error)
        }
    }

    public func stopAndProcess(ownerRequested: Bool = true, waitForProcessing: Bool = true) async {
        guard !isTerminating, canStop, var record, let packageURL else { return }
        if ownerRequested { invalidateNativeCallObservation() }
        if nativeCallApplication != nil {
            nativeCallPolicy.ownerStopped()
            nativeCallApplication = nil
        }
        if automaticMeeting, !ownerRequested, pendingMeetTitle == nil {
            pendingMeetTitle = meetInbox.snapshots().lazy.filter {
                $0.profile == self.selectedMeetProfile && $0.code == self.meetLifecycle.activeCode && $0.state == "left" && $0.isFresh(at: Date())
            }.compactMap { MeetMeetingTitle.metadata($0.title) }.first
        }
        let processingMeeting = ProcessingMeeting(profile: selectedMeetProfile, code: meetLifecycle.activeCode,
                                                  title: pendingMeetTitle, acceptsMetadata: ownerRequested)
        let wasRecording = phase == .recording
        if automaticMeeting { meetLifecycle.suppress() }
        if usesManagedMeetBridge && ownerRequested {
            if let code = meetLifecycle.activeCode, let profile = selectedMeetProfile,
               let policy = MeetSessionLifecycle(suppressing: code) {
                manuallyStoppedCalls["\(profile)/\(code)"] = (profile, policy)
            }
            for snapshot in meetInbox.snapshots() where snapshot.state == "joined" && snapshot.isFresh(at: Date()) {
                if let policy = MeetSessionLifecycle(suppressing: snapshot.code) {
                    manuallyStoppedCalls["\(snapshot.profile)/\(snapshot.code)"] = (snapshot.profile, policy)
                }
            }
            automationDefaults?.set(manuallyStoppedCalls.keys.sorted(), forKey: "BrainOwnerStoppedMeetCalls")
        }
        phase = .processing
        captureFinalized = false
        status = "Finishing transcript…"

        do {
            if wasRecording {
                try await finishCapture(&record)
                warnings += capture.stopWarnings
            }
            closeMeetGap(at: Date())
            meetContext?.captureWarnings = warnings
            record.captureContext = meetContext
            productMetrics.record(.stepCompleted, step: "capture_finalized", outcome: "success")
            record.endedAt = Date()
            mergeMeetTitle(into: &record)
            try saveMeetContext()
            self.record = record
            try store.save(record, packageURL: packageURL)
            try saveProcessingState("queued", packageURL: packageURL, language: .automatic)
            captureFinalized = true
            if isTerminating {
                try saveProcessingState("interrupted", packageURL: packageURL,
                    error: "Brain quit before processing. Saved text can be recovered after reopening.")
                return
            }
            if usesManagedMeetBridge {
                meetLifecycle = MeetSessionLifecycle()
                selectedMeetProfile = nil
            }
            let task = enqueueProcessing(record: record, packageURL: packageURL, language: .automatic, meeting: processingMeeting)
            if waitForProcessing { await task.value }
        } catch {
            if isTerminating {
                record.endedAt = record.endedAt ?? Date()
                captureFinalized = true
                try? saveProcessingState("interrupted", packageURL: packageURL,
                    error: "Transcript finalization was interrupted. Some text may be missing.")
            }
            mergeMeetTitle(into: &record)
            self.record = record
            try? saveMeetContext()
            try? store.save(record, packageURL: packageURL)
            productMetrics.record(.stepFailed, step: "review_prepared", outcome: "failed", errorClass: "processing")
            fail(error)
        }
    }

    @Published public private(set) var copyMessage: String?

    public func hasOriginalAudio(_ id: MeetingID) -> Bool {
        (try? store.load(id).audioEvidence.isEmpty) == false
    }

    public func retranscribeCopy(_ id: MeetingID, language: TranscriptionLanguage, model: SpeechModel = .selected) async {
        guard !isProcessing(id) else { return }
        guard isTranscriptsFolderReady, let folder = notesFolder else { copyMessage = "Choose an Inbox folder first."; return }
        guard var saved = try? store.load(id), saved.endedAt != nil, !saved.audioEvidence.isEmpty else {
            copyMessage = "Original audio is unavailable on this Mac."; return
        }
        let access = folder.startAccessingSecurityScopedResource()
        processingMeetings[id] = ProcessingMeeting(profile: nil, code: nil, title: nil)
        processingCount = processingMeetings.count
        copyMessage = "Re-transcribing a copy…"
        let previous = processingTail
        let task = Task { @MainActor in
            defer {
                if access { folder.stopAccessingSecurityScopedResource() }
                processingMeetings.removeValue(forKey: id)
                processingCount = processingMeetings.count
                if processingCount == 0 { processingTail = nil }
            }
            await previous?.value
            do {
                let provider: any TranscriptionProvider
                if let transcriptionProvider { provider = transcriptionProvider }
                else { provider = try Self.makeTranscriber(language: language.rawValue, model: model) }
                let started = Date()
                saved.transcript = try await provider.transcribe(record: saved, packageURL: store.packageURL(for: id))
                try Task.checkCancellation()
                guard saved.transcript.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                    copyMessage = "Original unchanged."; return
                }
                saved.recognitionModel = model.title
                saved.recognitionDuration = Date().timeIntervalSince(started)
                saved.synthesis = nil
                let date = URL(fileURLWithPath: Self.meetingNotePath(for: saved)).lastPathComponent.prefix(15)
                let name = "\(date) Re-transcribed \(UUID().uuidString.prefix(8)).md"
                try MeetingValidator.validate(saved)
                let markdown = BrainDraftRenderer.render(saved, noteID: MeetingID(rawValue: UUID()))
                try Data(markdown.utf8).write(to: folder.appendingPathComponent(name), options: .withoutOverwriting)
                copyMessage = "New transcript saved in Inbox. Original unchanged."
            } catch { copyMessage = "Could not save a copy. " + error.localizedDescription }
        }
        processingTail = task
        await task.value
    }

    public func retranscribe(language: TranscriptionLanguage) async {
        guard canRetranscribe, let record, let packageURL else { return }
        let previousRecord = record
        phase = .processing
        captureFinalized = true
        errorMessage = nil
        productMetrics.record(.recoveryAttempted, step: "retranscription", outcome: language.rawValue)
        do {
            try saveProcessingState("queued", packageURL: packageURL, language: language)
            let meeting = ProcessingMeeting(profile: nil, code: nil, title: record.captureContext.flatMap { MeetMeetingTitle.metadata($0.title) })
            await enqueueProcessing(record: record, packageURL: packageURL, language: language, meeting: meeting, rollback: previousRecord).value
        } catch {
            phase = .review
            errorMessage = error.localizedDescription
        }
    }

    public func prepareReviewedMarkdownFile() throws -> URL {
        guard canShareReviewedNote, let packageURL, !destinationPath.isEmpty else {
            throw CocoaError(.fileNoSuchFile)
        }
        let filename = URL(fileURLWithPath: destinationPath).lastPathComponent
        if let notesFolder, let record {
            let file = try TranscriptNoteFile(packageURL: packageURL, searchFolders: connectedTranscriptFolders, requiresUserDocumentLocation: requiresSelectedTranscriptsFolder).save(record: record, folder: notesFolder, filename: filename)
            destinationPath = file.path(percentEncoded: false)
            return file
        }
        let file = packageURL.appendingPathComponent(filename)
        try draftMarkdown.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    public func markdownForSharing() throws -> String {
        guard canShareReviewedNote else { throw CocoaError(.fileNoSuchFile) }
        if let notesFolder, let record, let packageURL {
            return try TranscriptNoteFile(packageURL: packageURL, searchFolders: connectedTranscriptFolders, requiresUserDocumentLocation: requiresSelectedTranscriptsFolder).contents(record: record, folder: notesFolder,
                filename: URL(fileURLWithPath: destinationPath).lastPathComponent)
        }
        return draftMarkdown
    }

    @discardableResult
    public func saveReviewedNote() throws -> URL {
        let localFile = try prepareReviewedMarkdownFile()
        if notesFolder != nil {
            phase = .published
            status = "Saved."
            return localFile
        }
        guard let vaultRoot, let record else {
            status = "Saved in Brain."
            return localFile
        }
        let publisher = BrainVaultPublisher(vaultRoot: vaultRoot)
        let proposal = try BrainDraftRenderer.proposal(for: record, relativePath: Self.meetingNotePath(for: record))
        let reviewed = try publisher.preview(proposal)
        let exportedFile = try publisher.publish(reviewed, approvedKey: proposal.approvalKey)
        preview = reviewed
        phase = .published
        status = "Saved to \(vaultRoot.lastPathComponent)."
        productMetrics.record(.scenarioCompleted, step: "note_published", outcome: "success")
        return exportedFile
    }

    public func publishReviewedDraft() {
        guard canPublish, let preview, let vaultRoot else { return }
        do {
            _ = try BrainVaultPublisher(vaultRoot: vaultRoot).publish(
                preview,
                approvedKey: preview.proposal.approvalKey
            )
            phase = .published
            productMetrics.record(.scenarioCompleted, step: "note_published", outcome: "success")
            destinationPath = preview.proposal.relativePath
            status = "Published one new, reviewed meeting note to Brain."
        } catch {
            productMetrics.record(.stepFailed, step: "note_published", outcome: "failed", errorClass: "publication")
            fail(error)
        }
    }

    @discardableResult
    public func deleteReviewedRecording(expectedID: MeetingID) -> Bool {
        guard canDeleteReviewedRecording, let record, record.id == expectedID else { return false }
        do {
            if let notesFolder, let packageURL {
                try TranscriptNoteFile(packageURL: packageURL, searchFolders: connectedTranscriptFolders, requiresUserDocumentLocation: requiresSelectedTranscriptsFolder).delete(record: record, folder: notesFolder,
                    filename: URL(fileURLWithPath: Self.meetingNotePath(for: record)).lastPathComponent) {
                    try store.moveToTrash(record.id)
                }
            } else { try store.moveToTrash(record.id) }
            meetDrafts.removeAll { $0.id == record.id }
            reset()
            refreshMeetDrafts()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Synchronous durable checkpoint before the application starts its bounded exit.
    public func checkpointForTermination() {
        isTerminating = true
        for id in processingMeetings.keys {
            try? saveProcessingState("interrupted", packageURL: store.packageURL(for: id),
                error: "Brain quit during processing. Retry processing to recover. Some unfinished work may be missing.")
        }
        if (canStop || phase == .starting || (phase == .processing && !captureFinalized)), var record, let packageURL {
            record.endedAt = Date()
            record.captureContext = meetContext
            self.record = record
            try? store.save(record, packageURL: packageURL)
            try? saveProcessingState("interrupted", packageURL: packageURL,
                error: "Brain quit during capture. The last words may be missing.")
            rememberDraft(record)
        }
    }

    /// The application also schedules an independent exit deadline. This operation
    /// may be interrupted at that deadline, leaving the checkpoint above intact.
    public func finalizeCaptureForTermination() async {
        guard isTerminating else { return }
        // Stop may already own finalization when the user requests Quit.
        while phase == .starting || (phase == .processing && !captureFinalized) {
            try? await Task.sleep(for: .milliseconds(25))
        }
        guard canStop, var record, let packageURL else { return }
        do {
            if phase == .recording { try await finishCapture(&record) }
            closeMeetGap(at: Date())
            record.endedAt = Date()
            record.captureContext = meetContext
            self.record = record
            try store.save(record, packageURL: packageURL)
            try saveMeetContext()
            try saveProcessingState("interrupted", packageURL: packageURL,
                error: "Brain quit before processing finished. Check the saved transcript.")
        } catch {
            try? saveProcessingState("interrupted", packageURL: packageURL,
                error: "Transcript finalization was interrupted. Some text may be missing.")
        }
    }

    public func reset() {
        guard phase != .recording && phase != .paused && phase != .starting,
              phase != .processing || captureFinalized else { return }
        automaticMeeting = false
        nativeCallApplication = nil
        meetContext = nil
        pendingMeetTitle = nil
        record = nil
        packageURL = nil
        preview = nil
        currentTitle = ""
        activeChannels = []
        captureFinalized = false
        resetVisibleOutput()
        phase = .idle
        status = "Ready to record a meeting locally."
    }

    public func recordReviewOpened() {
        guard phase == .review || phase == .published else { return }
        productMetrics.record(.reviewOpened, step: "review_window")
    }

    private func fail(_ error: Error) {
        phase = .failed
        errorMessage = error.localizedDescription
        status = "Stopped safely. Completed local evidence was not deleted."
    }

    private func resetVisibleOutput() {
        warnings = []
        transcriptText = ""
        summaryText = ""
        draftMarkdown = ""
        destinationPath = ""
        insights = []
        errorMessage = nil
    }

    public func isProcessing(_ id: MeetingID) -> Bool { processingMeetings[id] != nil }

    public var canRetrySavedRecording: Bool {
        !isTerminating && isTranscriptsFolderReady && !canStop && phase != .starting && !isImporting && (phase != .processing || captureFinalized)
    }

    public func refreshUnprocessedRecordings() {
        unprocessedRecordings = UnprocessedRecording.scan(store: store, activeIDs: Set(processingMeetings.keys))
            .filter { !((canStop || phase == .starting || (phase == .processing && !captureFinalized)) && $0.id == record?.id) }
    }

    /// Retry directly from the audio package, including a recording which never
    /// produced a note. Opening a draft first would publish an empty Markdown file.
    public func retrySavedRecording(_ id: MeetingID, language: TranscriptionLanguage = .automatic) async {
        guard canRetrySavedRecording, !isProcessing(id) else { return }
        refreshUnprocessedRecordings()
        guard unprocessedRecordings.contains(where: { $0.id == id && $0.canRetry }),
              let saved = try? store.load(id) else { return }
        let package = store.packageURL(for: id)
        do {
            try saveProcessingState("queued", packageURL: package, language: language)
            productMetrics.record(.recoveryAttempted, step: "retranscription", outcome: language.rawValue)
            if record?.id == id {
                phase = .processing
                captureFinalized = true
                errorMessage = nil
            }
            await enqueueProcessing(record: saved, packageURL: package, language: language,
                meeting: ProcessingMeeting(profile: nil, code: nil, title: saved.captureContext?.title), rollback: saved).value
        } catch {
            errorMessage = error.localizedDescription
            refreshUnprocessedRecordings()
        }
    }

    private func saveProcessingState(_ state: String, packageURL: URL, error: String? = nil, language: TranscriptionLanguage? = nil) throws {
        let file = packageURL.appendingPathComponent("processing-state.json")
        var value = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        value["version"] = 1
        value["state"] = state
        value["updatedAt"] = Date().timeIntervalSince1970
        value.removeValue(forKey: "error")
        if state == "processing" {
            value["model"] = SpeechModel.selected.title
        }
        if let language { value["language"] = language.rawValue }
        if let error { value["error"] = error }
        try JSONSerialization.data(withJSONObject: value).write(to: packageURL.appendingPathComponent("processing-state.json"), options: .atomic)
    }

    private func resumeSavedProcessing() {
        guard isTranscriptsFolderReady else { return }
        for draft in meetDrafts where !isProcessing(draft.id) {
            let package = store.packageURL(for: draft.id)
            guard let data = try? Data(contentsOf: package.appendingPathComponent("processing-state.json")),
                  let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let name = state["state"] as? String, ["queued", "processing", "interrupted"].contains(name),
                  let saved = try? store.load(draft.id), (!saved.audioEvidence.isEmpty || !saved.transcript.isEmpty) else { continue }
            let language = (state["language"] as? String).flatMap(TranscriptionLanguage.init(rawValue:)) ?? .automatic
            _ = enqueueProcessing(record: saved, packageURL: package, language: language,
                meeting: ProcessingMeeting(profile: nil, code: nil, title: saved.captureContext?.title))
        }
    }

    private func rememberDraft(_ record: MeetingRecord) {
        guard record.captureContext != nil || usesManagedMeetBridge || notesFolder != nil else { return }
        let draft = MeetLocalDraft(id: record.id, title: record.title)
        if let index = meetDrafts.firstIndex(where: { $0.id == record.id }) { meetDrafts[index] = draft }
        else { meetDrafts.append(draft) }
    }

    private func enqueueProcessing(
        record: MeetingRecord, packageURL: URL, language: TranscriptionLanguage,
        meeting: ProcessingMeeting, rollback: MeetingRecord? = nil
    ) -> Task<Void, Never> {
        let destinationVault = vaultRoot
        let destinationNotesFolder = notesFolder
        let hasNotesAccess = destinationNotesFolder?.startAccessingSecurityScopedResource() == true
        let hasVaultAccess = destinationVault?.startAccessingSecurityScopedResource() == true
        let reviewRequired = destinationNotesFolder != nil || record.captureContext != nil || requiresReviewBeforePublishing || usesManagedMeetBridge
        processingMeetings[record.id] = meeting
        processingCount = processingMeetings.count
        rememberDraft(record)
        refreshUnprocessedRecordings()
        let previous = processingTail
        let task = Task { @MainActor [weak self] in
            defer {
                if hasVaultAccess { destinationVault?.stopAccessingSecurityScopedResource() }
                if hasNotesAccess { destinationNotesFolder?.stopAccessingSecurityScopedResource() }
            }
            await previous?.value
            guard let self, !self.isTerminating else { return }
            var working = record
            defer {
                self.processingMeetings.removeValue(forKey: record.id)
                self.processingCount = self.processingMeetings.count
                if self.processingCount == 0 { self.processingTail = nil }
                self.refreshUnprocessedRecordings()
            }
            do {
                try self.saveProcessingState("processing", packageURL: packageURL)
                self.refreshUnprocessedRecordings()
                try await self.deriveAndPrepareReview(record: &working, packageURL: packageURL, language: language,
                                                     destinationVault: destinationVault, destinationNotesFolder: destinationNotesFolder,
                                                     reviewRequired: reviewRequired)
                try self.saveProcessingState("completed", packageURL: packageURL)
                if self.interruptedRecordingCount > 0 { self.refreshMeetDrafts() }
            } catch {
                if let rollback { working = rollback }
                self.mergeMeetTitle(into: &working)
                try? self.saveMeetContext(working, packageURL: packageURL)
                try? self.store.save(working, packageURL: packageURL)
                try? self.saveProcessingState("failed", packageURL: packageURL, error: error.localizedDescription)
                self.rememberDraft(working)
                self.productMetrics.record(.stepFailed, step: rollback == nil ? "review_prepared" : "retranscription",
                                           outcome: "failed", errorClass: (rollback == nil ? "processing" : "transcription"))
                if self.record?.id == working.id {
                    self.record = working
                    if rollback != nil {
                        self.phase = .review
                        self.status = "Re-transcription failed. Review the saved recording or try again."
                        self.errorMessage = error.localizedDescription
                    } else { self.fail(error) }
                }
            }
        }
        processingTail = task
        return task
    }

    private func checkpoint(_ base: MeetingRecord, package: URL, offset: TimeInterval) {
        guard capture is LocalMeetingCaptureService else { return }
        let file = TranscriptNoteFile(packageURL: package, searchFolders: connectedTranscriptFolders,
                                      requiresUserDocumentLocation: requiresSelectedTranscriptsFolder)
        let name = URL(fileURLWithPath: Self.meetingNotePath(for: base)).lastPathComponent
        let folder = notesFolder
        let storage = store
        LivePreview.shared.checkpoint { parts in
            var draft = base
            draft.transcript += parts.map {
                TranscriptSegment(channel: $0.system ? .systemAudio : .microphone,
                                  startTime: offset + $0.start, endTime: offset + $0.end, text: $0.text)
            }
            try storage.save(draft, packageURL: package)
            if let folder {
                try file.update(record: draft, folder: folder, filename: name, checkpoint: true)
            }
        }
    }

    private func finishCapture(_ record: inout MeetingRecord) async throws {
        record.transcript += try await capture.stop()
        record.recognitionModel = SpeechModel.selected.title
    }

    private func deriveAndPrepareReview(
        record: inout MeetingRecord,
        packageURL: URL,
        language: TranscriptionLanguage,
        destinationVault: URL?,
        destinationNotesFolder: URL?,
        reviewRequired: Bool
    ) async throws {
        if self.record?.id == record.id {
            status = language == .automatic
                ? "Detecting language and transcribing locally…"
                : "Re-transcribing locally in \(language.displayName)…"
        }
        if record.audioEvidence.isEmpty {
            guard !record.transcript.isEmpty else {
                throw LocalMeetingCaptureError.noCaptureChannel("No transcript was produced.")
            }
        } else {
            let transcriber: any TranscriptionProvider
            if let transcriptionProvider { transcriber = transcriptionProvider }
            else { transcriber = try Self.makeTranscriber(language: language.rawValue) }
            let started = Date()
            let chosen = SpeechModel.selected
            record.transcript = try await transcriber.transcribe(record: record, packageURL: packageURL)
            record.recognitionModel = chosen.title
            record.recognitionDuration = Date().timeIntervalSince(started)
        }
        mergeMeetTitle(into: &record)
        try saveMeetContext(record, packageURL: packageURL)
        try store.save(record, packageURL: packageURL)
        if self.record?.id == record.id {
            transcriptText = Self.reviewTranscript(record)
            status = "Building an evidence-linked summary…"
        }
        record.synthesis = try await ExtractiveSummaryProvider().synthesize(record: record)
        mergeMeetTitle(into: &record)
        try saveMeetContext(record, packageURL: packageURL)
        if usesManagedMeetBridge && MeetMeetingTitle.metadata(record.title) == nil,
           let speech = record.transcript.first(where: { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            let summary = record.synthesis?.insights.first(where: { $0.kind == .decision || $0.kind == .actionItem })?.text ?? record.synthesis?.overview ?? speech.text
            record.title = String(summary.split(whereSeparator: \.isWhitespace).prefix(10).joined(separator: " ").prefix(72))
            if self.record?.id == record.id { currentTitle = record.title }
        }
        try store.save(record, packageURL: packageURL)

        let relativePath = Self.meetingNotePath(for: record)
        let proposal = try BrainDraftRenderer.proposal(for: record, relativePath: relativePath)
        let noteFile: URL?
        if let destinationNotesFolder {
            noteFile = try TranscriptNoteFile(packageURL: packageURL, searchFolders: connectedTranscriptFolders, requiresUserDocumentLocation: requiresSelectedTranscriptsFolder).update(record: record, folder: destinationNotesFolder,
                filename: URL(fileURLWithPath: relativePath).lastPathComponent)
        } else {
            noteFile = nil
            try Data(proposal.markdown.utf8).write(to: packageURL.appendingPathComponent("publication-preview.md"), options: .atomic)
        }
        let preview: BrainPublicationPreview?
        if let destinationVault {
            let publisher = BrainVaultPublisher(vaultRoot: destinationVault)
            preview = try publisher.preview(proposal)
            if !reviewRequired, let preview {
                _ = try publisher.publish(preview, approvedKey: proposal.approvalKey)
            }
        } else if usesManagedMeetBridge || destinationNotesFolder != nil { preview = nil }
        else { throw MeetingWorkflowError.vaultNotConfigured }

        if let driveCopies, noteFile != nil, !record.transcript.isEmpty {
            let text = Self.reviewTranscript(record)
            let id = record.id.rawValue
            let started = record.startedAt
            Task { await driveCopies.enqueue(id: id, started: started, source: "Mac", text: text) }
        }
        rememberDraft(record)
        productMetrics.record(
            .stepCompleted,
            step: "review_prepared",
            outcome: reviewRequired ? "review" : (preview?.status == .alreadyPublished ? "already_published" : "published")
        )
        if !reviewRequired {
            productMetrics.record(
                .scenarioCompleted, step: "note_published",
                outcome: preview?.status == .alreadyPublished ? "already_published" : "success"
            )
        }
        if self.record?.id == record.id {
            self.record = record
            self.preview = preview
            summaryText = record.synthesis?.overview ?? ""
            insights = record.synthesis?.insights ?? []
            draftMarkdown = proposal.markdown
            destinationPath = noteFile?.path(percentEncoded: false) ?? proposal.relativePath
        }
        guard self.record?.id == record.id else { return }
        phase = reviewRequired ? .review : .published
        if reviewRequired {
            status = noteFile == nil ? "Local draft ready. Review before publishing to Brain." : "Transcript saved. Review when you’re ready."
            return
        }
        status = preview?.status == .alreadyPublished
            ? "This exact meeting note is already present in Brain."
            : "Transcription complete. The note was saved to Brain automatically."
    }

    private func mergeMeetTitle(into record: inout MeetingRecord) {
        let isCurrent = self.record?.id == record.id
        guard usesManagedMeetBridge, record.captureContext != nil, MeetMeetingTitle.metadata(record.title) == nil,
              let title = processingMeetings[record.id]?.title ?? (isCurrent ? pendingMeetTitle : nil) else { return }
        record.title = title
        record.captureContext?.title = title
        if isCurrent {
            meetContext?.title = title
            currentTitle = title
        }
    }

    private static func makeTranscriber(language: String, model: SpeechModel = .selected) throws -> LocalTinyTranscriber {
        LocalTinyTranscriber(configuration: LocalSpeechConfiguration(modelURL: try model.url(), language: language))
    }

    private static func defaultApplicationSupportRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("Brain", isDirectory: true)
    }

    private static func defaultVaultRoot() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/iCloud~md~obsidian/Documents/brain", isDirectory: true)
    }

    private static func meetingNotePath(for record: MeetingRecord) -> String {
        let calendar = Calendar(identifier: .gregorian)
        let year = calendar.component(.year, from: record.startedAt)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        let title = record.title.components(separatedBy: .controlCharacters).joined(separator: " ")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var fileTitle = title
        if fileTitle.utf8.count > 226 {
            fileTitle = ""
            for character in title {
                let part = String(character)
                if fileTitle.utf8.count + part.utf8.count > 226 { break }
                fileTitle += part
            }
            if fileTitle.isEmpty { fileTitle = "Meeting" }
        }
        return "\(exportedMeetingsPath)/\(year)/\(formatter.string(from: record.startedAt)) \(fileTitle) \(record.id.description.prefix(8)).md"
    }

    private static func reviewTranscript(_ record: MeetingRecord) -> String {
        let transcript = record.transcript.map {
            "[\(clock($0.startTime))–\(clock($0.endTime))] \(channelName($0.channel)): \($0.text)"
        }.joined(separator: "\n")
        let gaps = (record.captureContext?.gaps ?? []).map {
            "[\(clock($0.start))–\($0.end.map(clock) ?? "open")] CAPTURE GAP: \($0.reason)"
        }.joined(separator: "\n")
        return gaps.isEmpty ? transcript : gaps + "\n\n" + transcript
    }

    private static func clock(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval.rounded(.down)))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    private static func channelName(_ channel: AudioChannel) -> String {
        switch channel {
        case .microphone: "Microphone"
        case .systemAudio: "System audio"
        }
    }
}

extension MeetingWorkflowController {
    public func importRecordings(fromRoot root: URL) async {
        guard !isImporting, !isTerminating else { return }
        isImporting = true
        let scoped = root.startAccessingSecurityScopedResource()
        defer {
            if scoped { root.stopAccessingSecurityScopedResource() }
            isImporting = false
        }
        do {
            let source = root.lastPathComponent == "Meetings" ? root : root.appendingPathComponent("Meetings", isDirectory: true)
            let folders = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                .filter { UUID(uuidString: $0.lastPathComponent) != nil }
            var imported = 0
            var existing = 0
            var failed = 0
            for folder in folders {
                guard !isTerminating else { break }
                do {
                    if try await Self.importPackage(store: store, source: folder) { imported += 1 }
                    else { existing += 1 }
                } catch { failed += 1 }
            }
            refreshMeetDrafts()
            importStatus = "Imported \(imported), already present \(existing), could not import \(failed). Original data is preserved."
            if !isTerminating { resumeSavedProcessing() }
        } catch { importStatus = "Could not import recordings. Select the previous Brain data folder or its Meetings folder." }
    }

    @concurrent private static func importPackage(store: MeetingPackageStore, source: URL) async throws -> Bool {
        try store.importPackage(from: source)
    }

    public func restoreDeletedRecording(_ id: MeetingID) {
        guard !isProcessing(id) else { return }
        do {
            try store.restoreFromTrash(id)
            refreshMeetDrafts()
        } catch { errorMessage = error.localizedDescription }
    }

    public func refreshMeetDrafts() {
        refreshUnprocessedRecordings()
        let deletedStore = MeetingPackageStore(rootURL: store.trashRootURL)
        let deleted = (try? FileManager.default.contentsOfDirectory(at: store.trashRootURL, includingPropertiesForKeys: nil)) ?? []
        deletedDrafts = deleted.compactMap { folder in
            guard let uuid = UUID(uuidString: folder.lastPathComponent), let saved = try? deletedStore.load(MeetingID(rawValue: uuid)) else { return nil }
            return MeetLocalDraft(id: saved.id, title: saved.title)
        }.sorted { $0.title < $1.title }

        guard let folders = try? FileManager.default.contentsOfDirectory(at: store.rootURL,
            includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let recent = folders.sorted {
            let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lhs > rhs
        }.prefix(200)
        interruptedRecordingCount = 0
        meetDrafts = recent.compactMap { folder in
            guard let rawID = UUID(uuidString: folder.lastPathComponent),
                  let saved = try? store.load(MeetingID(rawValue: rawID)),
                  (saved.captureContext != nil || usesManagedMeetBridge || notesFolder != nil), saved.endedAt != nil else { return nil }
            if let data = try? Data(contentsOf: folder.appendingPathComponent("processing-state.json")),
               let state = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["state"] as? String,
               ["queued", "processing", "interrupted"].contains(state), !isProcessing(saved.id) {
                interruptedRecordingCount += 1
            }
            return MeetLocalDraft(id: saved.id, title: saved.title)
        }
    }

    public func openMeetDraft(_ id: MeetingID) {
        guard phase != .recording && phase != .paused && phase != .starting,
              phase != .processing || captureFinalized else { return }
        guard !isProcessing(id) else { return }
        do {
            let saved = try store.load(id)
            guard saved.captureContext != nil || usesManagedMeetBridge || notesFolder != nil else { return }
            let proposal = try BrainDraftRenderer.proposal(for: saved, relativePath: Self.meetingNotePath(for: saved))
            let reviewedPreview = try vaultRoot.map { try BrainVaultPublisher(vaultRoot: $0).preview(proposal) }
            guard reviewedPreview != nil || usesManagedMeetBridge || notesFolder != nil else { throw MeetingWorkflowError.vaultNotConfigured }
            automaticMeeting = saved.captureContext != nil
            record = saved
            packageURL = store.packageURL(for: id)
            meetContext = saved.captureContext
            pendingMeetTitle = saved.captureContext.flatMap { MeetMeetingTitle.metadata($0.title) }
            warnings = saved.captureContext?.captureWarnings ?? []
            errorMessage = nil
            activeChannels = []
            preview = reviewedPreview
            currentTitle = saved.title
            summaryText = saved.synthesis?.overview ?? ""
            insights = saved.synthesis?.insights ?? []
            transcriptText = Self.reviewTranscript(saved)
            draftMarkdown = proposal.markdown
            if let notesFolder {
                let note = try TranscriptNoteFile(packageURL: store.packageURL(for: id), searchFolders: connectedTranscriptFolders, requiresUserDocumentLocation: requiresSelectedTranscriptsFolder).save(record: saved, folder: notesFolder,
                    filename: URL(fileURLWithPath: proposal.relativePath).lastPathComponent)
                destinationPath = note.path(percentEncoded: false)
            } else { destinationPath = proposal.relativePath }
            phase = .review
            status = notesFolder == nil ? "Saved local Meet draft. Review before publishing." : "Transcript saved. Review when you’re ready."
            if let data = try? Data(contentsOf: store.packageURL(for: id).appendingPathComponent("processing-state.json")),
               let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let state = value["state"] as? String, state != "completed" {
                status = "Processing was interrupted or failed. Re-transcribe this saved recording to retry."
                errorMessage = value["error"] as? String
            }
        } catch { errorMessage = error.localizedDescription }
    }

    public func prepareChromeConnection(at url: URL, extensionSource: URL) throws {
        guard !isTerminating, !canStop, phase != .starting, let bridgeAccess else { return }
        if let vaultRoot, MeetBridgeFolderPolicy.overlaps(url, vaultRoot) {
            throw MeetingWorkflowError.bridgeVaultOverlap
        }
        do {
            try ChromeConnectionFiles.prepare(at: url, extensionSource: extensionSource)
            try bridgeAccess.select(url)
            meetInbox = MeetBridgeInbox(root: url.appendingPathComponent("BrainMeetSnapshots", isDirectory: true))
            meetBridgePath = meetInbox.root.path
            meetBridgeConfigured = true
            selectedMeetProfile = nil
            extensionConnectionStatus = "Waiting for Chrome permission and connection"
            errorMessage = nil
        } catch {
            errorMessage = "Choose an empty dedicated folder for the Chrome connection, or the folder previously prepared by Brain."
            throw error
        }
    }

    /// Profile discovery is explicit; no default profile or persistent opt-in.
    public func selectMeetBridgeFolder(_ url: URL) throws {
        guard phase != .starting && phase != .recording && phase != .paused && phase != .processing else { return }
        if let vaultRoot, MeetBridgeFolderPolicy.overlaps(url, vaultRoot) {
            meetAutomationStatus = MeetingWorkflowError.bridgeVaultOverlap.localizedDescription
            throw MeetingWorkflowError.bridgeVaultOverlap
        }
        disableMeetAutomation()
        guard let bridgeAccess else { return }
        do { try bridgeAccess.select(url) }
        catch {
            meetAutomationStatus = "Could not access the local bridge folder. Choose it again."
            throw error
        }
        let root = url.appendingPathComponent("BrainMeetSnapshots", isDirectory: true)
        meetInbox = MeetBridgeInbox(root: root)
        meetBridgePath = root.path
        meetBridgeConfigured = true
        meetProfiles = []
        selectedMeetProfile = nil
    }

    public func discoverMeetProfiles() {
        guard meetBridgeConfigured else {
            meetAutomationStatus = "Choose a dedicated local bridge folder first."
            return
        }
        meetProfiles = Array(Set(meetInbox.snapshots().filter { $0.isFresh(at: Date()) }.map(\.profile))).sorted()
        meetAutomationStatus = meetProfiles.isEmpty ? "No fresh Chrome bridge signal. Check the extension and local host." : "Choose the Chrome profile to allow for this Brain session."
    }

    public var detectedMeetingTitle: String {
        let joined = meetInbox.snapshots().filter { $0.state == "joined" && $0.isFresh(at: Date()) }
        guard Set(joined.map(\.code)).count == 1, Set(joined.map(\.profile)).count == 1 else { return "" }
        return joined.lazy.compactMap { MeetMeetingTitle.metadata($0.title) }.first ?? ""
    }

    public func setAutomaticMeetRecording(_ enabled: Bool) {
        guard usesManagedMeetBridge else { return }
        automationDefaults?.set(enabled, forKey: "BrainAutomaticallyRecordMeet")
        meetAutomationEnabled = enabled
        Task { await pollMeet() }
    }

    var localChromeRoot: URL {
        store.rootURL.deletingLastPathComponent().appendingPathComponent("MeetLocalConnection", isDirectory: true)
    }

    func prepareLocalChromeListener() throws {
        // Called only after exclusive listener readiness, before accepting requests.
        try MeetLocalInbox(root: localChromeRoot.appendingPathComponent("BrainMeetSnapshots", isDirectory: true)).removeSignals()
        if usesLocalChromeConnection { meetBridgeConfigured = true }
    }

    func acceptLocalChromeMessage(_ body: Data, identity: MeetLocalIdentity) async throws -> Data {
        guard usesManagedMeetBridge, !isTerminating else { throw CocoaError(.userCancelled) }
        let local = MeetLocalInbox(root: localChromeRoot.appendingPathComponent("BrainMeetSnapshots", isDirectory: true))
        try local.receive(body, identity: identity)
        if !usesLocalChromeConnection {
            guard canStart || canReplaceFinishedSession else {
                return try JSONSerialization.data(withJSONObject: ["ok": true, "app": "finish-current-call", "profile": identity.profile,
                    "receivedAt": Date().timeIntervalSince1970])
            }
            // A new store identity/profile must not restart a call stopped by the owner.
            let stoppedCodes = Set(manuallyStoppedCalls.values.compactMap { $0.policy.activeCode })
            for code in stoppedCodes {
                let key = "\(identity.profile)/\(code)"
                if let policy = MeetSessionLifecycle(suppressing: code), manuallyStoppedCalls[key] == nil {
                    manuallyStoppedCalls[key] = (identity.profile, policy)
                }
            }
            let current = manuallyStoppedCalls.keys.filter { $0.hasPrefix(identity.profile + "/") }.sorted()
            let previous = manuallyStoppedCalls.keys.filter { !$0.hasPrefix(identity.profile + "/") }.sorted()
            automationDefaults?.set(Array((current + previous).prefix(64)), forKey: "BrainOwnerStoppedMeetCalls")
            try Data([1]).write(to: localChromeRoot.appendingPathComponent("active"), options: .atomic)
            meetInbox = MeetBridgeInbox(root: local.root)
            meetBridgePath = local.root.path
            meetBridgeConfigured = true
            meetLifecycle = MeetSessionLifecycle()
            selectedMeetProfile = nil
            usesLocalChromeConnection = true
        }
        await pollMeet()
        let message = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        if message?["type"] as? String == "control" {
            if message?["action"] as? String == "stop", canStop {
                await stopAndProcess(ownerRequested: true, waitForProcessing: false)
            } else if message?["action"] as? String == "start", !canStop,
                      phase != .starting, phase != .processing || canStart {
                reset()
                await start(title: detectedMeetingTitle)
            }
        }
        updateManagedConnection(snapshots: meetInbox.snapshots())
        let file = local.root.appendingPathComponent("app-status.json")
        let status = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        return try JSONSerialization.data(withJSONObject: ["ok": true, "app": status?["state"] as? String ?? "offline",
            "features": ["recording-control", "automatic-connection", "direct-transcripts"],
            "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development",
            "canStart": isTranscriptsFolderReady && !canStop && phase != .starting && (phase != .processing || canStart), "canStop": canStop,
            "profile": identity.profile, "receivedAt": Date().timeIntervalSince1970])
    }

    func disconnectLocalChrome() async throws {
        let local = MeetLocalInbox(root: localChromeRoot.appendingPathComponent("BrainMeetSnapshots", isDirectory: true))
        var failure: Error?
        do {
            try local.removeSignals()
            try FileManager.default.createDirectory(at: localChromeRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data([1]).write(to: localChromeRoot.appendingPathComponent("active"), options: .atomic)
        } catch { failure = error }
        if automaticMeeting && canStop { await stopAndProcess(ownerRequested: true, waitForProcessing: false) }
        bridgeAccess?.forget()
        usesLocalChromeConnection = true
        meetInbox = MeetBridgeInbox(root: local.root)
        meetBridgePath = local.root.path
        meetBridgeConfigured = true
        extensionConnectionStatus = "Not connected"
        await pollMeet()
        if let failure { throw failure }
    }

    public func checkMeetConnection() async { await pollMeet() }

    private func updateManagedConnection(snapshots: [MeetBridgeSnapshot]) {
        let connections = meetInbox.connections()
        connectedExtensionVersion = connections.first?.extensionVersion
        meetProfiles = Array(Set(connections.map(\.profile))).sorted()
        let joined = snapshots.filter { $0.state == "joined" && $0.isFresh(at: Date()) }
        for (id, var meeting) in processingMeetings where meeting.acceptsMetadata && meeting.title == nil {
            if let title = joined.lazy.filter({ $0.profile == meeting.profile && $0.code == meeting.code })
                .compactMap({ MeetMeetingTitle.metadata($0.title) }).first {
                meeting.title = title
                if record?.id == id { currentTitle = title }
            }
            let sameCall = snapshots.filter { $0.profile == meeting.profile && $0.code == meeting.code && $0.isFresh(at: Date()) }
            if !sameCall.contains(where: { $0.state == "joined" }), sameCall.contains(where: { $0.state == "left" }) {
                meeting.acceptsMetadata = false
            }
            processingMeetings[id] = meeting
        }
        if meetLifecycle.activeCode == nil {
            let candidates = Set(joined.map(\.profile))
            if candidates.count == 1, let candidate = joined.first?.profile, meetProfiles.contains(candidate) {
                selectedMeetProfile = candidate
            } else { selectedMeetProfile = nil }
        }
        // Polling may run while transcription owns a finalized local record copy.
        // Retain only the title here and merge it at the processing checkpoints.
        if automaticMeeting, pendingMeetTitle == nil, let record, MeetMeetingTitle.metadata(record.title) == nil,
           let title = joined.lazy.filter({ $0.profile == self.selectedMeetProfile && $0.code == self.meetLifecycle.activeCode })
            .compactMap({ MeetMeetingTitle.metadata($0.title) }).first {
            pendingMeetTitle = title
            currentTitle = title
        }
        let conflict = Set(joined.map(\.profile)).count > 1 || Set(joined.map(\.code)).count > 1
        let state: String
        switch phase {
        case .recording: state = "recording"
        case .paused:
            if conflict { state = "conflict" }
            else { state = recordingPermissionsReady ? "paused" : "permissions-needed" }
        case .starting, .processing: state = "processing"
        case .failed: state = "error"
        default:
            if !anyWebAutomation { state = "automation-off" }
            else if !recordingPermissionsReady { state = "permissions-needed" }
            else if conflict { state = "conflict" }
            else if joined.contains(where: { manuallyStoppedCalls["\($0.profile)/\($0.code)"] != nil }) { state = "stopped" }
            else { state = "ready" }
        }
        do { try meetInbox.publishAppState(state, profiles: connections.map(\.profile)) }
        catch {
            extensionConnectionStatus = "Local connection check failed"
            return
        }
        if !connections.isEmpty { extensionConnectionStatus = "Connected" }
        else {
            let manifest = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Google/Chrome/NativeMessagingHosts/com.deemidroll.brain.meet.json")
            extensionConnectionStatus = FileManager.default.fileExists(atPath: manifest.path) ? "Waiting for the Chrome extension" : "Companion setup needed"
        }
    }

    public func enableMeetAutomation(profile: String) {
        guard meetProfiles.contains(profile), phase != .starting, phase != .recording,
              phase != .paused, phase != .processing else { return }
        selectedMeetProfile = profile
        meetAutomationEnabled = true
        meetAutomationStatus = "Watching selected Chrome profile; waiting for a confirmed join."
    }

    public func pauseMeetByOwner() async {
        guard automaticMeeting else { return }
        meetLifecycle.suppress(captureOpen: true)
        await pauseAutomaticCapture(reason: "Paused by owner; automatic resumption disabled for this call")
        status = "Paused by you. Audio is off; use Stop and process to finish."
    }

    public func disableMeetAutomation() {
        meetAutomationEnabled = false
        meetAutomationStatus = "Meet automation is off."
        // The in-flight poll/start checks this flag after each suspension point.
        Task { await pollMeet() }
    }

    private func startMeetMonitoring() {
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.pollMeet() }
        }
        monitor = timer
        RunLoop.main.add(timer, forMode: .common)
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            lifecycleObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.lifecycleReady = false
                    self?.invalidateNativeCallObservation()
                    if self?.usesManagedMeetBridge != true { self?.meetAutomationEnabled = false }
                    self?.meetAutomationStatus = "Paused while this Mac is locked or asleep."
                    await self?.pollMeet()
                }
            })
        }
        // Loginwindow emits this immediately on lock; screens-sleep can be delayed.
        lifecycleObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.lifecycleReady = false
                self?.invalidateNativeCallObservation()
                if self?.usesManagedMeetBridge != true { self?.disableMeetAutomation() }
                else { await self?.pollMeet() }
            }
        })
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            lifecycleObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.invalidateNativeCallObservation()
                    self?.lifecycleReady = true
                }
            })
        }
        lifecycleObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor [weak self] in
            self?.invalidateNativeCallObservation()
            self?.lifecycleReady = true
        } })
    }

    private var enabledNativeCallApplications: Set<NativeCallApplication> {
        var enabled: Set<NativeCallApplication> = []
        if faceTimeAutomationEnabled { enabled.insert(.faceTime) }
        if zoomAutomationEnabled { enabled.insert(.zoom) }
        if telegramAutomationEnabled { enabled.insert(.telegram) }
        return enabled
    }

    public func setAutomaticNativeCallRecording(_ app: NativeCallApplication, enabled: Bool) {
        switch app {
        case .faceTime:
            invalidateNativeCallObservation()
            faceTimeAutomationEnabled = enabled
        case .zoom: zoomAutomationEnabled = enabled
        case .telegram: telegramAutomationEnabled = enabled
        }
        automationDefaults?.set(enabled, forKey: app.preferenceKey)
        if enabledNativeCallApplications.isEmpty { nativeCallAutomationStatus = "" }
        if !enabled, nativeCallApplication == app, canStop {
            Task { await stopAndProcess(ownerRequested: false, waitForProcessing: false) }
        }
        Task { await pollNativeCalls() }
    }

    private var faceTimeObservationAllowed: Bool {
        !isTerminating && isTranscriptsFolderReady && faceTimeAutomationEnabled && lifecycleReady && permissionsReady() && !capture.hasCaptureFailure
    }

    private func invalidateNativeCallObservation() {
        nativeCallObservationRevision += 1
        invalidateFaceTimeObservation()
    }

    // Zoom opens both devices in Audio settings. Only inspect window metadata
    // for Zoom, with existing recording access. Never retain titles or pixels.
    private static func zoomSettingsVisible() -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return true }
        let zoomPIDs = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "us.zoom.xos")
            .map(\.processIdentifier))
        return windows.contains { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, zoomPIDs.contains(pid),
                  let title = window[kCGWindowName as String] as? String else { return false }
            return NativeCallApplication.isZoomSettingsTitle(title)
        }
    }

    func pollNativeCalls(at now: Date = Date()) async {
        guard !isTerminating, !nativeCallPollInFlight else { return }
        guard !enabledNativeCallApplications.isEmpty || nativeCallApplication != nil || !nativeCallPolicy.suppressed.isEmpty else { return }
        nativeCallPollInFlight = true
        defer { nativeCallPollInFlight = false }
        var audio: NativeCallAudioSnapshot
        var detectorReady: Bool
        do {
            audio = try nativeCallActivity()
            detectorReady = true
        } catch {
            audio = NativeCallAudioSnapshot()
            detectorReady = false
            nativeCallAutomationStatus = "Call detection unavailable. Start a recording manually."
        }
        var faceTime: FaceTimeCallObservation?
        let revision = nativeCallObservationRevision
        if detectorReady, nativeCallApplication == nil || nativeCallApplication == .faceTime,
           faceTimeObservationAllowed, let observer = faceTimeCallObservation {
            faceTime = await observer { [weak self] in self?.faceTimeObservationAllowed == true }
            guard !isTerminating else { return }
            if revision != nativeCallObservationRevision { faceTime = .init(state: .disabled) }
            // Capture/OCR yields to user actions. Re-read HAL metadata before
            // applying a result, including any concurrent Stop/disable action.
            do { audio = try nativeCallActivity() }
            catch { detectorReady = false }
        }
        if let faceTime, faceTime.state == .joined || faceTime.state.confirmsEnd {
            faceTimeVisualCallActive = faceTime.state == .joined
            automationDefaults?.set(faceTimeVisualCallActive, forKey: "BrainFaceTimeVisualCallActive")
        }
        let permissionsAvailable = detectorReady && permissionsReady()
        let ready = isTranscriptsFolderReady && detectorReady && lifecycleReady && permissionsAvailable && !capture.hasCaptureFailure &&
            !(nativeCallApplication == .faceTime && faceTime?.state == .accessRequired && !audio.running.contains(.faceTime))
        let available = canStart || canReplaceFinishedSession
        let previousSuppressed = nativeCallPolicy.suppressed
        var blockedStarts = Set<NativeCallApplication>()
        if faceTimeCallObservation != nil && faceTime?.allowsStart != true && !audio.duplex.contains(.faceTime) {
            blockedStarts.insert(.faceTime)
        }
        if nativeCallApplication == nil, enabledNativeCallApplications.contains(.zoom),
           audio.duplex.contains(.zoom), permissionsAvailable, Self.zoomSettingsVisible() {
            blockedStarts.insert(.zoom)
        }
        let action = nativeCallPolicy.update(audio: audio, observationAvailable: detectorReady, enabled: enabledNativeCallApplications,
            ready: ready, canStart: available && nativeCallApplication == nil,
            confirmedJoinedCalls: faceTime?.state == .joined ? [.faceTime] : [],
            confirmedEndedCalls: faceTime?.state.confirmsEnd == true ? [.faceTime] : [],
            callLifecycleObserved: faceTimeVisualCallActive ? [.faceTime] : [],
            startBlockedApplications: blockedStarts, at: now)
        if previousSuppressed != nativeCallPolicy.suppressed {
            automationDefaults?.set(nativeCallPolicy.suppressed.map(\.rawValue).sorted(), forKey: "BrainStoppedNativeCalls")
        }
        switch action {
        case let .start(app):
            if canReplaceFinishedSession { reset() }
            await start(title: "\(app.name) meeting", nativeApplication: app)
        case .finish:
            if nativeCallApplication != nil, canStop {
                await stopAndProcess(ownerRequested: false, waitForProcessing: false)
            }
        case nil: break
        }
        if detectorReady {
            let explanation: String
            if !lifecycleReady {
                explanation = "Automatic call recording is paused while this Mac is locked or asleep."
            } else if !permissionsAvailable {
                explanation = "Automatic call recording needs microphone and system audio access. Check Recording access below."
            } else if capture.hasCaptureFailure {
                explanation = "Audio capture failed. Check the recording in Brain before starting another call."
            } else if nativeCallApplication == .telegram, canStop {
                explanation = "Transcribing Telegram. Use Stop in Brain to stop this session."
            } else if nativeCallApplication == .faceTime, canStop {
                explanation = "Recording FaceTime. Use Stop in Brain to stop this recording."
            } else if canStop || phase == .starting {
                explanation = "A recording is already in progress."
            } else if faceTimeAutomationEnabled {
                if nativeCallPolicy.suppressed.contains(.faceTime) {
                    explanation = "Stopped for this FaceTime call. Use Start to record it again."
                } else if let faceTime {
                    switch faceTime.state {
                    case .accessRequired:
                        explanation = "FaceTime detection needs Screen Recording access. Check Recording access below."
                    case .preview:
                        explanation = "FaceTime preview. Recording starts after Join."
                    case .joined:
                        explanation = faceTime.allowsStart ? "FaceTime joined. Preparing recording…" : "FaceTime call confirmed. Keep the call window visible until transcription starts."
                    case .notRunning, .inactive:
                        explanation = "Waiting for a FaceTime call."
                    case .unavailable, .disabled:
                        explanation = "Waiting for FaceTime Join. Keep the call window visible until transcription starts."
                    }
                } else {
                    explanation = audio.faceTimeDetectionDescription
                }
            } else {
                explanation = ""
            }
            if nativeCallAutomationStatus != explanation { nativeCallAutomationStatus = explanation }
        }
    }

    private func automaticProofReady() -> Bool {
        guard let active = meetLifecycle.activeCode, allowsWebCall(active), lifecycleReady, permissionsReady() else { return false }
        if usesManagedMeetBridge && !meetInbox.connections().contains(where: { $0.profile == selectedMeetProfile }) { return false }
        let allJoined = meetInbox.snapshots().filter { $0.isFresh(at: Date()) && $0.state == "joined" }
        if usesManagedMeetBridge && Set(allJoined.map(\.profile)).count > 1 { return false }
        let joined = allJoined.filter {
            $0.profile == selectedMeetProfile && $0.isFresh(at: Date()) && $0.state == "joined"
        }
        return Set(joined.map(\.code)) == Set([meetLifecycle.activeCode].compactMap { $0 }) && !joined.isEmpty
    }

    private func snapshotsForCapture(_ snapshots: [MeetBridgeSnapshot]) -> [MeetBridgeSnapshot] {
        let previousKeys = Set(manuallyStoppedCalls.keys)
        for (key, var stopped) in manuallyStoppedCalls {
            let sameCall = snapshots.filter { $0.profile == stopped.profile && $0.code == stopped.policy.activeCode }
            _ = stopped.policy.update(snapshots: sameCall, profile: stopped.profile, enabled: true, ready: true, at: Date())
            if stopped.policy.activeCode == nil { manuallyStoppedCalls.removeValue(forKey: key) }
            else { manuallyStoppedCalls[key] = stopped }
        }
        if previousKeys != Set(manuallyStoppedCalls.keys) {
            let endedCalls = previousKeys.subtracting(manuallyStoppedCalls.keys)
            for (id, var meeting) in processingMeetings {
                if let profile = meeting.profile, let code = meeting.code, endedCalls.contains("\(profile)/\(code)") {
                    meeting.acceptsMetadata = false
                    processingMeetings[id] = meeting
                }
            }
            automationDefaults?.set(manuallyStoppedCalls.keys.sorted(), forKey: "BrainOwnerStoppedMeetCalls")
        }
        return snapshots.filter { manuallyStoppedCalls["\($0.profile)/\($0.code)"] == nil }
    }

    func pollMeet() async {
        guard !isTerminating else { return }
        await pollNativeCalls()
        recordingPermissionsReady = permissionsReady()
        guard meetBridgeConfigured else { return }
        meetInbox.expireSnapshots()
        let snapshots = meetInbox.snapshots()
        // Observe owner Stop/Leave receipts during processing without changing capture transitions.
        let captureSnapshots = usesManagedMeetBridge ? snapshotsForCapture(snapshots) : snapshots
        if usesManagedMeetBridge { updateManagedConnection(snapshots: snapshots) }
        // Health publication remains live while the serialized capture operation awaits processing.
        guard !pollInFlight, phase != .processing || canStart else { return }
        pollInFlight = true
        defer { pollInFlight = false }
        guard nativeCallApplication == nil else { return }
        guard anyWebAutomation || meetLifecycle.activeCode != nil else { return }
        if automaticMeeting && phase == .recording && capture.hasCaptureFailure {
            meetLifecycle.suppress(captureOpen: true)
            await pauseAutomaticCapture(reason: "Audio capture interrupted; manual intervention required")
            meetAutomationStatus = "Audio interrupted. Stop and process the preserved evidence."
            return
        }
        let allJoined = snapshots.filter { $0.state == "joined" && $0.isFresh(at: Date()) }
        let conflictingProfiles = usesManagedMeetBridge && (Set(allJoined.map(\.profile)).count > 1 || Set(allJoined.map(\.code)).count > 1)
        let connections = meetInbox.connections()
        let connectionReady = !usesManagedMeetBridge || (selectedMeetProfile == nil ? !connections.isEmpty : connections.contains { $0.profile == selectedMeetProfile })
        let ready = isTranscriptsFolderReady && lifecycleReady && (isVaultConfigured || usesManagedMeetBridge) && permissionsReady() && !conflictingProfiles && connectionReady
        let finishedAutomatic = (automaticMeeting || usesManagedMeetBridge) && (canReplaceFinishedSession || (phase == .processing && canStart))
        let canConsume = phase == .idle || finishedAutomatic || (automaticMeeting && (phase == .recording || phase == .paused))
        // Disabled services cannot initiate a session. Still consider all joined
        // calls for conflict detection because Chrome audio is shared.
        let allowed = meetLifecycle.activeCode.map(allowsWebCall) ?? anyWebAutomation
        let eligible = captureSnapshots.filter { allowsWebCall($0.code) || $0.code == meetLifecycle.activeCode }
        let action = meetLifecycle.update(snapshots: eligible, profile: selectedMeetProfile,
                                         enabled: allowed, ready: ready && canConsume, at: Date())
        if anyWebAutomation && !ready {
            if conflictingProfiles { meetAutomationStatus = "More than one Chrome profile is in a call. Leave the other call to continue." }
            else if !connectionReady { meetAutomationStatus = "Waiting for the Chrome extension to connect." }
            else { meetAutomationStatus = "Waiting for audio permission setup and an awake, unlocked Mac." }
        } else if anyWebAutomation {
            let codes = Set(snapshots.filter { $0.profile == selectedMeetProfile && $0.state == "joined" && $0.isFresh(at: Date()) }.map(\.code))
            if codes.count > 1 { meetAutomationStatus = "Multiple browser calls detected. Leave the other call to continue." }
            else if allJoined.contains(where: { manuallyStoppedCalls["\($0.profile)/\($0.code)"] != nil }) {
                meetAutomationStatus = "Stopped for this call. Use Start to record it again. New calls will record automatically."
            }
            else { meetAutomationStatus = usesManagedMeetBridge ? "Ready. Transcription starts when you join an enabled web call." : "Watching selected Chrome profile. Loss of joined proof pauses audio." }
        } else { meetAutomationStatus = "Automatic Meet recording is off." }
        switch action {
        case let .start(snapshot):
            // Every previous draft/manifest already lives in its own package and
            // remains selectable in meetDrafts; a new call never publishes it.
            if finishedAutomatic { reset() }
            guard phase == .idle else { meetLifecycle.suppress(); return }
            let title = usesManagedMeetBridge
                ? snapshots.lazy.filter { $0.profile == snapshot.profile && $0.code == snapshot.code && $0.state == "joined" && $0.isFresh(at: Date()) }
                    .compactMap { MeetMeetingTitle.metadata($0.title) }.first ?? ""
                : snapshot.title
            await start(title: title, meet: snapshot)
            if phase == .failed { meetLifecycle.suppress() }
        case .pause:
            await pauseAutomaticCapture(reason: "Browser call disconnected, refreshing, or joined proof unavailable")
        case let .resume(snapshot):
            await resumeAutomaticCapture(snapshot)
        case .finish:
            if automaticMeeting && canStop { await stopAndProcess(ownerRequested: false, waitForProcessing: !usesManagedMeetBridge) }
        case nil: break
        }
    }

    private func saveMeetContext() throws {
        guard let packageURL, let meetContext else { return }
        try JSONEncoder().encode(meetContext).write(to: packageURL.appendingPathComponent("meet-context.json"), options: .atomic)
    }

    private func saveMeetContext(_ record: MeetingRecord, packageURL: URL) throws {
        guard let context = record.captureContext else { return }
        try JSONEncoder().encode(context).write(to: packageURL.appendingPathComponent("meet-context.json"), options: .atomic)
    }

    private func closeMeetGap(at date: Date) {
        guard let startedAt = record?.startedAt, let index = meetContext?.gaps.indices.last,
              meetContext?.gaps[index].end == nil else { return }
        meetContext?.gaps[index].end = max(0, date.timeIntervalSince(startedAt))
    }

    private func pauseAutomaticCapture(reason: String) async {
        guard automaticMeeting, phase == .recording, var record, let packageURL else { return }
        // Mark the pause before awaiting finalization to serialize Stop/reset/start.
        phase = .starting
        let offset = max(0, Date().timeIntervalSince(record.startedAt))
        meetContext?.gaps.append(MeetCaptureGap(start: offset, end: nil, reason: reason))
        do {
            try await finishCapture(&record)
            warnings += capture.stopWarnings
            meetContext?.captureWarnings = warnings
            record.captureContext = meetContext
            if isTerminating { record.endedAt = Date() }
            self.record = record
            try store.save(record, packageURL: packageURL)
            try saveMeetContext()
            activeChannels = []
            phase = .paused
            status = "Audio paused. Waiting up to 90 seconds for the same Meet; gap marked. Stop and process is available."
        } catch {
            if isTerminating { record.endedAt = Date() }
            self.record = record
            try? store.save(record, packageURL: packageURL)
            try? saveMeetContext()
            meetLifecycle.suppress()
            fail(error)
        }
    }

    private func resumeAutomaticCapture(_ snapshot: MeetBridgeSnapshot) async {
        guard phase == .paused, var record, let packageURL, automaticProofReady() else { return }
        phase = .starting
        do {
            let offset = max(0, Date().timeIntervalSince(record.startedAt))
            let started = try await capture.start(offset: offset, automatic: true)
            checkpoint(record, package: packageURL, offset: offset)
            closeMeetGap(at: Date())
            // Names are visible context hints, never speaker assignments.
            let participantHints = Array(Set((meetContext?.participants ?? []) + snapshot.participants)).sorted()
            meetContext?.participants = participantHints
            record.participants = meetContext?.participants ?? []
            warnings += started.warnings
            meetContext?.captureWarnings = warnings
            record.captureContext = meetContext
            if isTerminating { record.endedAt = Date() }
            self.record = record
            try store.save(record, packageURL: packageURL)
            try saveMeetContext()
            activeChannels = started.channels
            phase = .recording
            status = "Recording resumed in the same local meeting package."
            if !isTerminating && !automaticProofReady() { await pauseAutomaticCapture(reason: "Joined proof lost during resume") }
        } catch {
            // A successful capture start followed by a save failure must not leave audio running.
            try? await finishCapture(&record)
            self.record = record
            try? store.save(record, packageURL: packageURL)
            meetLifecycle.suppress()
            fail(error)
        }
    }
}
