@preconcurrency import AVFoundation
import BrainCore
import CryptoKit
import Foundation
import whisper

public struct WhisperConfiguration: Sendable {
    public let modelURL: URL
    public let language: String

    public init(modelURL: URL, language: String = "auto") {
        self.modelURL = modelURL
        self.language = language
    }
}

public enum LocalWhisperError: Error, Equatable, Sendable, LocalizedError {
    case runtimeMissing(String)
    case inputMissing(String)
    case audioDecodeFailed(String)
    case modelLoadFailed
    case transcriptionFailed
    case malformedOutput
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .runtimeMissing(path): "Local transcription dependency is missing: \(path)"
        case let .inputMissing(path): "Recorded audio is missing: \(path)"
        case let .audioDecodeFailed(message): "Recorded audio could not be decoded locally: \(message)"
        case .modelLoadFailed: "The selected local Whisper model could not be loaded."
        case .transcriptionFailed: "The bundled local Whisper runtime could not transcribe this recording."
        case .malformedOutput: "Local audio processing returned unreadable output."
        case let .commandFailed(message): "Local helper command failed: \(message)"
        }
    }
}

public struct LocalWhisperTranscriber: TranscriptionProvider, Sendable {

    public static func validateModel(_ url: URL) throws {
        var params = whisper_context_default_params()
        params.use_gpu = false
        guard let context = whisper_init_from_file_with_params_no_state(url.path, params) else {
            throw CustomWhisperModel.Failure.incompatible
        }
        whisper_free(context)
    }
    public let identifier: String
    public let configuration: WhisperConfiguration

    public init(configuration: WhisperConfiguration) {
        self.configuration = configuration
        identifier = configuration.modelURL.pathExtension == "tzf" ? "Telegram TinyASR" : configuration.modelURL.pathExtension == "gguf" ? "parakeet-ultra" : "whisper.cpp-\(configuration.modelURL.lastPathComponent.hasPrefix("ggml-") ? "bundled" : "custom"):\(configuration.modelURL.lastPathComponent):\(configuration.language)"
    }

    @concurrent public func transcribe(record: MeetingRecord, packageURL: URL) async throws -> [TranscriptSegment] {
        if configuration.modelURL.pathExtension == "tzf" {
            guard !record.audioEvidence.isEmpty else { throw LocalWhisperError.inputMissing("audio") }
            let engine = try TinyRecognizer(url: configuration.modelURL)
            var result: [TranscriptSegment] = []
            for evidence in record.audioEvidence.sorted(by: evidenceOrder) {
                let samples = try await Self.decodeMono16kFloatAudio(packageURL.appendingPathComponent(evidence.relativePath))
                for range in UltraSession.ranges(samples) {
                    try Task.checkCancellation()
                    let words = try samples[range].withUnsafeBufferPointer { try engine.recognize($0, language: configuration.language) }
                    guard let first = words.first, let last = words.last else { continue }
                    let offset = evidence.startTime + Double(range.lowerBound) / 16000
                    let start = offset + first.start
                    let end = offset + last.end
                    result.append(TranscriptSegment(id: deterministicID(recordID: record.id, channel: evidence.channel,
                        startMS: Int(start * 1000), endMS: Int(end * 1000)), channel: evidence.channel,
                        startTime: start, endTime: end, text: words.map(\.text).joined(separator: " "), confidence: nil, isFinal: true))
                }
            }
            guard !result.isEmpty else { throw TinyError.decode }
            return result.sorted { $0.startTime < $1.startTime }
        }
        if configuration.modelURL.pathExtension == "gguf" {
            guard !record.audioEvidence.isEmpty else { throw LocalWhisperError.inputMissing("audio") }
            let engine = try UltraSession(url: configuration.modelURL)
            var segments = [TranscriptSegment]()
            for evidence in record.audioEvidence.sorted(by: evidenceOrder) {
                let samples = try await Self.decodeMono16kFloatAudio(packageURL.appendingPathComponent(evidence.relativePath))
                let activity = AudioActivityTimeline(samples: samples, sampleRate: 16_000)
                for range in UltraSession.ranges(samples) {
                    let start = Double(range.lowerBound) / 16000
                    let end = Double(range.upperBound) / 16000
                    guard let active = activity.activityRange(from: start, to: end) else { continue }
                    let text = try samples[range].withUnsafeBufferPointer { try engine.run($0) }
                    if text.isEmpty { continue }
                    let begin = evidence.startTime + active.lowerBound
                    let finish = evidence.startTime + active.upperBound
                    segments.append(TranscriptSegment(id: deterministicID(recordID: record.id, channel: evidence.channel,
                        startMS: Int(begin * 1000), endMS: Int(finish * 1000)), channel: evidence.channel,
                        startTime: begin, endTime: finish, text: text, confidence: nil, isFinal: true))
                }
            }
            return segments.sorted { $0.startTime < $1.startTime }
        }
        do {
            return try await recognize(record, packageURL, gpu: true)
        } catch let failure as LocalWhisperError where failure == .modelLoadFailed || failure == .transcriptionFailed {
            try Task.checkCancellation()
            return try await recognize(record, packageURL, gpu: false)
        }
    }

    private func recognize(_ record: MeetingRecord, _ packageURL: URL, gpu: Bool) async throws -> [TranscriptSegment] {
        guard !record.audioEvidence.isEmpty else {
            throw LocalWhisperError.inputMissing("finalized audio from the interrupted recording")
        }
        guard FileManager.default.fileExists(atPath: configuration.modelURL.path) else {
            throw LocalWhisperError.runtimeMissing(configuration.modelURL.lastPathComponent)
        }
        var contextParameters = whisper_context_default_params()
        contextParameters.use_gpu = gpu
        contextParameters.flash_attn = gpu
        guard let context = whisper_init_from_file_with_params(configuration.modelURL.path, contextParameters) else {
            throw LocalWhisperError.modelLoadFailed
        }
        defer { whisper_free(context) }

        var result: [TranscriptSegment] = []
        for evidence in record.audioEvidence.sorted(by: evidenceOrder) {
            let inputURL = packageURL.appendingPathComponent(evidence.relativePath)
            guard FileManager.default.fileExists(atPath: inputURL.path) else {
                throw LocalWhisperError.inputMissing(evidence.relativePath)
            }

            let samples = try await Self.decodeMono16kFloatAudio(inputURL)
            let activity = AudioActivityTimeline(samples: samples, sampleRate: 16_000)
            var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
            params.print_realtime = false
            params.print_progress = false
            params.print_timestamps = false
            params.print_special = false
            params.translate = false
            params.n_threads = Int32(max(1, min(8, ProcessInfo.processInfo.processorCount - 2)))
            params.no_context = true
            params.single_segment = false

            for window in TranscriptionWindow.plan(sampleCount: samples.count) {
                try Task.checkCancellation()
                guard activity.hasActivity(from: window.inputStart, to: window.inputEnd) else { continue }
                let status = configuration.language.withCString { language in
                    params.language = language
                    return samples.withUnsafeBufferPointer { buffer in
                        whisper_full(context, params, buffer.baseAddress!.advanced(by: window.inputSamples.lowerBound),
                                     Int32(window.inputSamples.count))
                    }
                }
                guard status == 0 else { throw LocalWhisperError.transcriptionFailed }

                for index in 0 ..< whisper_full_n_segments(context) {
                    let text = String(cString: whisper_full_get_segment_text(context, index))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let rawStart = max(window.inputStart, window.inputStart + Double(whisper_full_get_segment_t0(context, index)) / 100)
                    let rawEnd = min(window.inputEnd, window.inputStart + Double(whisper_full_get_segment_t1(context, index)) / 100)
                    guard window.owns(start: rawStart, end: rawEnd) else { continue }
                    guard let activeRange = activity.activityRange(
                        from: rawStart,
                        to: max(rawStart + 0.01, rawEnd)
                    ) else { continue }
                    let startMS = Int(((evidence.startTime + rawStart) * 1_000).rounded())
                    let endMS = Int(((evidence.startTime + rawEnd) * 1_000).rounded())
                    result.append(TranscriptSegment(
                        id: deterministicID(
                            recordID: record.id,
                            channel: evidence.channel,
                            startMS: startMS,
                            endMS: endMS
                        ),
                        channel: evidence.channel,
                        startTime: evidence.startTime + activeRange.lowerBound,
                        endTime: evidence.startTime + activeRange.upperBound,
                        text: text,
                        confidence: nil,
                        isFinal: true
                    ))
                }
            }
        }

        return result.sorted {
            if $0.startTime == $1.startTime { return $0.channel.rawValue < $1.channel.rawValue }
            return $0.startTime < $1.startTime
        }
    }

    private static func decodeMono16kFloatAudio(_ url: URL) async throws -> [Float] {
        let inputFile = try AVAudioFile(forReading: url)
        let inputFormat = inputFile.processingFormat
        guard let inputBuffer = AVAudioPCMBuffer(
            pcmFormat: inputFormat,
            frameCapacity: AVAudioFrameCount(inputFile.length)
        ) else { throw LocalWhisperError.audioDecodeFailed("input buffer allocation failed") }
        try inputFile.read(into: inputBuffer)

        guard let outputFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw LocalWhisperError.audioDecodeFailed("unsupported local audio format")
        }
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 1
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputCapacity) else {
            throw LocalWhisperError.audioDecodeFailed("output buffer allocation failed")
        }

        let input = ConversionInput(buffer: inputBuffer)
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, inputStatus in
            if input.supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            input.supplied = true
            inputStatus.pointee = .haveData
            return input.buffer
        }
        guard status == .haveData || status == .endOfStream,
              let channel = outputBuffer.floatChannelData?.pointee,
              outputBuffer.frameLength > 0 else {
            throw LocalWhisperError.audioDecodeFailed(conversionError?.localizedDescription ?? "empty decoded audio")
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(outputBuffer.frameLength)))
    }

    private func evidenceOrder(_ lhs: AudioEvidence, _ rhs: AudioEvidence) -> Bool {
        lhs.channel.rawValue < rhs.channel.rawValue
    }

    private func deterministicID(recordID: MeetingID, channel: AudioChannel, startMS: Int, endMS: Int) -> UUID {
        let source = "\(recordID.description):\(channel.rawValue):\(startMS):\(endMS)"
        let hex = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        let uuid = "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20).prefix(12))"
        return UUID(uuidString: uuid)!
    }
}

private final class ConversionInput: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    var supplied = false

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }
}
