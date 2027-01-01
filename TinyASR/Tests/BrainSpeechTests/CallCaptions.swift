#if os(macOS)
import AVFoundation
import Testing
@testable import BrainSpeech

@Test func interleavedSystemStereoAndSignalTimeout() async throws {
    let format = try #require(AVAudioFormat(commonFormat:.pcmFormatFloat32, sampleRate:48000, channels:2, interleaved:true))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:2))
    buffer.frameLength = 2
    let feed = PreviewFeed()
    #expect(feed.signal(at:.now) == .noInput)
    let data = try #require(buffer.floatChannelData?[0])
    for i in 0..<4 { data[i] = 0 }
    feed.accept(buffer)
    #expect(feed.signal(at:.now) == .quiet)
    data[1] = 0.5
    data[3] = -0.25
    feed.accept(buffer)
    feed.finish()
    var blocks = [[Float]]()
    for await block in feed.pipe.stream { blocks.append(block.samples) }
    #expect(blocks == [[0,0],[0.25,-0.125]])
    #expect(feed.signal(at:.now) == .listening)
    #expect(feed.signal(at:.now + .seconds(5)) == .noInput)
}

@Test func integerAndOppositePhaseCallAudio() async throws {
    let feed = PreviewFeed()
    for interleaved in [false, true] {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000,
                                               channels: 2, interleaved: interleaved))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2))
        buffer.frameLength = 2
        let left = try #require(buffer.int16ChannelData)
        let right = interleaved ? left[0].advanced(by: 1) : left[1]
        left[0][0] = 16384
        right[0] = -16384
        left[0][buffer.stride] = -8192
        right[buffer.stride] = 8192
        feed.accept(buffer)
    }
    feed.finish()
    var blocks = [[Float]]()
    for await block in feed.pipe.stream { blocks.append(block.samples) }
    #expect(blocks == [[0.5, -0.25], [0.5, -0.25]])
}

private actor DraftProbe {
    var latest = [LiveSegment]()
    func receive(_ segments: [LiveSegment]) { latest = segments }
}

@Test("Both call captions update before Stop", .enabled(if:ProcessInfo.processInfo.environment["BRAIN_CALL_FIXTURES"] != nil))
@MainActor func independentCallCaptions() async throws {
    let directory = URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["BRAIN_CALL_FIXTURES"]))
    let model = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".tinyasr/models/en-ru-uk.tzf")
    let preview = LivePreview()
    let mic = PreviewFeed(), mac = PreviewFeed()
    preview.listen(mic,url:model,system:false)
    preview.listen(mac,url:model,system:true)
    func push(_ feed:PreviewFeed, _ name:String, stereo:Bool) throws {
        let file = try AVAudioFile(forReading:directory.appendingPathComponent(name+".wav"))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:4800))
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
        while file.framePosition < file.length {
            try file.read(into:buffer,frameCount:4800)
            if stereo {
                let pair = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4800))
                pair.frameLength = buffer.frameLength
                for c in 0..<2 {
                    pair.floatChannelData![c].update(from:buffer.floatChannelData![0],count:Int(buffer.frameLength))
                }
                feed.accept(pair)
            } else { feed.accept(buffer) }
        }
    }
    let probe = DraftProbe()
    preview.checkpoint(every: .milliseconds(20)) { await probe.receive($0) }
    try push(mic,"mic",stereo:false)
    try push(mac,"mac",stereo:true)
    var both = false
    for _ in 0..<150 {
        if case .words(let local) = preview.caption(system:false),
           case .words(let remote) = preview.caption(system:true),
           local.lowercased().contains("пятниц"), remote.lowercased().contains("bicycle") {
            both = true
            break
        }
        try await Task.sleep(for:.milliseconds(25))
    }
    #expect(both)
    for _ in 0..<100 {
        let snapshot = await probe.latest
        if snapshot.contains(where: { $0.system && $0.text.lowercased().contains("bicycle") })
            && snapshot.contains(where: { !$0.system && $0.text.lowercased().contains("пятниц") }) { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    let beforeStop = await probe.latest
    #expect(beforeStop.contains { $0.system && $0.text.lowercased().contains("bicycle") })
    #expect(beforeStop.contains { !$0.system && $0.text.lowercased().contains("пятниц") })
    let output = await preview.stop()
    #expect(!output.incomplete)
    #expect(output.segments.contains { $0.system && $0.text.lowercased().contains("bicycle") })
    #expect(output.segments.contains { !$0.system && $0.text.lowercased().contains("пятниц") })
    #expect(preview.caption(system:true) == .unavailable)
    #expect(preview.caption(system:false) == .unavailable)
}

@Test func delayedFinalCaptionUsesSpeechTime() {
    let speech = ContinuousClock.now
    let line = "The orange umbrella is on the kitchen table."
    #expect(LivePreview.isEcho(line, at: speech + .milliseconds(120), microphone: line, at: speech))
    #expect(!LivePreview.isEcho(line, at: speech + .seconds(3), microphone: line, at: speech))
    #expect(!LivePreview.isEcho("A different reply", at: speech, microphone: line, at: speech))
}

@Test func longAlignedEchoPreservesExtraWords() {
    let words = "please take the train to the city and meet us there"
    let mic = LiveSegment(system: false, start: 0, end: 4, text: words)
    let full = LiveSegment(system: true, start: 0.1, end: 5.46, text: words + " please take")
    #expect(LiveSegment.merged([mic, full]).map(\.text) == [full.text])
    let longMic = LiveSegment(system: false, start: 0, end: 6.64, text: full.text)
    let first = LiveSegment(system: true, start: 0.1, end: 4.14, text: words)
    let last = LiveSegment(system: true, start: 4.62, end: 5.38, text: "please take")
    #expect(LiveSegment.merged([longMic, first, last]).map(\.text) == [full.text])
    let numbered = LiveSegment(system: false, start: 0, end: 6.64, text: full.text + " 9")
    let reply = LiveSegment(system: true, start: 6.46, end: 6.6, text: "ten")
    #expect(LiveSegment.merged([numbered, first, last, reply]).map(\.text) == [numbered.text, reply.text])
    let correction = LiveSegment(system: true, start: 0.1, end: 5.46, text: words + " on Tuesday")
    #expect(LiveSegment.merged([longMic, correction]).count == 2)
    let repeatLine = LiveSegment(system: true, start: 5, end: 9, text: words)
    #expect(LiveSegment.merged([mic, repeatLine]).count == 2)
}

@Test func phraseTimingAndEchoes() {
    let words: [TinyRecognizer.Word] = [
        .init(text: "Green", start: 0.2, end: 0.5),
        .init(text: "bicycle", start: 0.5, end: 1),
        .init(text: "outside.", start: 1, end: 1.5),
        .init(text: "Friday", start: 1.6, end: 2),
        .init(text: "Morning", start: 3, end: 4)
    ]
    let mic = LiveSegment.phrases(words, system: false, offset: 50, limit: 53.5)
    #expect(mic.map(\.start) == [50.2, 51.6, 53])
    #expect(mic.map(\.end) == [51.5, 52, 53.5])
    let echo = LiveSegment(system: true, start: 50, end: 51.4, text: "green bicycle outside!")
    let repeatLater = LiveSegment(system: true, start: 55, end: 56, text: echo.text)
    let reply = LiveSegment(system: true, start: 50, end: 51, text: "A different phrase")
    let merged = LiveSegment.merged(mic + [echo, reply, repeatLater])
    #expect(merged.map(\.text) == [reply.text] + mic.map(\.text) + [repeatLater.text])
    #expect(LiveSegment.merged([echo, echo]).count == 2)
    #expect(LivePreview.sameCaption(mic[0].text, echo.text))
    #expect(!LivePreview.sameCaption("Yes", "Yes"))
    #expect(!LivePreview.sameCaption(mic[0].text, reply.text))
    let padded = LiveSegment.phrases(words, system: false, offset: 2, limit: 2.1)
    #expect(!padded.isEmpty && padded.allSatisfy { $0.start < $0.end && $0.end <= 2.1 })
}

@Test("A loopback split at punctuation matches the complete simultaneous phrase")
func splitCallEcho() {
    for system in [false, true] {
        let first = LiveSegment(system: system, start: 22.16, end: 24.40,
                                text: "The orange umbrella is on the kitchen table.")
        let last = LiveSegment(system: system, start: 24.84, end: 27.32,
                               text: "Our next meeting starts on Tuesday at 10.")
        let whole = LiveSegment(system: !system, start: 22.09, end: 27.25,
                                text: "The orange umbrella is on the kitchen table, our next meeting starts on Tuesday at 10.")
        let result = LiveSegment.merged([last, whole, first])
        #expect(result.map(\.text) == (system ? [whole.text] : [first.text, last.text]))
        #expect(result.allSatisfy { !$0.system })
        #expect(LiveSegment.merged([first, whole]).count == 2)
        let different = LiveSegment(system: system, start: last.start, end: last.end, text: "This is a different message.")
        #expect(LiveSegment.merged([first, whole, different]).count == 3)
        #expect(LivePreview.sameCaption(last.text, whole.text))
        #expect(!LivePreview.sameCaption(whole.text, last.text))
    }
}

@Test func overlappingCallChannelsKeepCorrections() {
    let line = "The purple suitcase is at the train station. Our next meeting starts on Monday at 9."
    let voice = LiveSegment(system: false, start: 6.6, end: 11.6, text: line)
    func count(_ text: String, start: Double = 6.7, end: Double = 11.5) -> Int {
        let copy = LiveSegment(system: true, start: start, end: end, text: text)
        return LiveSegment.merged([voice, copy]).count
    }
    #expect(count(line.replacingOccurrences(of: "suitcase is", with: "suitcases")) == 1)
    let truncated = "The purple suitcase is at the train station. Our next dating starts on Monday at"
    #expect(count(truncated, end: 11.062) == 1)
    #expect(count(truncated, end: 10.8) == 2)
    #expect(count("The purple suitcase is at the train station. Our next meeting starts on Tuesday at") == 2)
    #expect(LivePreview.sameCaption(line.replacingOccurrences(of: "suitcase is", with: "suitcases"), line))
    let tail = "Our next meeting starts on Monday at 9."
    #expect(count(tail, start: 9) == 1)
    #expect(count(tail, start: 11.7, end: 14) == 2)
    #expect(count(tail.replacingOccurrences(of: "9", with: "10"), start: 9) == 2)
    #expect(count(line.replacingOccurrences(of: "Monday", with: "Tuesday")) == 2)
    #expect(count("at 9", start: 11) == 2)
}

@Test func shortLoopbackTail() {
    // Synthetic Telegram call. The other party sends a different phrase.
    let mic = LiveSegment(system: false, start: 28.554, end: 31.394,
                          text: "Yellow Mountain VII, the train arrives at noon.")
    let remote = LiveSegment(system: true, start: 24.94, end: 26.74,
                             text: "Blue ocean nine.")
    func merged(_ words: String, start: Double = 30.1, end: Double = 31.46) -> [String] {
        let sound = LiveSegment(system: true, start: start, end: end, text: words)
        return LiveSegment.merged([sound, mic, remote]).map(\.text)
    }
    let tail = "The train arrives at noon."
    #expect(merged(tail) == [remote.text, mic.text])
    #expect(merged("The train arrives at one.").count == 3)
    #expect(merged("No, the train arrives at noon.").count == 3)
    #expect(merged("at noon").count == 3)
    #expect(merged(tail, start: 31.4, end: 32.8).count == 3)
    #expect(merged(tail, start: 31.1, end: 31.46).count == 3)
    #expect(merged(tail, end: 31.7).count == 3)
    #expect(merged(tail, start: 28.55).count == 3)
}

@Test func loopbackWithEarlierSystemSpeech() {
    let first = LiveSegment(system: true, start: 131.6, end: 136.6,
        text: "Please keep these earlier words. The green bicycle is at the library.")
    let last = LiveSegment(system: true, start: 136.9, end: 139.3,
        text: "Our next meeting starts on Friday at nine.")
    let text = "The green bicycle is at the library. " + last.text
    func merged(_ words: String, start: Double = 134.5) -> [String] {
        let mic = LiveSegment(system: false, start: start, end: start + 4.8, text: words)
        return LiveSegment.merged([last, mic, first]).map(\.text)
    }
    #expect(merged(text) == [first.text, last.text])
    #expect(merged(text.replacingOccurrences(of: "green", with: "blue")).count == 3)
    #expect(merged(text, start: 140).count == 3)
}

@Test func overlappingLoopbackPreservesUncertainWords() {
    let mic = LiveSegment(system: false, start: 15.3, end: 20.4,
        text: "The orange umbrella is on the kitchen table, our next meeting starts on Tuesday at 10.")
    let mixed = LiveSegment(system: true, start: 15.3, end: 17.9,
        text: "The orange umbrella is on the kitchen taste waiting.")
    let tail = LiveSegment(system: true, start: 18.1, end: 20.3,
        text: "Our next meeting starts on Tuesday at 10.")
    let merged = LiveSegment.merged([mic, mixed, tail])
    #expect(merged.count == 2)
    #expect(merged.contains { $0.text == mixed.text })
    let prefix = LiveSegment(system: true, start: 15.4, end: 19.4,
        text: "The orange umbrella is on the kitchen table, our next meeting starts on Tuesday...")
    let uncertain = LiveSegment(system: true, start: 19.9, end: 20.6, text: "Day of 10.")
    #expect(LiveSegment.merged([mic, prefix, uncertain]).map(\.text) == [mic.text, uncertain.text])
    let reply = LiveSegment(system: true, start: 19.9, end: 20.6, text: "No, at 11.")
    #expect(LiveSegment.merged([mic, prefix, reply]).count == 3)
    #expect(LiveSegment.merged([mic, prefix]).count == 2)
}

@Test("A late phrase on both inputs has a single, speech-relative timestamp",
      .enabled(if: ProcessInfo.processInfo.environment["BRAIN_CALL_FIXTURES"] != nil))
@MainActor func lateLoopback() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["BRAIN_CALL_FIXTURES"])
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path).appendingPathComponent("mac.wav"))
    let model = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".tinyasr/models/en-ru-uk.tzf")
    let preview = LivePreview()
    let mic = PreviewFeed(), system = PreviewFeed()
    let format = file.processingFormat
    let capacity = AVAudioFrameCount(format.sampleRate / 5)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity))
    let silence = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity))
    silence.frameLength = capacity
    silence.floatChannelData![0].update(repeating: 0, count: Int(capacity))
    for _ in 0..<250 { mic.accept(silence); system.accept(silence) }
    while file.framePosition < file.length {
        try file.read(into: buffer, frameCount: capacity)
        mic.accept(buffer)
        system.accept(buffer)
    }
    for _ in 0..<35 { mic.accept(silence); system.accept(silence) }
    preview.listen(mic, url: model, system: false)
    preview.listen(system, url: model, system: true)
    let result = await preview.stop()
    #expect(!result.incomplete)
    let matches = result.segments.filter { $0.text.lowercased().contains("bicycle") }
    #expect(matches.count == 1)
    let phrase = try #require(matches.first)
    #expect(phrase.start >= 49 && phrase.start < 54)
    #expect(phrase.end > phrase.start && phrase.end < 59)
}
#endif
