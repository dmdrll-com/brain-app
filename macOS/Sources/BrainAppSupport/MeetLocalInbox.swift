import BrainCore
import Foundation

/// Only authenticated events enter this app-private inbox. Reuse the existing
/// lifecycle reader and retain the browser's observation time across transport.
struct MeetLocalInbox: Sendable {
    let root: URL
    private struct Header: Decodable {
        let version: Int
        let type: String
        let profile: String
        let action: String?
        let extensionVersion: String
    }

    func receive(_ body: Data, identity: MeetLocalIdentity, now: Date = Date()) throws {
        guard body.count <= 32768 else { throw CocoaError(.fileReadCorruptFile) }
        let header = try JSONDecoder().decode(Header.self, from: body)
        let version = header.extensionVersion.split(separator: ".", omittingEmptySubsequences: false)
        guard header.version == 1, header.profile == identity.profile, header.extensionVersion.utf8.count <= 24,
              (2...4).contains(version.count), version.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if header.type == "snapshot" {
            let snapshot = try JSONDecoder().decode(MeetBridgeSnapshot.self, from: body)
            guard snapshot.version == 1, snapshot.profile == identity.profile,
                  snapshot.tab >= 0, snapshot.tab < 2_147_483_648, snapshot.isFresh(at: now),
                  snapshot.code.utf8.count == 12,
                  snapshot.code.range(of: "^[a-z]{3}-[a-z]{4}-[a-z]{3}$", options: .regularExpression) != nil,
                  ["joined", "unknown", "disconnected", "left"].contains(snapshot.state),
                  snapshot.title.count <= 200, snapshot.participants.count <= 100,
                  snapshot.participants.allSatisfy({ $0.count <= 200 }) else { throw CocoaError(.fileReadCorruptFile) }
            try write(JSONEncoder().encode(snapshot), name: "\(identity.profile)-\(snapshot.tab).json")
        } else if header.type == "control" {
            guard header.action == "start" || header.action == "stop" else { throw CocoaError(.fileReadCorruptFile) }
        } else if header.type != "hello" { throw CocoaError(.fileReadCorruptFile) }
        let connection = try JSONSerialization.data(withJSONObject: ["version": 1, "profile": identity.profile,
            "extensionVersion": header.extensionVersion, "receivedAt": now.timeIntervalSince1970])
        try write(connection, name: "connection-\(identity.profile).json")
    }

    func removeSignals() throws {
        try validateRoot()
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let name = file.lastPathComponent
            let connection = name.count == 52 && name.hasPrefix("connection-") && name.hasSuffix(".json") &&
                UUID(uuidString: String(name.dropFirst(11).dropLast(5))) != nil
            if connection || MeetBridgeOwnedFiles.isOwned(name) || name == "app-status.json" {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    private func validateRoot() throws {
        guard root.standardizedFileURL.path == root.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
    }

    private func write(_ data: Data, name: String) throws {
        try validateRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = root.appendingPathComponent(name)
        guard (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try data.write(to: target, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }
}
