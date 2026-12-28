import Foundation

public enum MarkdownShoppingListFile {
    public enum AppendResult: Equatable, Sendable {
        case added
        case duplicate
    }

    /// Appends one event to an explicitly selected Markdown file.
    /// The caller holds the folder or file grant for the operation.
    public static func append(item: String, sourceID: UUID, to file: URL) throws -> AppendResult {
        let line = item.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, file.isFileURL, file.pathExtension.lowercased() == "md" else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let marker = "<!-- brain-recording:\(sourceID.uuidString.lowercased()) -->"
        var coordinationError: NSError?
        var result: Result<AppendResult, Error> = .failure(CocoaError(.fileWriteUnknown))
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forMerging, error: &coordinationError) { url in
            result = Result {
                var data = try Data(contentsOf: url)
                guard let text = String(data: data, encoding: .utf8) else {
                    throw CocoaError(.fileReadInapplicableStringEncoding)
                }
                if text.range(of: marker, options: .caseInsensitive) != nil { return .duplicate }
                let newline = text.contains("\r\n") ? "\r\n" : "\n"
                if !data.isEmpty, data.last != 0x0A { data.append(contentsOf: newline.utf8) }
                let safeItem = line.replacingOccurrences(of: "<", with: "&lt;")
                data.append(contentsOf: "- [ ] \(safeItem) \(marker)\(newline)".utf8)
                try data.write(to: url, options: .atomic)
                return .added
            }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }
}
