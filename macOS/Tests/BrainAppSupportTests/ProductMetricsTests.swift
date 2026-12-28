@testable import BrainAppSupport
import Foundation
import Testing

@Test("Brain product metrics stay bounded and synthetic events do not enter real aggregates")
func productMetricsBoundedLocalJournal() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("brain-product-metrics-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let metrics = ProductMetrics(url: root.appendingPathComponent("events.json"), maximumCount: 2)

    metrics.record(.scenarioStarted, step: "recording_requested", synthetic: false)
    metrics.record(.stepCompleted, step: "capture_started", synthetic: true)
    metrics.record(.scenarioCompleted, step: "note_published", outcome: "success", synthetic: false)

    #expect(metrics.snapshot(includeSynthetic: true).count == 2)
    #expect(metrics.snapshot().map(\.step) == ["note_published"])
    #expect(metrics.aggregates().count == 1)
    #expect(metrics.aggregates().first?.count == 1)
}

@Test("Brain product metrics contain only bounded semantic fields")
func productMetricsPrivacyContract() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("brain-product-metrics-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let metrics = ProductMetrics(url: url)
    metrics.record(
        .stepFailed,
        step: "publish/private path",
        outcome: "failed",
        durationMs: 1_500,
        errorClass: "vault/path",
        synthetic: false
    )

    #expect(metrics.snapshot().count == 1)
    let event = try #require(metrics.snapshot().first)
    #expect(event.step == "publish_private_path")
    #expect(event.durationBucket == "1_4s")
    #expect(event.errorClass == "vault_path")
    #expect(event.signalFamily == "product")
    let encoded = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
    #expect(!encoded.contains("transcript"))
    #expect(!encoded.contains("audio"))
    #expect(!encoded.contains("filename"))
}

@Test("Brain maps local metrics to the exact PDOS collector envelope")
func productMetricsCollectorEnvelope() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("brain-product-metrics-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let metrics = ProductMetrics(url: url)
    metrics.record(.scenarioCompleted, step: "note_published", outcome: "success", durationMs: 1_500, synthetic: true)
    let event = try #require(metrics.snapshot(includeSynthetic: true).first)
    let envelope = PDOSProductMetricEnvelope(event: event, release: "0.4.0", build: "6")

    #expect(envelope.product == "brain")
    #expect(envelope.plane == "personal")
    #expect(envelope.environment == "local")
    #expect(envelope.release == "0.4.0")
    #expect(envelope.build == "6")
    #expect(envelope.action == "scenario_completed")
    #expect(envelope.durationBucket == "1_4s")
    let encoded = String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self)
    #expect(!encoded.contains("transcript"))
    #expect(!encoded.contains("audio"))
    #expect(!encoded.contains("title"))
}

@Test("Brain records Production events without replaying older local events into that plane")
func productMetricsProductionEnvironment() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("brain-product-metrics-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let local = ProductMetrics(url: url, environment: "local")
    local.record(.scenarioStarted, step: "recording_requested", synthetic: false)

    let production = ProductMetrics(url: url, environment: "production")
    production.record(.scenarioCompleted, step: "note_published", outcome: "success", synthetic: false)
    let events = production.snapshot(includeSynthetic: true)
    #expect(events.map(\.environment) == ["local", "production"])
    #expect(events.filter { $0.environment == "production" }.map(\.step) == ["note_published"])
}


#if os(macOS)
@Test("macOS SwiftPM module disables live remote metrics regardless of app-only flags")
func macOSModuleIsLocalOnly() {
    #expect(PDOSProductMetricsUploader.Configuration.isLocalOnlyBuild)
    #expect(PDOSProductMetricsUploader.Configuration.live() == nil)
}
#endif
