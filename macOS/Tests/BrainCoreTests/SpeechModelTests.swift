import BrainCore
import Foundation
import Testing

@Test func pauseCutsPartitionEverySample() {
    var audio = [Float](repeating: 0.12, count: 1_000_001)
    for i in 410000..<416000 { audio[i] = 0 }
    let ranges = UltraSession.ranges(audio)
    #expect(ranges[0].upperBound > 410000 && ranges[0].upperBound < 416000)
    #expect(ranges.map(\.count).reduce(0,+) == audio.count)
    #expect(ranges.allSatisfy { $0.count <= 480000 })
    #expect(UltraSession.ranges([]).isEmpty)
}

@Test func rejectIncompleteModel() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("truncated".utf8).write(to: url)
    #expect(throws: SpeechFailure.self) { try SpeechModel.verify(url) }
}
