import AVFoundation
import Speech
import XCTest

final class AudioCallbackTests: XCTestCase {
    /// Construct the callback on MainActor, exactly as beginRecording does,
    /// then invoke the AVAudioNodeTapBlock from a background audio queue.
    @MainActor
    func testTapCreatedOnMainActorRunsOnRealtimeQueue() async {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
        buffer.frameLength = 1
        await withCheckedContinuation { (completion: CheckedContinuation<Void, Never>) in
            let handler = MobileVoiceAudioTapHandler { received in
                XCTAssertEqual(received.frameLength, 1)
                XCTAssertFalse(Thread.isMainThread)
                completion.resume()
            }
            let callback: AVAudioNodeTapBlock = handler.handle
            DispatchQueue(label: "brain.fixture.realtime").async {
                callback(buffer, AVAudioTime(hostTime: 0))
            }
        }
    }

    @MainActor
    func testRecognitionCallbackCreatedOnMainActorRunsOnBackgroundQueue() async {
        let (events, continuation) = AsyncStream<MobileVoiceRecognitionEvent>.makeStream()
        let handler = MobileVoiceRecognitionResultHandler { event in
            XCTAssertFalse(Thread.isMainThread)
            continuation.yield(event)
            continuation.finish()
        }
        // This is the exact callback reference passed to Speech by the app.
        let callback: (SFSpeechRecognitionResult?, Error?) -> Void = handler.receive
        DispatchQueue(label: "brain.fixture.speech-result").async {
            callback(nil, NSError(domain: "brain.fixture", code: 1))
        }
        var count = 0
        for await event in events {
            XCTAssertNil(event.transcript)
            XCTAssertFalse(event.isFinal)
            XCTAssertTrue(event.hasError)
            count += 1
        }
        XCTAssertEqual(count, 1)
    }
}
