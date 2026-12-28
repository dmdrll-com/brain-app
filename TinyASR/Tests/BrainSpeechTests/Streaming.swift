import Foundation
import Testing
@testable import BrainSpeech

@Test("No disk recording required for partial and final transcripts",
      .enabled(if: ProcessInfo.processInfo.environment["BRAIN_SPEECH_PCM"] != nil))
func streaming() throws {
    let path = try #require(ProcessInfo.processInfo.environment["BRAIN_SPEECH_PCM"])
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".tinyasr/models/en-ru-uk.tzf")
    let engine = try TinyRecognizer(url: url, threads: 1)
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    let audio = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    try audio.withUnsafeBufferPointer { samples in
        #expect(try engine.detect(samples) == "ru")
        let words = try engine.recognize(samples)
        #expect(words.contains { $0.text.lowercased().contains("пятниц") })
        let stream = try TinyRecognizer.Stream(owner: engine, language: "ru")
        var first: Int?
        for i in stride(from: 0, to: samples.count, by: 1600) {
            let part = try stream.push(UnsafeBufferPointer(rebasing: samples[i..<min(i+1600, samples.count)]))
            if first == nil && !part.isEmpty { first = i + 1600 }
        }
        let end = try stream.finish()
        print("First partial at sample", first ?? -1, "of", samples.count, "final", end)
        #expect((first ?? samples.count) < samples.count)
        #expect(end.lowercased().contains("пятниц"))
        #expect(throws: TinyError.self) { _ = try stream.finish() }
    }
}
