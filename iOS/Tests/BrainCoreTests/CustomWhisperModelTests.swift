import Foundation
import XCTest
import BrainCore

final class CustomWhisperModelTests: XCTestCase {
    func testImportRollbackAndReset() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CustomWhisperModel(root: directory)
        let source = directory.appendingPathComponent("example.bin")
        let header: [UInt32] = [0x67676d6c, 51865, 1500, 512, 8, 6, 448, 512, 8, 6, 80, 1009]
        var bytes = header.withUnsafeBytes { Data($0) }
        bytes.append(Data(repeating: 0, count: 1_000_000))
        try bytes.write(to: source)
        try store.install(from: source) { copy in
            XCTAssertNotEqual(copy, source)
            XCTAssertEqual(try Data(contentsOf: copy).count, 1_000_048)
        }
        let selected = try XCTUnwrap(CustomWhisperModel(root: directory).selectedURL())
        XCTAssertEqual(store.displayName, "example.bin")
        XCTAssertThrowsError(try store.install(from: source) { _ in throw CustomWhisperModel.Failure.incompatible })
        XCTAssertEqual(try store.selectedURL(), selected)
        try Data(repeating: 0, count: 1_000_048).write(to: source)
        XCTAssertThrowsError(try store.install(from: source) { _ in XCTFail("Invalid header passed validation") })
        XCTAssertEqual(try store.selectedURL(), selected)
        try store.reset()
        XCTAssertNil(try store.selectedURL())
        XCTAssertFalse(FileManager.default.fileExists(atPath: selected.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
}
