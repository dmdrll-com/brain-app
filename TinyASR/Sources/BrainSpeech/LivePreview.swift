#if os(iOS) || os(macOS)
@preconcurrency import AVFoundation
import Combine

public struct LiveSegment: Sendable {
    public let system: Bool
    public let start: Double
    public let end: Double
    public let text: String
}

public struct LiveResult: Sendable {
    public var segments: [LiveSegment] = []
    public var incomplete = false
}

/// A bounded queue per source. Only finalized text survives a session.
public final class PreviewFeed: Sendable {
    struct Block: Sendable {
        let samples: [Float]
        let rate: Double
    }
    let pipe = AsyncStream<Block>.makeStream(bufferingPolicy: .bufferingOldest(512))
    private let lock = NSLock()
    private nonisolated(unsafe) var lost = false
    public init() {}
    func finish() { pipe.continuation.finish() }
    private func markLost() { lock.withLock { lost = true } }

    public func accept(_ buffer: AVAudioPCMBuffer, _: AVAudioTime? = nil) {
        guard buffer.frameLength > 0 else { return }
        guard let channels = buffer.floatChannelData, buffer.format.channelCount > 0 else { markLost(); return }
        let count = Int(buffer.frameLength)
        let stride = buffer.stride
        var samples = (0..<count).map { channels[0][$0 * stride] }
        if buffer.format.channelCount == 2 {
            for i in samples.indices { samples[i] = (samples[i] + channels[1][i * stride]) * 0.5 }
        }
        if case .dropped = pipe.continuation.yield(Block(samples: samples, rate: buffer.format.sampleRate)) {
            markLost()
        }
    }

    func run(url: URL, system: Bool = false, update: @Sendable (String) async -> Void) async -> LiveResult {
        var result = LiveResult()
        var decoder: PreviewDecoder?
        var time = 0.0, start = 0.0
        func commit(_ text: String) {
            if !text.isEmpty {
                result.segments.append(LiveSegment(system: system, start: start, end: time, text: text))
            }
            start = time
        }
        do {
            for await block in pipe.stream {
                if decoder?.rate != block.rate {
                    if let decoder { commit(try decoder.finish()) }
                    decoder = try PreviewDecoder(url: url, rate: block.rate)
                }
                time += Double(block.samples.count) / block.rate
                if let line = try decoder?.consume(block.samples) { await update(line) }
                if let final = decoder?.completed {
                    commit(final)
                    decoder?.completed = nil
                }
            }
            if let decoder { commit(try decoder.finish()) }
        } catch {
            if let partial = decoder?.previous { commit(partial) }
            result.incomplete = true
            finish()
        }
        if lock.withLock({ lost }) { result.incomplete = true }
        return result
    }
}

private final class PreviewDecoder {
    let rate: Double
    let model: TinyRecognizer
    let converter: AVAudioConverter
    private var pending = [Float]()
    private var stream: TinyRecognizer.Stream?
    private var frames = 0
    var previous = ""
    var completed: String?

    func finish() throws -> String {
        if stream == nil && !pending.isEmpty {
            if pending.count < 32000 { pending += Array(repeating: 0, count: 32000 - pending.count) }
            guard let language = try pending.withUnsafeBufferPointer({ try model.detect($0) }) else { return "" }
            stream = try TinyRecognizer.Stream(owner: model, language: language)
        }
        guard let stream else { return "" }
        if !pending.isEmpty {
            let tail = try pending.withUnsafeBufferPointer { try stream.push($0) }
            if !tail.isEmpty { previous = tail }
        }
        let final = try stream.finish()
        return final.isEmpty ? previous : final
    }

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
            completed = text.isEmpty ? previous : text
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
    private var sources: [(PreviewFeed, Task<LiveResult, Never>)] = []
    private var generation = UUID()
    public var micRunning: Bool { engine?.isRunning == true }

    public func start(url: URL, microphone: Bool, system: PreviewFeed? = nil) throws {
        guard !active else { throw TinyError.decode }
        if microphone {
            let engine = AVAudioEngine()
            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else { throw TinyError.decode }
            let feed = PreviewFeed()
            node.installTap(onBus: 0, bufferSize: 2048, format: nil, block: feed.accept)
            do { try engine.start() }
            catch { node.removeTap(onBus: 0); throw error }
            self.engine = engine
            listen(feed, url: url, system: false)
        }
        if let system { listen(system, url: url, system: true) }
        active = true
    }

    private func listen(_ feed: PreviewFeed, url: URL, system: Bool) {
        let token = generation
        sources.append((feed, Task.detached(priority: .userInitiated) {
            await feed.run(url: url, system: system) { value in
                await MainActor.run {
                    if LivePreview.shared.generation == token { LivePreview.shared.text = value }
                }
            }
        }))
    }

    public func stop() async -> LiveResult {
        generation = UUID()
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        let pending = sources
        sources.removeAll()
        active = false
        text = ""
        for (feed, _) in pending { feed.finish() }
        var result = LiveResult()
        for (_, task) in pending {
            let output = await task.value
            result.segments += output.segments
            if output.incomplete { result.incomplete = true }
        }
        result.segments.sort { $0.start < $1.start }
        return result
    }
}
#endif
