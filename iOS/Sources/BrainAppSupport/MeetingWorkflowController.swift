import BrainCore
import Combine
import Foundation

public enum MeetingWorkflowPhase: Equatable, Sendable {
    case idle
    case starting
    case recording
    case processing
    case review
    case published
    case failed
}

public enum MeetingWorkflowError: Error, LocalizedError, Sendable {
    case vaultNotConfigured

    public var errorDescription: String? {
        switch self {
        case .vaultNotConfigured:
            "Choose the Brain folder in Settings before recording."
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

@MainActor
public final class MeetingWorkflowController: ObservableObject {
    @Published public private(set) var phase: MeetingWorkflowPhase = .idle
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

    public var canStart: Bool { phase == .idle && vaultRoot != nil }
    public var canStop: Bool { phase == .recording }
    public var canPublish: Bool { false }
    public var canRetranscribe: Bool { phase == .review }

    private let capture = LocalMeetingCaptureService()
    private let store: MeetingPackageStore
    private var vaultRoot: URL?
    private let productMetrics: ProductMetrics
    private var record: MeetingRecord?
    private var packageURL: URL?
    private var preview: BrainPublicationPreview?

    public init(
        applicationSupportRoot: URL? = nil,
        vaultRoot: URL? = nil,
        useDefaultVaultRoot: Bool = true,
        productMetrics: ProductMetrics = .shared
    ) {
        let supportRoot = applicationSupportRoot ?? Self.defaultApplicationSupportRoot()
        store = MeetingPackageStore(rootURL: supportRoot.appendingPathComponent("Meetings", isDirectory: true))
        self.vaultRoot = vaultRoot ?? (useDefaultVaultRoot ? Self.defaultVaultRoot() : nil)
        self.productMetrics = productMetrics
    }

    public var isVaultConfigured: Bool { vaultRoot != nil }

    public func configureVault(_ url: URL?) {
        guard phase != .recording && phase != .processing else { return }
        vaultRoot = url?.standardizedFileURL
        if phase == .idle {
            status = vaultRoot == nil
                ? "Choose the Brain folder in Settings before recording."
                : "Ready to record a meeting locally."
        }
    }

    public func start(title: String) async {
        guard phase == .idle else { return }
        guard vaultRoot != nil else {
            fail(MeetingWorkflowError.vaultNotConfigured)
            return
        }
        resetVisibleOutput()
        phase = .starting
        productMetrics.record(.scenarioStarted, step: "recording_requested")
        status = "Requesting the selected local audio permissions…"

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let newRecord = MeetingRecord(
            title: cleanTitle.isEmpty ? "Untitled meeting" : cleanTitle,
            startedAt: Date()
        )
        currentTitle = newRecord.title
        do {
            let packageURL = try store.create(newRecord)
            let started = try await capture.start(packageURL: packageURL)
            record = newRecord
            self.packageURL = packageURL
            activeChannels = started.channels
            warnings = started.warnings
            phase = .recording
            productMetrics.record(.stepCompleted, step: "capture_started", outcome: "success")
            let channels = started.channels.map(Self.channelName).joined(separator: " + ")
            status = "Recording \(channels)."
        } catch {
            productMetrics.record(.stepFailed, step: "capture_started", outcome: "failed", errorClass: "capture")
            fail(error)
        }
    }

    public func stopAndProcess() async {
        guard phase == .recording, var record, let packageURL else { return }
        phase = .processing
        status = "Finalizing local evidence…"

        do {
            record.audioEvidence = try await capture.stop()
            productMetrics.record(.stepCompleted, step: "capture_finalized", outcome: "success")
            record.endedAt = Date()
            try store.save(record, packageURL: packageURL)
            try await deriveAndPrepareReview(
                record: &record,
                packageURL: packageURL,
                language: .automatic
            )
        } catch {
            self.record = record
            try? store.save(record, packageURL: packageURL)
            productMetrics.record(.stepFailed, step: "review_prepared", outcome: "failed", errorClass: "processing")
            fail(error)
        }
    }

    public func retranscribe(language: TranscriptionLanguage) async {
        guard canRetranscribe, var record, let packageURL else { return }
        let previousRecord = record
        phase = .processing
        errorMessage = nil
        productMetrics.record(.recoveryAttempted, step: "retranscription", outcome: language.rawValue)

        do {
            try await deriveAndPrepareReview(
                record: &record,
                packageURL: packageURL,
                language: language
            )
        } catch {
            self.record = previousRecord
            try? store.save(previousRecord, packageURL: packageURL)
            phase = .review
            status = "Re-transcription failed. The previous review is unchanged."
            errorMessage = error.localizedDescription
            productMetrics.record(.stepFailed, step: "retranscription", outcome: "failed", errorClass: "transcription")
        }
    }

    public func publishReviewedDraft() {
        guard phase == .review, let preview, let vaultRoot else { return }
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

    public func reset() {
        guard phase != .recording && phase != .processing else { return }
        record = nil
        packageURL = nil
        preview = nil
        currentTitle = ""
        activeChannels = []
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

    private func deriveAndPrepareReview(
        record: inout MeetingRecord,
        packageURL: URL,
        language: TranscriptionLanguage
    ) async throws {
        status = language == .automatic
            ? "Detecting language and transcribing locally…"
            : "Re-transcribing locally in \(language.displayName)…"
        let transcriber = try Self.makeTranscriber(language: language.rawValue)
        record.transcript = try await transcriber.transcribe(record: record, packageURL: packageURL)
        try store.save(record, packageURL: packageURL)
        transcriptText = record.transcript.map {
            "[\(Self.clock($0.startTime))–\(Self.clock($0.endTime))] \(Self.channelName($0.channel)): \($0.text)"
        }.joined(separator: "\n")

        status = "Building an evidence-linked summary…"
        record.synthesis = try await ExtractiveSummaryProvider().synthesize(record: record)
        try store.save(record, packageURL: packageURL)
        summaryText = record.synthesis?.overview ?? ""
        insights = record.synthesis?.insights ?? []

        let relativePath = Self.meetingNotePath(for: record)
        let proposal = try BrainDraftRenderer.proposal(for: record, relativePath: relativePath)
        try Data(proposal.markdown.utf8).write(
            to: packageURL.appendingPathComponent("publication-preview.md"),
            options: .atomic
        )
        guard let vaultRoot else { throw MeetingWorkflowError.vaultNotConfigured }
        let publisher = BrainVaultPublisher(vaultRoot: vaultRoot)
        let preview = try publisher.preview(proposal)
        _ = try publisher.publish(preview, approvedKey: proposal.approvalKey)

        self.record = record
        self.preview = preview
        draftMarkdown = proposal.markdown
        destinationPath = proposal.relativePath
        phase = .published
        productMetrics.record(
            .stepCompleted,
            step: "review_prepared",
            outcome: preview.status == .alreadyPublished ? "already_published" : "published"
        )
        productMetrics.record(
            .scenarioCompleted,
            step: "note_published",
            outcome: preview.status == .alreadyPublished ? "already_published" : "success"
        )
        status = preview.status == .alreadyPublished
            ? "This exact meeting note is already present in Brain."
            : "Transcription complete. The note was saved to Brain automatically."
    }

    private static func makeTranscriber(language: String) throws -> LocalWhisperTranscriber {
        guard let model = Bundle.main.url(forResource: "ggml-small-q8_0", withExtension: "bin") else {
            throw LocalWhisperError.runtimeMissing("bundled local whisper model")
        }
        return LocalWhisperTranscriber(configuration: WhisperConfiguration(
            modelURL: model,
            language: language
        ))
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
        let title = record.title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "02 Projects/Brain/Meetings/\(year)/\(formatter.string(from: record.startedAt)) \(title) \(record.id.description.prefix(8)).md"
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
