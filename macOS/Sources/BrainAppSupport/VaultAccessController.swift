import Combine
import Foundation

public enum VaultAccessError: Error, LocalizedError, Sendable {
    case bookmarkCreationFailed
    case bookmarkResolutionFailed
    case accessDenied

    public var errorDescription: String? {
        switch self {
        case .bookmarkCreationFailed:
            "Brain could not remember the selected folder."
        case .bookmarkResolutionFailed:
            "Brain could not reopen the selected folder. Choose it again."
        case .accessDenied:
            "macOS did not grant access to the selected folder."
        }
    }
}

@MainActor
public final class VaultAccessController: ObservableObject {
    @Published public private(set) var vaultURL: URL?
    @Published public private(set) var errorMessage: String?

    private let defaults: UserDefaults
    private let bookmarkKey: String
    private var scopedAccess: ScopedURLAccess?

    public init(defaults: UserDefaults = .standard, bookmarkKey: String = "BrainVaultBookmark") {
        self.defaults = defaults
        self.bookmarkKey = bookmarkKey
        restore()
    }

    public var displayPath: String {
        vaultURL?.path(percentEncoded: false) ?? "No folder selected"
    }

    public func select(_ url: URL) throws {
        errorMessage = nil
        do {
            let bookmark = try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: [.isDirectoryKey],
                relativeTo: nil
            )
            try activate(bookmark)
            defaults.set(bookmark, forKey: bookmarkKey)
        } catch let error as VaultAccessError {
            errorMessage = error.localizedDescription
            throw error
        } catch {
            let wrapped = VaultAccessError.bookmarkCreationFailed
            errorMessage = wrapped.localizedDescription
            throw wrapped
        }
    }

    public func forget() {
        scopedAccess = nil
        vaultURL = nil
        errorMessage = nil
        defaults.removeObject(forKey: bookmarkKey)
    }

    private func restore() {
        guard let bookmark = defaults.data(forKey: bookmarkKey) else { return }
        do {
            try activate(bookmark)
        } catch {
            scopedAccess = nil
            vaultURL = nil
            errorMessage = VaultAccessError.bookmarkResolutionFailed.localizedDescription
        }
    }

    private func activate(_ bookmark: Data) throws {
        var isStale = false
        let url: URL
        do {
            url = try URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            throw VaultAccessError.bookmarkResolutionFailed
        }

        if isStale {
            let refreshed = try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: [.isDirectoryKey],
                relativeTo: nil
            )
            defaults.set(refreshed, forKey: bookmarkKey)
        }

        let access = ScopedURLAccess(url: url)
        guard access.isActive else { throw VaultAccessError.accessDenied }
        scopedAccess = access
        vaultURL = url.standardizedFileURL
    }
}

private final class ScopedURLAccess {
    let url: URL
    let isActive: Bool

    init(url: URL) {
        self.url = url
        isActive = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if isActive {
            url.stopAccessingSecurityScopedResource()
        }
    }
}
