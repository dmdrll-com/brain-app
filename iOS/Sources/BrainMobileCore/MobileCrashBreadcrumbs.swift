import Foundation

/// A closed set of lifecycle markers. These intentionally cannot carry user text.
public enum MobileCrashBreadcrumb: String, Codable, CaseIterable, Sendable {
    case recordRequested
    case microphonePermissionRequested
    case microphonePermissionGranted
    case microphonePermissionDenied
    case speechPermissionRequested
    case speechPermissionGranted
    case speechPermissionDenied
    case audioSessionConfiguring
    case audioSessionUnavailable
    case recordingStarted
    case recordingStopped
    case recordingCancelled
}

public struct MobileCrashBreadcrumbEntry: Codable, Equatable, Sendable {
    public let event: MobileCrashBreadcrumb
    public let observedAt: Date

    public init(event: MobileCrashBreadcrumb, observedAt: Date = Date()) {
        self.event = event
        self.observedAt = observedAt
    }
}

public struct MobileCrashBreadcrumbJournal: Codable, Equatable, Sendable {
    public let entries: [MobileCrashBreadcrumbEntry]
    public let maximumCount: Int

    public init(entries: [MobileCrashBreadcrumbEntry] = [], maximumCount: Int = 32) {
        self.maximumCount = max(1, maximumCount)
        self.entries = Array(entries.suffix(self.maximumCount))
    }

    public func appending(_ event: MobileCrashBreadcrumb, at date: Date = Date()) -> Self {
        Self(entries: entries + [MobileCrashBreadcrumbEntry(event: event, observedAt: date)], maximumCount: maximumCount)
    }
}

/// Persists only the bounded enum above. It is safe to call from permission callbacks.
public final class MobileCrashBreadcrumbStore: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var journal: MobileCrashBreadcrumbJournal

    public init(url: URL, maximumCount: Int = 32) {
        self.url = url
        if let data = try? Data(contentsOf: url),
           let restored = try? JSONDecoder().decode(MobileCrashBreadcrumbJournal.self, from: data) {
            journal = MobileCrashBreadcrumbJournal(entries: restored.entries, maximumCount: maximumCount)
        } else {
            journal = MobileCrashBreadcrumbJournal(maximumCount: maximumCount)
        }
    }

    public func record(_ event: MobileCrashBreadcrumb, at date: Date = Date()) {
        lock.lock()
        journal = journal.appending(event, at: date)
        let data = try? JSONEncoder().encode(journal)
        lock.unlock()
        guard let data else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    public func snapshot() -> MobileCrashBreadcrumbJournal {
        lock.lock()
        defer { lock.unlock() }
        return journal
    }
}
