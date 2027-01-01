#if os(iOS) || os(macOS)
@preconcurrency import AVFoundation
import Combine

public struct LiveSegment: Sendable {
    public let system: Bool
    public let start: Double
    public let end: Double
    public let text: String
}

extension LiveSegment {
    static func phrases(_ words: [TinyRecognizer.Word], system: Bool,
                        offset: Double, limit: Double) -> [Self] {
        guard limit > offset else { return [] }
        var output = [Self]()
        var tokens = [String]()
        var begin = 0.0, end = 0.0
        func flush() {
            guard !tokens.isEmpty else { return }
            // A padded final buffer can place the last token past the actual input.
            let start = min(begin, max(offset, limit - 0.01))
            output.append(Self(system: system, start: start, end: min(limit, max(start + 0.01, end)),
                               text: tokens.joined(separator: " ")))
            tokens.removeAll(keepingCapacity: true)
        }
        for word in words {
            let token = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else { continue }
            let t = min(limit, offset + max(0, word.start))
            if t - end >= 0.8 { flush() }
            if tokens.isEmpty { begin = t }
            end = min(limit, max(t, offset + word.end))
            tokens.append(token)
            if let last = token.last, ".!?…".contains(last) { flush() }
        }
        flush()
        return output
    }

    // Match only simultaneous copies across inputs. A later repetition or short
    // acknowledgement may be a real reply. Prefer the direct microphone copy.
    static func merged(_ segments: [Self]) -> [Self] {
        let ordered = segments.sorted { $0.start < $1.start }
        let keys = ordered.map { normalized($0.text) }
        let mic = ordered.indices.filter { !ordered[$0].system }
        let mac = ordered.indices.filter { ordered[$0].system }
        var echoes = Set<Int>()

        // Either decoder may split a sentence at punctuation. Require a complete
        // word-for-word match across adjacent segments with matching time bounds.
        func match(_ whole: [Int], against parts: [Int]) {
            var first = 0
            for i in whole where keys[i].count >= 3 {
                let phrase = ordered[i]
                while first < parts.count && ordered[parts[first]].start < phrase.start - 0.45 {
                    first += 1
                }
                for start in first..<parts.count {
                    guard ordered[parts[start]].start <= phrase.start + 0.45 else { break }
                    // If overlapping speech corrupts one half of a loopback,
                    // discard only the independently verified, verbatim half.
                    // Keep the uncertain segment even if a few words repeat.
                    if !phrase.system, keys[i].count >= 12, start + 1 < parts.count {
                        let a = parts[start], b = parts[start + 1]
                        let left = ordered[a], right = ordered[b]
                        let gap = right.start - left.end
                        if abs(right.end - phrase.end) <= 0.55, (0...0.8).contains(gap),
                           left.end > phrase.start, right.start < phrase.end,
                           keys[i].prefix(5).elementsEqual(keys[a].prefix(5)),
                           keys[i].last == keys[b].last {
                            if keys[a].count >= 8, keys[i].starts(with: keys[a]),
                               keys[a].count * 5 >= keys[i].count * 4 {
                                echoes.insert(a)
                            }
                            if keys[b].count >= 6, keys[i].suffix(keys[b].count).elementsEqual(keys[b]) {
                                echoes.insert(b)
                            }
                        }
                    }
                    // Long, nearly simultaneous phrases can end in different
                    // decoder windows. Require the shorter channel to
                    // match verbatim, including any split fragments.
                    let aligned = keys[i].count >= 11 &&
                        abs(ordered[parts[start]].start - phrase.start) <= 0.15
                    var remaining = keys[i][...]
                    for end in start..<parts.count {
                        let part = parts[end]
                        let piece = ordered[part]
                        guard piece.end <= phrase.end + 0.55, piece.end > phrase.start,
                              piece.start < phrase.end, !keys[part].isEmpty,
                              end == start || piece.start - ordered[parts[end - 1]].end <= 0.8,
                              remaining.starts(with: keys[part]) else { break }
                        remaining = remaining.dropFirst(keys[part].count)
                        let restarted = phrase.system && remaining.count == 2 &&
                            keys[i].count >= 13 && remaining.elementsEqual(keys[i].prefix(2))
                        // Never discard the numeric ending or a subsequent correction.
                        let splitBeforeNumber = !phrase.system && end > start && keys[i].count >= 14 &&
                            remaining.count == 1 && remaining.first?.allSatisfy(\.isNumber) == true
                        if aligned, remaining.isEmpty || restarted || splitBeforeNumber,
                           (0...1.5).contains(phrase.end - piece.end),
                           piece.end - phrase.start >= 3 {
                            if phrase.system && remaining.isEmpty { echoes.insert(i) }
                            else { echoes.formUnion(parts[start...end]) }
                            break
                        }
                        if remaining.isEmpty {
                            if abs(piece.end - phrase.end) <= 0.55 {
                                if phrase.system { echoes.insert(i) }
                                else { echoes.formUnion(parts[start...end]) }
                            }
                            break
                        }
                    }
                }
            }
        }
        match(mic, against: mac)
        match(mac, against: mic)
        // Match a loopback even if the system decoder misses the beginning
        // during overlapping speech. Never remove a reply after the mic stops.
        var micIndex = 0
        for (index, j) in mac.enumerated() where !echoes.contains(j) {
            let sound = ordered[j]
            while micIndex < mic.count && ordered[mic[micIndex]].end <= sound.start { micIndex += 1 }
            for i in mic[micIndex...] {
                let voice = ordered[i]
                if voice.start >= sound.end { break }
                // A missing final token can shorten the copy by up to one word.
                guard (-0.35...0.60).contains(voice.end - sound.end),
                      sound.start >= voice.start - 0.35 else { continue }
                if index > 0 {
                    let previous = ordered[mac[index - 1]]
                    if previous.start < voice.start && previous.end > voice.start &&
                        sound.start - previous.end <= 0.8 { continue }
                }
                let direct = keys[i], copy = keys[j]
                // A brief loopback may start mid-sentence. For five or six words,
                // insist on sustained overlap and nearly identical ending times.
                let endDelta = abs(voice.end - sound.end)
                let alignedTail = (5...6).contains(copy.count) && direct.count >= copy.count + 2 &&
                    sound.start - voice.start >= 0.5 && min(sound.end, voice.end) - sound.start >= 1 &&
                    endDelta <= 0.12
                if (alignedTail || (copy.count >= 7 && endDelta <= 0.35)), direct.count > copy.count,
                   direct.suffix(copy.count).elementsEqual(copy) {
                    echoes.insert(j)
                } else if abs(voice.start - sound.start) <= 0.35,
                          Self.shortenedCopy(copy, of: direct) {
                    echoes.insert(j)
                }
            }
        }
        // System audio can carry earlier speech into the first half of a
        // loopback. Keep both system fragments intact to preserve that prefix.
        var cursor = 0
        for i in mic where !echoes.contains(i) && keys[i].count >= 12 {
            let voice = ordered[i]
            while cursor < mac.count && ordered[mac[cursor]].end <= voice.start { cursor += 1 }
            guard cursor + 1 < mac.count else { continue }
            let a = mac[cursor], b = mac[cursor + 1]
            let left = ordered[a], right = ordered[b]
            let split = keys[i].count - keys[b].count
            guard !echoes.contains(a), !echoes.contains(b),
                  left.start < voice.start, left.end > voice.start,
                  (0...0.8).contains(right.start - left.end),
                  right.start < voice.end, abs(right.end - voice.end) <= 0.55,
                  split >= 5, keys[a].count > split, keys[b].count >= 5,
                  keys[a].suffix(split).elementsEqual(keys[i].prefix(split)),
                  keys[i].suffix(keys[b].count).elementsEqual(keys[b]) else { continue }
            echoes.insert(i)
        }
        return ordered.indices.compactMap { echoes.contains($0) ? nil : ordered[$0] }
    }

    // Require a long, aligned phrase. One decoder can fuse adjacent
    // words or truncate the last word. Preserve divergent dates and replies.
    static func shortenedCopy(_ copy: [Substring], of direct: [Substring]) -> Bool {
        guard copy.count >= 14, direct.count == copy.count + 1 else { return false }
        let prefix = zip(copy, direct).prefix { $0 == $1 }.count
        guard prefix >= 2, prefix < copy.count - 3 else { return false }
        let word = copy[prefix]
        guard word.allSatisfy(\.isLetter), direct[prefix].allSatisfy(\.isLetter) else { return false }
        if copy.dropFirst(prefix + 1).elementsEqual(direct.dropFirst(prefix + 2)) {
            guard direct[prefix + 1].allSatisfy(\.isLetter), word.count <= 48 else { return false }
            let pair = direct[prefix] + direct[prefix + 1]
            return pair.count == word.count + 1 && word.indices.contains { index in
                let offset = word.distance(from: word.startIndex, to: index)
                return pair.prefix(offset).elementsEqual(word.prefix(offset))
                    && pair.dropFirst(offset + 1).elementsEqual(word.dropFirst(offset))
            }
        }
        return prefix >= 6 && copy.count - prefix >= 5 && word.count >= 6 &&
            direct[prefix].suffix(4).elementsEqual(word.suffix(4)) &&
            copy.dropFirst(prefix + 1).elementsEqual(direct.dropFirst(prefix + 1).dropLast())
    }

    static func normalized(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }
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
        let signalTime: ContinuousClock.Instant?
    }
    let pipe = AsyncStream<Block>.makeStream(bufferingPolicy: .bufferingOldest(512))
    private let lock = NSLock()
    private nonisolated(unsafe) var lost = false
    private nonisolated(unsafe) var lastInput: ContinuousClock.Instant?
    private nonisolated(unsafe) var lastSignal: ContinuousClock.Instant?
    public init() {}
    func signal(at now: ContinuousClock.Instant) -> LiveCaption {
        lock.withLock {
            guard let lastInput, lastInput.duration(to:now) < .seconds(4) else { return .noInput }
            guard let lastSignal, lastSignal.duration(to:now) < .seconds(4) else { return .quiet }
            return .listening
        }
    }
    func finish() { pipe.continuation.finish() }
    private func markLost() { lock.withLock { lost = true } }

    public func accept(_ buffer: AVAudioPCMBuffer, _: AVAudioTime? = nil) {
        guard buffer.frameLength > 0 else { return }
        guard buffer.format.channelCount > 0 else { markLost(); return }
        let count = Int(buffer.frameLength)
        let stride = buffer.stride
        let stereo = buffer.format.channelCount == 2
        func mono<T>(_ channels: UnsafePointer<UnsafeMutablePointer<T>>, scale: Float,
                     convert: (T) -> Float) -> [Float] {
            let left = channels[0]
            var samples = (0..<count).map { convert(left[$0 * stride]) * scale }
            guard stereo else { return samples }
            let right = buffer.format.isInterleaved ? left.advanced(by: 1) : channels[1]
            var sumPower: Float = 0, leftPower: Float = 0, rightPower: Float = 0
            for i in samples.indices {
                let l = samples[i], r = convert(right[i * stride]) * scale
                samples[i] = (l + r) * 0.5
                sumPower += samples[i] * samples[i]
                leftPower += l * l
                rightPower += r * r
            }
            // Out-of-phase stereo can erase speech in the mono decoder.
            // Only fall back when the downmix loses more than 12 dB.
            if sumPower * 16 < max(leftPower, rightPower) {
                let source = leftPower >= rightPower ? left : right
                for i in samples.indices { samples[i] = convert(source[i * stride]) * scale }
            }
            return samples
        }
        let samples: [Float]
        if let channels = buffer.floatChannelData {
            samples = mono(channels, scale: 1) { $0 }
        } else if let channels = buffer.int16ChannelData {
            samples = mono(channels, scale: 1 / 32768, convert: Float.init)
        } else if let channels = buffer.int32ChannelData {
            samples = mono(channels, scale: 1 / 2147483648, convert: Float.init)
        } else {
            markLost()
            return
        }
        #if os(macOS)
        let audible = samples.contains { abs($0) >= 0.001 }
        let signalTime = lock.withLock {
            lastInput = .now
            if audible { lastSignal = lastInput }
            return lastSignal
        }
        #else
        let signalTime: ContinuousClock.Instant? = nil
        #endif
        if case .dropped = pipe.continuation.yield(Block(samples: samples, rate: buffer.format.sampleRate, signalTime: signalTime)) {
            markLost()
        }
    }

    func run(url: URL, system: Bool = false, update: @Sendable (String) async -> Void) async -> LiveResult {
        await runTimed(url: url, system: system) { line, _, _ in if !line.isEmpty { await update(line) } }
    }

    func runTimed(url: URL, system: Bool, update: @Sendable (String, ContinuousClock.Instant?, [LiveSegment]) async -> Void) async -> LiveResult {
        var result = LiveResult()
        var decoder: PreviewDecoder?
        var time = 0.0
        var origin = 0.0
        func commit(_ decoder: PreviewDecoder, _ text: String) {
            let phrases = LiveSegment.phrases(decoder.words, system: system,
                                              offset: origin + decoder.skipped, limit: time)
            if phrases.isEmpty && !text.isEmpty {
                result.segments.append(LiveSegment(system: system, start: min(time, origin + decoder.skipped),
                                                   end: time, text: text))
            } else {
                result.segments += phrases
            }
            origin = time
        }
        do {
            for await block in pipe.stream {
                if decoder?.rate != block.rate {
                    if let previous = decoder {
                        commit(previous, try previous.finish())
                        decoder = nil
                    }
                    decoder = try PreviewDecoder(url: url, rate: block.rate)
                }
                time += Double(block.samples.count) / block.rate
                let line = try decoder?.consume(block.samples)
                if let decoder, let final = decoder.completed {
                    commit(decoder, final)
                    decoder.resetSegment()
                    await update(line ?? "", block.signalTime, result.segments)
                } else if let line, let decoder {
                    // Replace the unstable tail, never append successive hypotheses.
                    let draft = LiveSegment(system: system, start: origin + decoder.skipped,
                                            end: time, text: decoder.previous)
                    await update(line, block.signalTime, result.segments + [draft])
                }
            }
            if let decoder { commit(decoder, try decoder.finish()) }
        } catch {
            if let decoder { commit(decoder, decoder.previous) }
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
    var words: [TinyRecognizer.Word] { stream?.words ?? [] }
    private(set) var skipped = 0.0

    func resetSegment() {
        stream = nil
        frames = 0
        skipped = 0
        previous = ""
        completed = nil
    }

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
                skipped += Double(pending.count - 8000) / 16000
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
            return text.isEmpty ? nil : String(text.suffix(180))
        }
        guard !text.isEmpty, previous != text else { return nil }
        previous = text
        return String(text.suffix(180))
    }
}

public enum LiveCaption: Sendable, Equatable {
    case unavailable, noInput, quiet, listening, failed
    case words(String)
}

@MainActor public final class LivePreview: ObservableObject {
    public static let shared = LivePreview()
    @Published public private(set) var text = ""
    @Published public private(set) var active = false
    private struct Channel {
        let feed: PreviewFeed
        let began = ContinuousClock.now
        var last: (String, ContinuousClock.Instant, ContinuousClock.Instant)?
        var failed = false
        var snapshot: [LiveSegment] = []
    }
    private var channels: [Bool:Channel] = [:]

    // Polled by the Mac panel's timeline, even when the recognizer has stopped emitting words.
    public func caption(system: Bool, now: ContinuousClock.Instant = .now) -> LiveCaption {
        guard let channel = channels[system] else { return .unavailable }
        if channel.failed { return .failed }
        let signal = channel.feed.signal(at:now)
        if signal == .noInput {
            return channel.began.duration(to:now) < .seconds(4) ? .listening : .noInput
        }
        if let (line, time, signalTime) = channel.last, time.duration(to:now) < .seconds(10) {
            if system, let (mic, timestamp, micSignal) = channels[false]?.last,
               timestamp.duration(to: now) < .seconds(10),
               Self.isEcho(line, at: signalTime, microphone: mic, at: micSignal) {
                return signal
            }
            return .words(line)
        }
        return signal
    }
    // A decoder may publish the same words again after a long silent tail.
    // Compare when speech arrived, independently of when each decoder finished.
    nonisolated static func isEcho(_ line: String, at signal: ContinuousClock.Instant,
                                   microphone: String, at micSignal: ContinuousClock.Instant) -> Bool {
        max(signal, micSignal) - min(signal, micSignal) <= .milliseconds(500)
            && sameCaption(line, microphone)
    }

    nonisolated static func sameCaption(_ lhs: String, _ rhs: String) -> Bool {
        let key = LiveSegment.normalized(lhs)
        let mic = LiveSegment.normalized(rhs)
        return key.count >= 3 && (key == mic || LiveSegment.shortenedCopy(key, of: mic)
            || (key.count >= 5 && mic.suffix(key.count).elementsEqual(key)))
    }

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

    func listen(_ feed: PreviewFeed, url: URL, system: Bool) {
        let token = generation
        channels[system] = Channel(feed:feed)
        sources.append((feed, Task.detached(priority: .userInitiated) { [weak self] in
            let result = await feed.runTimed(url: url, system: system) { [weak self] value, signalTime, snapshot in
                await self?.publish(value, snapshot: snapshot, signalTime: signalTime, system:system, token:token)
            }
            if result.incomplete { await self?.markFailure(system:system, token:token) }
            return result
        }))
    }

    private func publish(_ value:String, snapshot: [LiveSegment], signalTime: ContinuousClock.Instant?, system:Bool, token:UUID) {
        guard generation == token else { return }
        channels[system]?.snapshot = snapshot
        revision &+= 1
        guard !value.isEmpty else { return }
        let now = ContinuousClock.now
        channels[system]?.last = (value, now, signalTime ?? now)
        text = value
    }

    private func markFailure(system:Bool, token:UUID) {
        guard generation == token else { return }
        channels[system]?.failed = true
        objectWillChange.send()
    }

    private var revision = 0
    private var writer: Task<Void, Never>?

    /// At most one write in flight. The final export waits for it before replacing the draft.
    public func checkpoint(every interval: Duration = .seconds(2),
                           save: @escaping @Sendable ([LiveSegment]) async throws -> Void) {
        guard writer == nil, !channels.isEmpty else { return }
        writer = Task { [weak self] in
            var saved = -1
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self else { return }
                let next = self.revision
                guard next != saved else { continue }
                let snapshot = self.channels.values.flatMap(\.snapshot)
                guard !snapshot.isEmpty else { continue }
                do {
                    try await save(LiveSegment.merged(snapshot))
                    saved = next
                } catch {
                    // Retry the newest snapshot on the next tick, even during silence.
                }
            }
        }
    }

    public func stop() async -> LiveResult {
        let writing = writer
        writer = nil
        writing?.cancel()
        generation = UUID()
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        let pending = sources
        sources.removeAll()
        channels.removeAll()
        active = false
        text = ""
        for (feed, _) in pending { feed.finish() }
        var result = LiveResult()
        await writing?.value
        for (_, task) in pending {
            let output = await task.value
            result.segments += output.segments
            if output.incomplete { result.incomplete = true }
        }
        result.segments = LiveSegment.merged(result.segments)
        return result
    }
}
#endif
