import Foundation
import Security

public protocol ProductMetricsUploading: Sendable {
    func upload(_ events: [ProductMetricEvent]) async
}

public struct DisabledProductMetricsUploader: ProductMetricsUploading {
    public init() {}
    public func upload(_ events: [ProductMetricEvent]) async {}
}

public struct PDOSProductMetricEnvelope: Codable, Equatable, Sendable {
    public let schemaVersion: String
    public let eventId: String
    public let observedAt: String
    public let product: String
    public let plane: String
    public let environment: String
    public let release: String
    public let build: String
    public let platform: String
    public let signalFamily: String
    public let source: String
    public let synthetic: Bool
    public let scenario: String
    public let action: String
    public let step: String
    public let outcome: String
    public let durationBucket: String
    public let errorClass: String

    public init(event: ProductMetricEvent, release: String, build: String) {
        schemaVersion = String(event.schemaVersion)
        eventId = event.id.uuidString.lowercased()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        observedAt = formatter.string(from: event.observedAt)
        product = "brain"
        plane = "personal"
        environment = event.environment
        self.release = release
        self.build = build
        platform = event.platform
        signalFamily = event.signalFamily
        source = "client"
        synthetic = event.synthetic
        scenario = event.scenario
        action = event.action.rawValue
        step = event.step
        outcome = event.outcome ?? ""
        durationBucket = event.durationBucket ?? ""
        errorClass = event.errorClass ?? ""
    }
}

public actor PDOSProductMetricsUploader: ProductMetricsUploading {
    public static let live = PDOSProductMetricsUploader(configuration: .live())

    public struct Configuration: Sendable {
        let endpoint: URL
        let token: String
        let environment: String

        static func fromProcessEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Configuration? {
            guard let rawURL = environment["PDOS_COLLECTOR_URL"],
                  let endpoint = URL(string: rawURL), endpoint.scheme == "https",
                  let token = environment["PDOS_COLLECTOR_TOKEN"], token.count >= 24,
                  let plane = environment["PDOS_METRICS_ENVIRONMENT"],
                  ["local", "testing", "production"].contains(plane) else { return nil }
            return Configuration(endpoint: endpoint, token: token, environment: plane)
        }

        static var isLocalOnlyBuild: Bool {
#if BRAIN_LOCAL_ONLY || BRAIN_WORK_DISTRIBUTION
            true
#else
            false
#endif
        }

        static func live() -> Configuration? {
#if BRAIN_LOCAL_ONLY || BRAIN_WORK_DISTRIBUTION
            return nil
#else
            if let environment = fromProcessEnvironment() { return environment }
            guard let rawURL = Bundle.main.object(forInfoDictionaryKey: "PDOSCollectorURL") as? String,
                  let endpoint = URL(string: rawURL), endpoint.scheme == "https",
                  let environment = Bundle.main.object(forInfoDictionaryKey: "PDOSMetricsEnvironment") as? String,
                  ["testing", "production"].contains(environment) else { return nil }
            let query: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: "pdos-observability-brain-\(environment)",
                kSecAttrAccount: "deemidroll",
                kSecReturnData: true,
                kSecMatchLimit: kSecMatchLimitOne,
            ]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let data = result as? Data,
                  let token = String(data: data, encoding: .utf8), token.count >= 24 else {
                return nil
            }
            return Configuration(endpoint: endpoint, token: token, environment: environment)
#endif
        }
    }

    private let configuration: Configuration?
    private let session: URLSession

    public init(configuration: Configuration?, session: URLSession = .shared) {
        self.configuration = configuration
        self.session = session
    }

    public func upload(_ events: [ProductMetricEvent]) async {
        guard let configuration else { return }
        let eligible = events.suffix(50).filter { $0.environment == configuration.environment }
        guard !eligible.isEmpty else { return }
        let release = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "local"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "local"
        let envelopes = eligible.map { PDOSProductMetricEnvelope(event: $0, release: release, build: build) }
        guard let body = try? JSONEncoder().encode(Batch(events: envelopes)) else { return }
        var request = URLRequest(url: configuration.endpoint.appendingPathComponent("v1/events"))
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(configuration.token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        _ = try? await session.data(for: request)
    }

    private struct Batch: Codable { let events: [PDOSProductMetricEnvelope] }
}
