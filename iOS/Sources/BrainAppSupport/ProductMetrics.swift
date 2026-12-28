import Foundation

public enum ProductMetricAction: String, Codable, CaseIterable, Sendable {
    case scenarioStarted = "scenario_started"
    case stepCompleted = "step_completed"
    case stepFailed = "step_failed"
    case scenarioCompleted = "scenario_completed"
    case recoveryAttempted = "recovery_attempted"
    case reviewOpened = "review_opened"
}

public struct ProductMetricEvent: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let schemaVersion: Int
    public let observedAt: Date
    public let environment: String
    public let platform: String
    public let signalFamily: String
    public let action: ProductMetricAction
    public let scenario: String
    public let step: String
    public let outcome: String?
    public let durationBucket: String?
    public let errorClass: String?
    public let synthetic: Bool
}

public struct ProductMetricAggregate: Equatable, Sendable {
    public let action: ProductMetricAction
    public let scenario: String
    public let step: String
    public let outcome: String?
    public let count: Int
}

/// Replaceable PDOS journal. Meeting titles, transcript/summary content, paths, audio metadata,
/// filenames, people, and vault content are structurally absent from the event contract.
public final class ProductMetrics: @unchecked Sendable {
    public static let shared = ProductMetrics(uploader: PDOSProductMetricsUploader.live)
    public static let schemaVersion = 1

    private let url: URL
    private let maximumCount: Int
    private let environment: String
    private let uploader: any ProductMetricsUploading
    private let lock = NSLock()
    private var events: [ProductMetricEvent]

    public init(
        url: URL? = nil,
        maximumCount: Int = 300,
        environment: String? = nil,
        uploader: any ProductMetricsUploading = DisabledProductMetricsUploader()
    ) {
        self.url = url ?? Self.defaultURL
        self.maximumCount = max(1, maximumCount)
        self.environment = Self.allowedEnvironment(environment ?? Self.liveEnvironment)
        self.uploader = uploader
        self.events = (try? Data(contentsOf: self.url))
            .flatMap { try? JSONDecoder().decode([ProductMetricEvent].self, from: $0) } ?? []
        if events.count > self.maximumCount { events = Array(events.suffix(self.maximumCount)) }
    }

    public func record(
        _ action: ProductMetricAction,
        step: String,
        outcome: String? = nil,
        durationMs: Int? = nil,
        errorClass: String? = nil,
        synthetic: Bool? = nil
    ) {
        let event = ProductMetricEvent(
            id: UUID(), schemaVersion: Self.schemaVersion, observedAt: .now,
            environment: environment, platform: "macos", signalFamily: "product",
            action: action, scenario: "meeting_capture", step: Self.identifier(step),
            outcome: outcome.map(Self.identifier), durationBucket: durationMs.map(Self.durationBucket),
            errorClass: errorClass.map(Self.identifier), synthetic: synthetic ?? Self.defaultSynthetic
        )
        lock.lock()
        events.append(event)
        if events.count > maximumCount { events.removeFirst(events.count - maximumCount) }
        let copy = events
        lock.unlock()
        guard let data = try? JSONEncoder().encode(copy) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        Task { await uploader.upload(copy) }
    }

    public func snapshot(includeSynthetic: Bool = false) -> [ProductMetricEvent] {
        lock.lock(); defer { lock.unlock() }
        return includeSynthetic ? events : events.filter { !$0.synthetic }
    }

    public func aggregates() -> [ProductMetricAggregate] {
        let grouped = Dictionary(grouping: snapshot()) {
            "\($0.action.rawValue)|\($0.scenario)|\($0.step)|\($0.outcome ?? "")"
        }
        return grouped.values.compactMap { group in
            guard let first = group.first else { return nil }
            return ProductMetricAggregate(
                action: first.action, scenario: first.scenario, step: first.step,
                outcome: first.outcome, count: group.count
            )
        }.sorted { ($0.scenario, $0.step, $0.action.rawValue) < ($1.scenario, $1.step, $1.action.rawValue) }
    }

    public static func durationBucket(_ milliseconds: Int) -> String {
        switch max(0, milliseconds) {
        case ..<250: "lt_250ms"
        case ..<1_000: "250_999ms"
        case ..<5_000: "1_4s"
        case ..<30_000: "5_29s"
        case ..<120_000: "30_119s"
        default: "gte_120s"
        }
    }

    private static var defaultSynthetic: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    public static var liveEnvironment: String {
        let process = ProcessInfo.processInfo.environment["PDOS_METRICS_ENVIRONMENT"]
        let bundled = Bundle.main.object(forInfoDictionaryKey: "PDOSMetricsEnvironment") as? String
        return allowedEnvironment(process ?? bundled ?? "local")
    }

    private static func allowedEnvironment(_ value: String) -> String {
        ["local", "testing", "production"].contains(value) ? value : "local"
    }

    private static func identifier(_ value: String) -> String {
        String(value.lowercased().map { $0.isLetter || $0.isNumber || $0 == "_" ? $0 : "_" }.prefix(48))
    }

    private static let defaultURL: URL = {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Brain/Derived/product-metrics-v1.json")
    }()
}
