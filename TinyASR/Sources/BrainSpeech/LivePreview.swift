#if os(iOS) || os(macOS)
@preconcurrency import AVFoundation
import Combine

/// Lossy display only. Never feeds the recording archive or Markdown exporter.
public final class PreviewFeed: Sendable {
    struct Block: Sendable {
        let samples: [Float]
        let rate: Double
    }
    let pipe = AsyncStream<Block>.makeStream(bufferingPolicy: .bufferingNewest(64))
    public init() {}

    public func accept(_ buffer: AVAudioPCMBuffer, _: AVAudioTime? = nil) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0,
              buffer.format.channelCount > 0, !buffer.format.isInterleaved else { return }
        let count = Int(buffer.frameLength)
        var samples = Array(UnsafeBufferPointer(start: channels[0], count: count))
        if buffer.format.channelCount == 2 {
            for i in samples.indices { samples[i] = (samples[i] + channels[1][i]) * 0.5 }
        }
        pipe.continuation.yield(Block(samples: samples, rate: buffer.format.sampleRate))
    }

    func run(url: URL, update: @Sendable (String) async -> Void) async throws {
        var decoder: PreviewDecoder?
        for await block in pipe.stream {
            if Task.isCancelled { return }
            if decoder?.rate != block.rate { decoder = try PreviewDecoder(url: url, rate: block.rate) }
            if let line = try decoder?.consume(block.samples) { await update(line) }
        }
    }
}

private final class PreviewDecoder {
    let rate: Double
    let model: TinyRecognizer
    let converter: AVAudioConverter
    private var pending = [Float]()
    private var stream: TinyRecognizer.Stream?
    private var frames = 0
    private var previous = ""

    init(url: URL, rate: Double) throws {
        self.rate = rate
        guard rate.isFinite, rate > 0,
              let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let target = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let converter = AVAudioConverter(from: source, to: target) else { throw TinyError.decode }
        self.converter = converter
        model = try TinyRecognizer(url: url, threads: 1)
    }

    private final class Supply: @unchecked Sendable {
        var buffer: AVAudioPCMBuffer?
        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        func next(_: AVAudioPacketCount, _ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            guard let buffer else { status.pointee = .noDataNow; return nil }
            self.buffer = nil
            status.pointee = .haveData
            return buffer
        }
    }

    func consume(_ samples: [Float]) throws -> String? {
        let n = AVAudioFrameCount(samples.count)
        let capacity = AVAudioFrameCount(ceil(Double(n) * 16000 / rate)) + 256
        guard let input = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: n),
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { throw TinyError.decode }
        input.frameLength = n
        input.floatChannelData![0].update(from: samples, count: samples.count)
        let supply = Supply(input)
        var error: NSError?
        guard converter.convert(to: output, error: &error, withInputFrom: supply.next) != .error else { throw TinyError.decode }
        let pcm = UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))
        pending.append(contentsOf: pcm)
        // Detect once per segment, retaining the first words for the streaming decoder.
        if stream == nil {
            guard pending.count >= 32000 else { return nil }
            guard let language = try pending.withUnsafeBufferPointer({ try model.detect($0) }) else {
                pending.removeFirst(pending.count - 8000)
                return nil
            }
            stream = try TinyRecognizer.Stream(owner: model, language: language)
        }
        guard let stream, pending.count >= 1600 else { return nil }
        var text = try pending.withUnsafeBufferPointer { try stream.push($0) }
        frames += pending.count
        pending.removeAll(keepingCapacity: true)
        if frames >= 480000 || (frames >= 240000 && pcm.allSatisfy({ abs($0) < 0.008 })) {
            let final = try stream.finish()
            if !final.isEmpty { text = final }
            self.stream = nil
            frames = 0
            previous = ""
            return text.isEmpty ? nil : String(text.suffix(180))
        }
        guard !text.isEmpty, previous != text else { return nil }
        previous = text
        return String(text.suffix(180))
    }
}

@MainActor public final class LivePreview: ObservableObject {
    public static let shared = LivePreview()
    @Published public private(set) var text = ""
    @Published public private(set) var active = false
    private var engine: AVAudioEngine?
    private var tasks: [Task<Void, Never>] = []
    private var generation = UUID()

    public func start(url: URL, microphone: Bool, system: PreviewFeed? = nil) {
        stop()
        active = true
        if let system { listen(system, url: url) }
        guard microphone else { return }
        let engine = AVAudioEngine()
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { return }
        let feed = PreviewFeed()
        node.installTap(onBus: 0, bufferSize: 2048, format: nil, block: feed.accept)
        do {
            try engine.start()
            self.engine = engine
            listen(feed, url: url)
        } catch { node.removeTap(onBus: 0) }
    }

    private func listen(_ feed: PreviewFeed, url: URL) {
        let token = generation
        tasks.append(Task.detached(priority: .utility) {
            try? await feed.run(url: url) { value in
                await MainActor.run {
                    if LivePreview.shared.generation == token { LivePreview.shared.text = value }
                }
            }
        })
    }

    public func stop() {
        generation = UUID()
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        active = false
        text = ""
    }
}
#endif
