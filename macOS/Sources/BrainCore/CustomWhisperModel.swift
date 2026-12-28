#if os(macOS) || os(iOS)
import Foundation

/// Only the app's private copy is used. Paths and model bytes never enter BrainFolders.json.
public struct CustomWhisperModel: Sendable {
    public enum Failure: Error, LocalizedError {
        case incompatible, missing, tooLarge
        public var errorDescription: String? {
            switch self {
            case .incompatible: "Choose a trusted whisper.cpp GGML model (.bin). This file could not be loaded."
            case .missing: "Import your Whisper model again or switch to the built-in model."
            case .tooLarge: "This model is too large for this device. Choose a smaller or quantized model."
            }
        }
    }

    private struct Selection: Codable {
        let id: UUID
        let name: String
    }
    private let directory: URL
    private var manifest: URL { directory.appendingPathComponent("selection.json") }

    public init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) {
        directory = root.appendingPathComponent("Brain/WhisperModels", isDirectory: true)
    }

    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".bin") }

    private func selection() throws -> Selection? {
        guard FileManager.default.fileExists(atPath: manifest.path) else { return nil }
        return try JSONDecoder().decode(Selection.self, from: Data(contentsOf: manifest))
    }

    public var displayName: String? { try? selection()?.name }

    public func selectedURL() throws -> URL? {
        guard let item = try selection() else { return nil }
        let url = file(item.id)
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw Failure.missing }
        return url
    }

    public func reset() throws {
        guard FileManager.default.fileExists(atPath: manifest.path) else { return }
        let prior = try? selection()
        try FileManager.default.removeItem(at: manifest)
        if let prior { try? FileManager.default.removeItem(at: file(prior.id)) }
    }

    public func install(from source: URL, validate: @Sendable (URL) throws -> Void) throws {
        guard source.isFileURL, source.pathExtension.lowercased() == "bin" else { throw Failure.incompatible }
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var local = directory
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try local.setResourceValues(flags)
        let next = Selection(id: UUID(), name: source.lastPathComponent)
        let target = file(next.id)
        var coordination: NSError?
        var copied: Result<Void, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges, error: &coordination) { url in
            copied = Result {
                let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true,
                      let size = info.fileSize, size > 1_000_000 else { throw Failure.incompatible }
                #if os(iOS)
                let limit = min(650_000_000, Int(ProcessInfo.processInfo.physicalMemory / 8))
                #else
                let limit = min(3_500_000_000, Int(ProcessInfo.processInfo.physicalMemory / 3))
                #endif
                guard size <= limit else { throw Failure.tooLarge }
                try fm.copyItem(at: url, to: target)
            }
        }
        do {
            if let coordination { throw coordination }
            guard let copied else { throw Failure.incompatible }
            try copied.get()
            let input = try FileHandle(forReadingFrom: target)
            defer { try? input.close() }
            guard let data = try input.read(upToCount: 48), data.count == 48 else { throw Failure.incompatible }
            let header = data.withUnsafeBytes { bytes in
                (0..<12).map { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
            }
            guard header[0] == 0x67676d6c, (50_000...52_000).contains(header[1]),
                  (1...1500).contains(header[2]), [384,512,768,1024,1280].contains(header[3]),
                  header[4] == header[3] / 64, (1...32).contains(header[5]),
                  (1...448).contains(header[6]), header[7] == header[3], header[8] == header[4],
                  (1...32).contains(header[9]), [80,128].contains(header[10]) else { throw Failure.incompatible }
            #if os(iOS)
            guard header[3] <= 768 else { throw Failure.tooLarge }
            #endif
            try validate(target)
            try Task.checkCancellation()
            let previous = try? selection()
            try JSONEncoder().encode(next).write(to: manifest, options: .atomic)
            if let previous { try? fm.removeItem(at: file(previous.id)) }
        } catch {
            try? fm.removeItem(at: target)
            throw error
        }
    }
}
#endif
