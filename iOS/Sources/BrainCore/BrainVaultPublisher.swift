import Foundation

public enum BrainPublicationStatus: Equatable, Sendable {
    case readyToCreate
    case alreadyPublished
}

public struct BrainPublicationPreview: Equatable, Sendable {
    public let proposal: BrainChangeProposal
    public let destinationURL: URL
    public let status: BrainPublicationStatus

    public init(proposal: BrainChangeProposal, destinationURL: URL, status: BrainPublicationStatus) {
        self.proposal = proposal
        self.destinationURL = destinationURL
        self.status = status
    }
}

public enum BrainVaultPublisherError: Error, Equatable, Sendable {
    case vaultMissing
    case destinationEscapesVault
    case symbolicLinkNotAllowed(String)
    case destinationConflict(String)
    case approvalMismatch
}

public struct BrainVaultPublisher: Sendable {
    public let vaultRoot: URL

    public init(vaultRoot: URL) {
        self.vaultRoot = vaultRoot.standardizedFileURL
    }

    public func destination(forRelativePath relativePath: String) throws -> URL {
        try BrainPathPolicy.validate(relativePath: relativePath)
        guard directoryExists(vaultRoot) else { throw BrainVaultPublisherError.vaultMissing }

        let destination = vaultRoot.appendingPathComponent(relativePath).standardizedFileURL
        try validateContained(destination)
        try validateNoSymbolicLinks(relativePath: relativePath)
        return destination
    }

    public func preview(_ proposal: BrainChangeProposal) throws -> BrainPublicationPreview {
        let destination = try destination(forRelativePath: proposal.relativePath)
        guard FileManager.default.fileExists(atPath: destination.path) else {
            return BrainPublicationPreview(proposal: proposal, destinationURL: destination, status: .readyToCreate)
        }

        let existing = try String(contentsOf: destination, encoding: .utf8)
        if existing == proposal.markdown {
            return BrainPublicationPreview(proposal: proposal, destinationURL: destination, status: .alreadyPublished)
        }
        throw BrainVaultPublisherError.destinationConflict(proposal.relativePath)
    }

    @discardableResult
    public func publish(_ preview: BrainPublicationPreview, approvedKey: String) throws -> URL {
        guard approvedKey == preview.proposal.approvalKey else {
            throw BrainVaultPublisherError.approvalMismatch
        }

        let refreshed = try self.preview(preview.proposal)
        if refreshed.status == .alreadyPublished { return refreshed.destinationURL }

        let parent = refreshed.destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try validateNoSymbolicLinks(relativePath: refreshed.proposal.relativePath)

        let temporary = parent.appendingPathComponent(".brain-\(UUID().uuidString).tmp")
        do {
            try Data(refreshed.proposal.markdown.utf8).write(to: temporary, options: .atomic)
            try FileManager.default.moveItem(at: temporary, to: refreshed.destinationURL)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            if FileManager.default.fileExists(atPath: refreshed.destinationURL.path) {
                let retry = try self.preview(refreshed.proposal)
                if retry.status == .alreadyPublished { return retry.destinationURL }
                throw BrainVaultPublisherError.destinationConflict(refreshed.proposal.relativePath)
            }
            throw error
        }
        return refreshed.destinationURL
    }

    private func validateContained(_ destination: URL) throws {
        let rootPath = vaultRoot.resolvingSymlinksInPath().path
        let destinationPath = destination.path
        guard destinationPath.hasPrefix(rootPath + "/") else {
            throw BrainVaultPublisherError.destinationEscapesVault
        }
    }

    private func validateNoSymbolicLinks(relativePath: String) throws {
        var cursor = vaultRoot
        for component in NSString(string: relativePath).pathComponents {
            cursor.appendPathComponent(component)
            guard FileManager.default.fileExists(atPath: cursor.path) else { continue }
            let values = try cursor.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                throw BrainVaultPublisherError.symbolicLinkNotAllowed(component)
            }
        }
    }

    private func directoryExists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
