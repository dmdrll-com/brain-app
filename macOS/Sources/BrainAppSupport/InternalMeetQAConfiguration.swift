import Foundation

/// Internal bootstrap only. No alternate audio authorization or persisted opt-in.
public struct InternalMeetQAConfiguration: Sendable {
    public enum ConfigurationError: Error { case invalidRoot, conflictingModes }
    public let root: URL
    public var bridgeRoot: URL { root.appendingPathComponent("local-bridge", isDirectory: true) }
    public var applicationSupportRoot: URL { root.appendingPathComponent("ApplicationSupport", isDirectory: true) }

    public static func resolve(environment: [String: String]) throws -> Self? {
        guard let value = environment["BRAIN_INTERNAL_MEET_QA_ROOT"] else { return nil }
        guard environment["BRAIN_SMOKE_ROOT"] == nil else { throw ConfigurationError.conflictingModes }
        guard value.hasPrefix("/") else { throw ConfigurationError.invalidRoot }
        let url = URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL
        let prefix = "brain-meet-qa."
        guard url.lastPathComponent.hasPrefix(prefix),
              UUID(uuidString: String(url.lastPathComponent.dropFirst(prefix.count))) != nil,
              url.deletingLastPathComponent().resolvingSymlinksInPath().path == URL(fileURLWithPath: "/private/tmp", isDirectory: true).resolvingSymlinksInPath().path,
              let attributes = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              attributes.isDirectory == true, attributes.isSymbolicLink != true else { throw ConfigurationError.invalidRoot }
        return Self(root: url.resolvingSymlinksInPath())
    }
}
