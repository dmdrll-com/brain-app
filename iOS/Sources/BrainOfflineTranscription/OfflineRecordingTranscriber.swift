@preconcurrency import AVFoundation
import Foundation
import BrainCore

public enum OfflineRecordingError: Error, Equatable, LocalizedError {
    case missingModel, invalidAudio, decoding, transcription
    public var errorDescription: String? {
        switch self {
        case .missingModel: "TinyASR could not load the model."
        case .invalidAudio: "This recording has an unsupported audio format."
        case .decoding: "Unable to read the recording."
        case .transcription: "TinyASR could not transcribe this recording."
        }
    }
}

/// One serial CPU worker. Thirty-second PCM windows bound memory for long meetings.
/// No microphone callback or user content crosses an actor boundary.
public actor OfflineRecordingTranscriber {

    public init() {}
    private struct Progress: Codable {
        let modelID: String?
        let totalFrames: Int64
        let nextFrame: Int64
        let parts: [String]
    }

    public func transcribe(audio: URL, model: URL, checkpoint: URL? = nil) throws -> String {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: model.path) else { throw OfflineRecordingError.missingModel }
        let file = try AVAudioFile(forReading: audio)
        let format = file.processingFormat
        guard format.sampleRate == 16_000, format.channelCount == 1 else { throw OfflineRecordingError.invalidAudio }
        var parts: [String] = []
        if let checkpoint, let data = try? Data(contentsOf: checkpoint),
           let saved = try? JSONDecoder().decode(Progress.self, from: data),
           saved.modelID == model.lastPathComponent,
           saved.totalFrames == file.length, saved.nextFrame >= 0, saved.nextFrame <= file.length {
            file.framePosition = saved.nextFrame
            parts = saved.parts
        }
        if file.framePosition == file.length { return parts.joined(separator: " ") }
        guard let tiny = try? TinyRecognizer(url: model) else { throw OfflineRecordingError.missingModel }
        func persistProgress() throws {
            guard let checkpoint else { return }
            try JSONEncoder().encode(Progress(modelID: model.lastPathComponent, totalFrames: file.length, nextFrame: file.framePosition, parts: parts))
                .write(to: checkpoint, options: .atomic)
        }
        while file.framePosition < file.length {
            try Task.checkCancellation()
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480_000) else { throw OfflineRecordingError.decoding }
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(480_000, file.length - file.framePosition)))
            guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { throw OfflineRecordingError.decoding }
            let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
            let frames = SpeechWindows.cut(samples)
            if frames < samples.count { file.framePosition -= Int64(samples.count - frames) }
            let clip = UnsafeBufferPointer(rebasing: samples.prefix(frames))
            if clip.contains(where: { abs($0) > 0.001 }) {
                let text = try tiny.recognize(clip).map(\.text).joined(separator: " ")
                if !text.isEmpty { parts.append(text) }
            }
            try persistProgress()
        }
        return parts.joined(separator: " ")
    }
}
