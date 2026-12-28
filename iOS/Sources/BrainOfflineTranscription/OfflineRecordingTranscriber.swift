@preconcurrency import AVFoundation
import Foundation
import BrainCore
import whisper

public enum OfflineRecordingError: Error, Equatable, LocalizedError {
    case missingModel, invalidAudio, decoding, transcription
    public var errorDescription: String? {
        switch self {
        case .missingModel: "Whisper could not load the model. Choose a compatible GGML .bin file or the built-in model."
        case .invalidAudio: "This recording has an unsupported audio format."
        case .decoding: "Unable to read the recording."
        case .transcription: "Whisper could not transcribe this recording."
        }
    }
}

/// One serial CPU worker. Thirty-second PCM windows bound memory for long meetings.
/// No microphone callback or user content crosses an actor boundary.
public actor OfflineRecordingTranscriber {

    public static func validateModel(_ url: URL) throws {
        var params = whisper_context_default_params()
        params.use_gpu = false
        guard let context = whisper_init_from_file_with_params_no_state(url.path, params) else {
            throw OfflineRecordingError.missingModel
        }
        whisper_free(context)
    }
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
           (saved.modelID ?? "ggml-base-q5_1.bin") == model.lastPathComponent,
           saved.totalFrames == file.length, saved.nextFrame >= 0, saved.nextFrame <= file.length {
            file.framePosition = saved.nextFrame
            parts = saved.parts
        }
        if file.framePosition == file.length { return parts.joined(separator: " ") }
        var configuration = whisper_context_default_params()
        configuration.use_gpu = false
        let tiny = model.pathExtension == "tzf" ? try TinyRecognizer(url: model) : nil
        let ultra = model.pathExtension == "gguf" ? try UltraSession(url: model) : nil
        let whisper = ultra == nil && tiny == nil ? whisper_init_from_file_with_params(model.path, configuration) : nil
        guard tiny != nil || ultra != nil || whisper != nil else { throw OfflineRecordingError.missingModel }
        defer { if let whisper { whisper_free(whisper) } }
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
            if tiny != nil || ultra != nil {
                let frames = UltraSession.cut(samples)
                if frames < samples.count { file.framePosition -= Int64(samples.count - frames) }
                let clip = UnsafeBufferPointer(rebasing: samples.prefix(frames))
                if clip.contains(where: { abs($0) > 0.001 }) {
                    let text: String
                    if let tiny { text = try tiny.recognize(clip).map(\.text).joined(separator: " ") }
                    else if let ultra { text = try ultra.run(clip) }
                    else { throw OfflineRecordingError.missingModel }
                    if !text.isEmpty { parts.append(text) }
                }
                try persistProgress()
                continue
            }
            guard let context = whisper else { throw OfflineRecordingError.missingModel }
            let energy = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
            if energy < 0.000001 { try persistProgress(); continue }
            var parameters = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
            parameters.print_realtime = false; parameters.print_progress = false
            parameters.print_timestamps = false; parameters.print_special = false
            parameters.translate = false; parameters.no_context = true
            parameters.n_threads = Int32(max(1, min(2, ProcessInfo.processInfo.processorCount - 1)))
            let result = "auto".withCString { language in
                parameters.language = language
                return whisper_full(context, parameters, samples.baseAddress, Int32(samples.count))
            }
            guard result == 0 else { throw OfflineRecordingError.transcription }
            for index in 0..<whisper_full_n_segments(context) {
                let text = String(cString: whisper_full_get_segment_text(context, index)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { parts.append(text) }
            }
            try persistProgress()
        }
        return parts.joined(separator: " ")
    }
}
