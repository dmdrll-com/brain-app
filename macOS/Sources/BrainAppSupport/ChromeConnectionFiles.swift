import CryptoKit
import Foundation

/// Exports only bundled browser resources into the owner's dedicated connection
/// folder. Chrome grants its own directory access; no native executable is copied.
public enum ChromeConnectionFiles {
    public static func prepare(at root: URL, extensionSource: URL) throws {
        let manager = FileManager.default
        guard root.standardizedFileURL.path == root.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: extensionSource.appendingPathComponent("manifest.json"))) as? [String: Any]
        guard let key = manifest?["key"] as? String, let data = Data(base64Encoded: key) else { throw CocoaError(.fileReadCorruptFile) }
        let alphabet = Array("abcdefghijklmnop")
        let extensionID = SHA256.hash(data: data).prefix(16).flatMap { [alphabet[Int($0 >> 4)], alphabet[Int($0 & 15)]] }.map(String.init).joined()
        let marker = root.appendingPathComponent("brain-connection.json")
        if manager.fileExists(atPath: marker.path) {
            guard (try marker.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true,
                  let previous = try JSONSerialization.jsonObject(with: Data(contentsOf: marker)) as? [String: Any],
                  previous["format"] as? String == "brain-meet-connection", previous["version"] as? Int == 1,
                  previous["extensionID"] as? String == extensionID else { throw CocoaError(.fileWriteInvalidFileName) }
        } else {
            let contents = try manager.contentsOfDirectory(atPath: root.path)
            guard contents.allSatisfy({ $0 == ".DS_Store" }) else { throw CocoaError(.fileWriteInvalidFileName) }
        }
        // Persist ownership before creating any other artifacts. A failed first
        // export can then be retried in the same folder without deleting data.
        let value: [String: Any] = ["format": "brain-meet-connection", "version": 1, "extensionID": extensionID]
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]).write(to: marker, options: .atomic)
        let inbox = root.appendingPathComponent("BrainMeetSnapshots", isDirectory: true)
        if manager.fileExists(atPath: inbox.path) {
            let values = try inbox.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileWriteInvalidFileName) }
        } else {
            try manager.createDirectory(at: inbox, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let destination = root.appendingPathComponent("MeetExtension", isDirectory: true)
        let staging = root.appendingPathComponent(".extension-update-\(UUID())", isDirectory: true)
        defer { try? manager.removeItem(at: staging) }
        try manager.copyItem(at: extensionSource, to: staging)
        var backup: URL?
        if manager.fileExists(atPath: destination.path) {
            guard (try destination.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true else { throw CocoaError(.fileWriteInvalidFileName) }
            let backupRoot = root.appendingPathComponent(".BrainExtensionBackups", isDirectory: true)
            if manager.fileExists(atPath: backupRoot.path) {
                let values = try backupRoot.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileWriteInvalidFileName) }
            }
            let saved = backupRoot.appendingPathComponent("\(UUID())/MeetExtension", isDirectory: true)
            try manager.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.moveItem(at: destination, to: saved)
            backup = saved
        }
        do { try manager.moveItem(at: staging, to: destination) }
        catch {
            if let backup { try? manager.moveItem(at: backup, to: destination) }
            throw error
        }

    }
}
