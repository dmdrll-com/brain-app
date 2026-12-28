@preconcurrency import AVFoundation
import BrainCore
import CryptoKit
import Foundation

public struct LocalSpeechConfiguration: Sendable {
    public let modelURL: URL
    public let language: String

    public init(modelURL: URL, language: String = "auto") {
        self.modelURL = modelURL
        self.language = language
    }
}

public enum LocalSpeechError: Error, Equatable, Sendable, LocalizedError {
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
        case .modelLoadFailed: "The selected local TinyASR model could not be loaded."
        case .transcriptionFailed: "The bundled local TinyASR runtime could not transcribe this recording."
        case .malformedOutput: "Local audio processing returned unreadable output."
        case let .commandFailed(message): "Local helper command failed: \(message)"
        }
    }
}

public struct LocalTinyTranscriber: TranscriptionProvider, Sendable {

    public let identifier: String
    public let configuration: LocalSpeechConfiguration

    public init(configuration: LocalSpeechConfiguration) {
        self.configuration = configuration
        identifier = "Telegram TinyASR"
    }

    @concurrent public func transcribe(record: MeetingRecord, packageURL: URL) async throws -> [TranscriptSegment] {
        guard FileManager.default.fileExists(atPath: configuration.modelURL.path) else {
            throw LocalSpeechError.runtimeMissing(configuration.modelURL.lastPathComponent)
        }
    guard !record.audioEvidence.isEmpty else { throw LocalSpeechError.inputMissing("audio") }
    let engine = try TinyRecognizer(url: configuration.modelURL)
    var result: [TranscriptSegment] = []
    for evidence in record.audioEvidence.sorted(by: evidenceOrder) {
        let samples = try await Self.decodeMono16kFloatAudio(packageURL.appendingPathComponent(evidence.relativePath))
        for range in SpeechWindows.ranges(samples) {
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

    private static func decodeMono16kFloatAudio(_ url: URL) async throws -> [Float] {
        let inputFile = try AVAudioFile(forReading: url)
        let inputFormat = inputFile.processingFormat
        guard let inputBuffer = AVAudioPCMBuffer(
            pcmFormat: inputFormat,
            frameCapacity: AVAudioFrameCount(inputFile.length)
        ) else { throw LocalSpeechError.audioDecodeFailed("input buffer allocation failed") }
        try inputFile.read(into: inputBuffer)

        guard let outputFormat = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw LocalSpeechError.audioDecodeFailed("unsupported local audio format")
        }
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let outputCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 1
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputCapacity) else {
            throw LocalSpeechError.audioDecodeFailed("output buffer allocation failed")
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
            throw LocalSpeechError.audioDecodeFailed(conversionError?.localizedDescription ?? "empty decoded audio")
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
