import BrainCore
import BrainMobileCore
import Combine
import Foundation

@MainActor
public final class ShoppingListController: ObservableObject {
    @Published public private(set) var fileURL: URL?
    @Published public private(set) var errorMessage: String?
    private let defaults: UserDefaults
    private var scopedURL: URL?
    private let bookmarkKey = "BrainShoppingListFileBookmark"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let bookmark = defaults.data(forKey: bookmarkKey) else { return }
        do { try activate(bookmark); refreshAccess() }
        catch { errorMessage = "Choose your shopping list file again to restore access." }
    }

    deinit { scopedURL?.stopAccessingSecurityScopedResource() }

    public func select(_ url: URL) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "md",
              (try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).isRegularFile == true,
              try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        try activate(bookmark)
        defaults.set(bookmark, forKey: bookmarkKey)
        errorMessage = nil
    }

    public func create(in parent: URL) throws {
        let scope = parent.startAccessingSecurityScopedResource()
        defer { if scope { parent.stopAccessingSecurityScopedResource() } }
        let file = parent.appendingPathComponent("shopping.md")
        var coordinationError: NSError?
        var result: Result<Void, Error> = .failure(CocoaError(.fileWriteUnknown))
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forMerging, error: &coordinationError) { target in
            result = Result { try Data("# Shopping list\n\n".utf8).write(to: target, options: .withoutOverwriting) }
        }
        if let coordinationError { throw coordinationError }
        try result.get()
        try select(file)
    }

    public func refreshAccess() {
        guard let bookmark = defaults.data(forKey: bookmarkKey) else { return }
        do {
            do { try activate(bookmark) }
            catch {
                // An atomic edit may replace the selected file’s inode. The existing
                // active grant may still authorize this exact path on this device.
                guard fileURL != nil else { throw error }
            }
            guard let current = fileURL else { throw CocoaError(.fileReadNoPermission) }
            let access = current.startAccessingSecurityScopedResource()
            defer { if access { current.stopAccessingSecurityScopedResource() } }
            let fresh = URL(fileURLWithPath: current.path)
            try select(fresh)
            errorMessage = nil
        } catch { errorMessage = "Choose your shopping list file again to restore access." }
    }

    /// The ordinary manual recording pipeline calls this after saving its transcript.
    /// Meet recordings and recordings beyond the shared short-command limit are excluded.
    public func handleManualRecording(_ record: MeetingRecord) async throws -> Bool {
        guard record.captureContext == nil, let ended = record.endedAt, ended >= record.startedAt,
              record.audioEvidence.contains(where: { $0.channel == .microphone }),
              (record.audioEvidence.map(\.endTime).max() ?? 0) <= VoiceCommandCaptureSession.maximumDuration else { return false }
        let text = record.transcript.filter { $0.isFinal && $0.channel == .microphone }
            .sorted { $0.startTime < $1.startTime }.map(\.text).joined(separator: " ")
        let route = MobileVoiceIntentRouter.route(text)
        guard route.confidence >= MobileVoiceIntentRouter.minimumConfidence,
              case .shoppingAdd(let item) = route.intent else { return false }
        refreshAccess()
        guard let file = fileURL else { throw ConfigurationError.fileNotSelected }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try MarkdownShoppingListFile.append(item: item, sourceID: record.id.rawValue, to: file)
            }.value
            if fileURL?.path == file.path { refreshAccess() }
            return true
        } catch {
            report(error)
            throw error
        }
    }

    private enum ConfigurationError: Error, LocalizedError {
        case fileNotSelected
        var errorDescription: String? { "Choose a shopping Markdown file in Brain Settings, then retry this recording." }
    }

    public func report(_ error: Error) { errorMessage = error.localizedDescription }

    private func activate(_ bookmark: Data) throws {
        var stale = false
        let file = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
        let active = file.startAccessingSecurityScopedResource()
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = active ? file : nil
        fileURL = file
        if stale {
            defaults.set(try file.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil), forKey: bookmarkKey)
        }
    }
}
