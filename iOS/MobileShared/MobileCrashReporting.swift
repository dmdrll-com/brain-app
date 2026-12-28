import BrainMobileCore
import Foundation

#if os(iOS)
import MetricKit
import OSLog
import UIKit

/// Registers Apple's native diagnostic delivery. Apple collects TestFlight crashes
/// automatically; this subscriber also retains the delivered native payload locally
/// with the pre-crash, content-free lifecycle breadcrumbs.
final class MobileCrashReportCollector: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = MobileCrashReportCollector()

    private let log = Logger(subsystem: "com.deemidroll.brain", category: "crash")
    private let breadcrumbStore: MobileCrashBreadcrumbStore
    private let fileManager = FileManager.default
    private var started = false

    private override init() {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let directory = support.appendingPathComponent("Brain/Diagnostics", isDirectory: true)
        breadcrumbStore = MobileCrashBreadcrumbStore(
            url: directory.appendingPathComponent("crash-breadcrumbs-v1.json")
        )
        super.init()
    }

    func start() {
        guard !started else { return }
        started = true
        MXMetricManager.shared.add(self)
        log.info("native diagnostics subscriber registered")
    }

    static func record(_ event: MobileCrashBreadcrumb) {
        Self.shared.breadcrumbStore.record(event)
        Logger(subsystem: "com.deemidroll.brain", category: "crash")
            .debug("breadcrumb=\(event.rawValue, privacy: .public)")
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        // Product metrics remain on the existing product-metrics path. No metric payload
        // is copied into crash diagnostics or sent to a remote endpoint.
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let diagnosticData = payloads.map { $0.jsonRepresentation() }
        Task { @MainActor [weak self] in
            self?.persist(diagnosticData)
        }
    }

    @MainActor
    private func persist(_ diagnosticData: [Data]) {
        guard !diagnosticData.isEmpty else { return }
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let directory = support.appendingPathComponent("Brain/Diagnostics", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        for diagnostic in diagnosticData {
            let envelope: [String: Any] = [
                "schemaVersion": 1,
                "receivedAt": ISO8601DateFormatter().string(from: Date()),
                "release": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
                "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                "deviceModel": UIDevice.current.model,
                "osVersion": UIDevice.current.systemVersion,
                "breadcrumbs": breadcrumbStore.snapshot().entries.map { ["event": $0.event.rawValue, "observedAt": ISO8601DateFormatter().string(from: $0.observedAt)] },
                "diagnosticPayload": String(data: diagnostic, encoding: .utf8) ?? "{}"
            ]
            guard JSONSerialization.isValidJSONObject(envelope),
                  let data = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]) else { continue }
            let name = "diagnostic-\(UUID().uuidString).json"
            try? data.write(to: directory.appendingPathComponent(name), options: .atomic)
        }
        log.info("native diagnostic payload retained locally count=\(diagnosticData.count, privacy: .public)")
    }
}
#endif
