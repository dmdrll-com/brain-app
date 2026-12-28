import Foundation
import XCTest
@testable import BrainCore

final class MarkdownShoppingListFileTests: XCTestCase {
    func testAppendPreservesExistingBytesAndDeduplicatesLegacyEvents() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Shopping.md")
        let legacyID = UUID()
        let firstID = UUID()
        let secondID = UUID()
        let original = Data("# Shopping\r\n- [x] Tea <!-- brain-recording:\(legacyID.uuidString) -->".utf8)
        try original.write(to: file)

        XCTAssertEqual(try MarkdownShoppingListFile.append(item: "Tea", sourceID: legacyID, to: file), .duplicate)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try MarkdownShoppingListFile.append(item: "Bread", sourceID: firstID, to: file), .added)
        XCTAssertEqual(try MarkdownShoppingListFile.append(item: "Bread", sourceID: firstID, to: file), .duplicate)
        XCTAssertEqual(try MarkdownShoppingListFile.append(item: "Milk", sourceID: secondID, to: file), .added)
        let final = try Data(contentsOf: file)
        XCTAssertTrue(final.starts(with: original))
        XCTAssertEqual(String(decoding: final.dropFirst(original.count), as: UTF8.self),
                       "\r\n- [ ] Bread <!-- brain-recording:\(firstID.uuidString.lowercased()) -->\r\n" +
                       "- [ ] Milk <!-- brain-recording:\(secondID.uuidString.lowercased()) -->\r\n")
    }

    func testMissingTargetCanRetryWhenAccessIsRestored() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: file) }
        let event = UUID()
        XCTAssertThrowsError(try MarkdownShoppingListFile.append(item: "Bread", sourceID: event, to: file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try Data("# Shopping\n".utf8).write(to: file, options: .withoutOverwriting)
        XCTAssertEqual(try MarkdownShoppingListFile.append(item: "Bread", sourceID: event, to: file), .added)
    }
}
