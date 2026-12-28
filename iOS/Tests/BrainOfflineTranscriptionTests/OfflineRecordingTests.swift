import AVFoundation
import BrainOfflineTranscription
import Foundation
import Testing

@Test("offline recording transcription rejects missing model without remote fallback")
func missingRecordingModel() async {
    let worker = OfflineRecordingTranscriber()
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    await #expect(throws: OfflineRecordingError.missingModel) {
        _ = try await worker.transcribe(audio: missing, model: missing)
    }
}

@Test("completed chunk checkpoint resumes without running inference again")
func completedRecordingCheckpoint() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let audio = root.appendingPathComponent("fixture.caf")
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16)!
    buffer.frameLength = 16
    for index in 0..<16 { buffer.floatChannelData![0][index] = 0 }
    do { let file = try AVAudioFile(forWriting: audio, settings: format.settings); try file.write(from: buffer) }
    let model = root.appendingPathComponent("ggml-base-q5_1.bin")
    try Data().write(to: model) // never opened: the completed checkpoint avoids inference
    let checkpoint = root.appendingPathComponent("progress.json")
    let progress = Data(#"{"totalFrames":16,"nextFrame":16,"parts":["Fixture note"]}"#.utf8)
    try progress.write(to: checkpoint)
    let worker = OfflineRecordingTranscriber()
    let result = try await worker.transcribe(audio: audio, model: model, checkpoint: checkpoint)
    #expect(result == "Fixture note")
    #expect(try Data(contentsOf: checkpoint) == progress)

    // A different selected model must not reuse a legacy built-in checkpoint.
    let custom = root.appendingPathComponent("fixture-model.bin")
    try Data().write(to: custom)
    await #expect(throws: OfflineRecordingError.missingModel) {
        _ = try await worker.transcribe(audio: audio, model: custom, checkpoint: checkpoint)
    }
    let current = Data(#"{"modelID":"fixture-model.bin","totalFrames":16,"nextFrame":16,"parts":["Custom fixture"]}"#.utf8)
    try current.write(to: checkpoint)
    let resumed = try await worker.transcribe(audio: audio, model: custom, checkpoint: checkpoint)
    #expect(resumed == "Custom fixture")
}
