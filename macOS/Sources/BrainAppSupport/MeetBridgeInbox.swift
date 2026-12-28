import BrainCore
import Foundation

/// File handoff stays inside an owner-selected dedicated folder. No listener/network entitlement.
public struct MeetBridgeInbox: Sendable {
    public let root: URL
    public init(root: URL) { self.root = root }

    /// Delete expired handoff files without loading their private content. Evidence
    /// packages have their own retention policy; this applies only to bridge snapshots.
    public func expireSnapshots(at now: Date = Date()) {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isSymbolicLinkKey, .isRegularFileKey]) else { return }
        for url in urls.prefix(128) where MeetBridgeOwnedFiles.isOwned(url.lastPathComponent) {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isSymbolicLinkKey, .isRegularFileKey]),
                  values.isSymbolicLink != true, values.isRegularFile == true, let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) > 120 else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    public func snapshots() -> [MeetBridgeSnapshot] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        ) else { return [] }
        return urls.filter { $0.pathExtension == "json" && MeetBridgeOwnedFiles.isOwned($0.lastPathComponent) }.prefix(64).compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size <= 32768,
                  let data = try? Data(contentsOf: url),
                  let value = try? JSONDecoder().decode(MeetBridgeSnapshot.self, from: data),
                  UUID(uuidString: value.profile) != nil, value.tab >= 0, value.tab < 2_147_483_648,
                  url.lastPathComponent == "\(value.profile.lowercased())-\(value.tab).json",
                  value.code.range(of: "^[a-z]{3}-[a-z]{4}-[a-z]{3}$", options: .regularExpression) != nil,
                  ["joined", "unknown", "disconnected", "left"].contains(value.state),
                  value.title.count <= 200, value.participants.count <= 100,
                  value.participants.allSatisfy({ $0.count <= 200 }) else { return nil }
            return value
        }
    }
}

/// Reject both directions of containment, including aliases, before granting or
/// changing either folder role. The bridge must never write inside canonical data.
enum MeetBridgeFolderPolicy {
    private static func resolvedPath(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path) && existing.path != "/" {
            missing.append(existing.lastPathComponent)
            existing.deleteLastPathComponent()
        }
        var resolved = existing.resolvingSymlinksInPath()
        for component in missing.reversed() { resolved.appendPathComponent(component) }
        return resolved.path
    }

    static func overlaps(_ lhs: URL, _ rhs: URL) -> Bool {
        let a = resolvedPath(lhs)
        let b = resolvedPath(rhs)
        return a == b || a.hasPrefix(b.hasSuffix("/") ? b : b + "/") || b.hasPrefix(a.hasSuffix("/") ? a : a + "/")
    }
}


enum MeetBridgeOwnedFiles {
    static func isOwned(_ name: String) -> Bool {
        if name.count == 41, name.hasPrefix("."), name.hasSuffix(".tmp") {
            return UUID(uuidString: String(name.dropFirst().dropLast(4))) != nil
        }
        guard name.hasSuffix(".json"), name.count >= 43 else { return false }
        let profile = String(name.prefix(36))
        guard UUID(uuidString: profile) != nil, name.dropFirst(36).first == "-" else { return false }
        let number = String(name.dropFirst(37).dropLast(5))
        guard let tab = Int(number), tab >= 0, tab < 2_147_483_648 else { return false }
        return number == String(tab)
    }
}

struct MeetExtensionConnection: Decodable {
    let version: Int
    let profile: String
    let extensionVersion: String
    let receivedAt: TimeInterval
}

extension MeetBridgeInbox {
    func connections(at now: Date = Date()) -> [MeetExtensionConnection] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { return [] }
        return files.prefix(128).compactMap { file in
            guard file.lastPathComponent.hasPrefix("connection-"),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 4097) <= 4096,
                  let data = try? Data(contentsOf: file),
                  let connection = try? JSONDecoder().decode(MeetExtensionConnection.self, from: data),
                  connection.version == 1, UUID(uuidString: connection.profile) != nil,
                  file.lastPathComponent == "connection-\(connection.profile.lowercased()).json",
                  connection.extensionVersion.count <= 24,
                  connection.extensionVersion.range(of: "^[0-9]+(?:\\.[0-9]+){1,3}$", options: .regularExpression) != nil,
                  (0...15).contains(now.timeIntervalSince1970 - connection.receivedAt) else { return nil }
            return connection
        }
    }

    func publishAppState(_ state: String, profiles: [String] = []) throws {
        let manager = FileManager.default
        guard root.standardizedFileURL.path == root.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = root.appendingPathComponent("app-status.json")
        guard (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "state": state, "receivedAt": Date().timeIntervalSince1970, "profiles": profiles])
        try data.write(to: target, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }
}
