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
    let output = await preview.stop()
    #expect(!output.incomplete)
    #expect(output.segments.contains { $0.system && $0.text.lowercased().contains("bicycle") })
    #expect(output.segments.contains { !$0.system && $0.text.lowercased().contains("пятниц") })
    #expect(preview.caption(system:true) == .unavailable)
    #expect(preview.caption(system:false) == .unavailable)
}
#endif
