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

#if os(macOS) || os(iOS)
import AVFoundation

@Test("Microphone captions distinguish silence, sound and a stalled input on iPhone and Mac")
func microphoneCaptionSignal() throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2))
    let samples = try #require(buffer.floatChannelData?[0])
    let feed = PreviewFeed()
    defer { feed.finish() }
    #expect(feed.signal(at: .now) == .noInput)
    buffer.frameLength = 2
    samples[0] = 0
    samples[1] = 0
    feed.accept(buffer)
    #expect(feed.signal(at: .now) == .quiet)
    samples[1] = -0.25
    feed.accept(buffer)
    #expect(feed.signal(at: .now) == .listening)
    #expect(feed.signal(at: .now + .seconds(5)) == .noInput)
}

@Test("Live preview detects language and emits text before stop at 48 kHz",
      .enabled(if: ProcessInfo.processInfo.environment["BRAIN_SPEECH_PCM"] != nil))
func preview() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["BRAIN_SPEECH_PCM"])
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".tinyasr/models/en-ru-uk.tzf")
    let samples = try Data(contentsOf: URL(fileURLWithPath: path)).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    for channels: AVAudioChannelCount in [1, 2] {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: channels))
        let feed = PreviewFeed()
        let lines = AsyncStream<String>.makeStream()
        for start in stride(from: 0, to: samples.count, by: 1600) {
            let n = min(1600, samples.count - start) * 3
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)))
            buffer.frameLength = AVAudioFrameCount(n)
            for channel in 0..<Int(channels) {
                for i in 0..<n { buffer.floatChannelData![channel][i] = samples[start + i / 3] }
            }
            feed.accept(buffer)
        }
        feed.pipe.continuation.finish()
        let final = await feed.run(url: url) { value in lines.continuation.yield(value) }
        #expect(!final.incomplete)
        try #require(final.segments.count == 2)
        #expect(final.segments.first?.text.lowercased().contains("сегодня") == true)
        #expect(final.segments.last?.text.lowercased().contains("пятниц") == true)
        #expect(final.segments.allSatisfy { $0.start < $0.end })
        #expect(final.segments[0].start < final.segments[1].start)
        lines.continuation.finish()
        var results = [String]()
        for await line in lines.stream { results.append(line) }
        #expect(results.count > 1)
        #expect(results.contains { $0.lowercased().contains("сегодня") })
    }
}
#endif

#if os(macOS) || os(iOS)
@Test("Long dictation keeps completed segments and the last partial buffer",
      .enabled(if: ProcessInfo.processInfo.environment["BRAIN_SPEECH_PCM"] != nil))
func continuousDictation() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["BRAIN_SPEECH_PCM"])
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".tinyasr/models/en-ru-uk.tzf")
    let samples = try Data(contentsOf: URL(fileURLWithPath: path)).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
    let feed = PreviewFeed()
    for _ in 0..<7 {
        for start in stride(from: 0, to: samples.count, by: 2048) {
            let n = min(2048, samples.count - start)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)))
            buffer.frameLength = AVAudioFrameCount(n)
            for i in 0..<n { buffer.floatChannelData![0][i] = samples[start + i] }
            feed.accept(buffer)
        }
    }
    feed.finish()
    let result = await feed.run(url: url, system: true) { _ in }
    #expect(!result.incomplete)
    #expect(result.segments.count >= 2)
    #expect(result.segments.allSatisfy { $0.system && !$0.text.isEmpty })
    #expect(result.segments.last?.text.lowercased().contains("пятниц") == true)
}
#endif
