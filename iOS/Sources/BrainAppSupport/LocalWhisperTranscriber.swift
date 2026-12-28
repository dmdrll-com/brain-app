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
        case .modelLoadFailed: "The bundled local Whisper model could not be loaded."
        case .transcriptionFailed: "The bundled local Whisper runtime could not transcribe this recording."
        case .malformedOutput: "Local audio processing returned unreadable output."
        case let .commandFailed(message): "Local helper command failed: \(message)"
        }
    }
}

public struct LocalWhisperTranscriber: TranscriptionProvider, Sendable {
    public let identifier: String
    public let configuration: WhisperConfiguration

    public init(configuration: WhisperConfiguration) {
        self.configuration = configuration
        identifier = "whisper.cpp-bundled:\(configuration.modelURL.lastPathComponent):\(configuration.language)"
    }

    public func transcribe(record: MeetingRecord, packageURL: URL) async throws -> [TranscriptSegment] {
        guard FileManager.default.fileExists(atPath: configuration.modelURL.path) else {
            throw LocalWhisperError.runtimeMissing(configuration.modelURL.lastPathComponent)
        }
        var contextParameters = whisper_context_default_params()
        contextParameters.flash_attn = true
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

            let status = configuration.language.withCString { language in
                params.language = language
                return samples.withUnsafeBufferPointer {
                    whisper_full(context, params, $0.baseAddress, Int32($0.count))
                }
            }
            guard status == 0 else { throw LocalWhisperError.transcriptionFailed }

            for index in 0 ..< whisper_full_n_segments(context) {
                let text = String(cString: whisper_full_get_segment_text(context, index))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let rawStart = Double(whisper_full_get_segment_t0(context, index)) / 100
                let rawEnd = Double(whisper_full_get_segment_t1(context, index)) / 100
                guard let activeRange = activity.activityRange(
                    from: rawStart,
                    to: max(rawStart + 0.01, rawEnd)
                ) else { continue }
                let startMS = Int((rawStart * 1_000).rounded())
                let endMS = Int((rawEnd * 1_000).rounded())
                result.append(TranscriptSegment(
                    id: deterministicID(
                        recordID: record.id,
                        channel: evidence.channel,
                        startMS: startMS,
                        endMS: endMS
                    ),
                    channel: evidence.channel,
                    startTime: activeRange.lowerBound,
                    endTime: activeRange.upperBound,
                    text: text,
                    confidence: nil,
                    isFinal: true
                ))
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
