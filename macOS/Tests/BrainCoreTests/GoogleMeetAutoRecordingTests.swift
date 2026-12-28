import Foundation
import Testing
@testable import BrainCore

@Test("Meet identity accepts only HTTPS meeting-code paths on the exact host")
func meetURLBoundary() {
    for value in ["https://meet.google.com/abc-defg-hij", "https://meet.google.com/abc-defg-hij/?authuser=1", "https://meet.google.com/meet/abc-defg-hij", "https://meet.google.com/meet/abc-defg-hij/?authuser=1"] {
        #expect(GoogleMeetContext(url: URL(string: value)!)?.meetingCode == "abc-defg-hij")
    }
    for value in [
        "http://meet.google.com/abc-defg-hij", "https://meet.google.com.evil.example/abc-defg-hij",
        "https://example.com/abc-defg-hij", "https://meet.google.com/", "https://meet.google.com/new",
        "https://meet.google.com/lookup/team", "https://meet.google.com/abc-defg-hij/extra",
        "https://user@meet.google.com/abc-defg-hij", "https://meet.google.com:443/abc-defg-hij", "https://meet.google.com/meet/abc-defg-hij/extra", "https://meet.google.com/meet/new", "https://meet.google.com/meet/%61bc-defg-hij"
    ] {
        #expect(GoogleMeetContext(url: URL(string: value)!) == nil)
    }
}

@Test("automatic capture requires opt-in, readiness, visible controls and fresh joined evidence")
func meetStartGates() throws {
    let context = try #require(GoogleMeetContext(url: URL(string: "https://meet.google.com/abc-defg-hij")!))
    let now = Date(timeIntervalSince1970: 100)
    for (optedIn, ready, visible, joined, age) in [
        (false, true, true, true, 0.0), (true, false, true, true, 0),
        (true, true, false, true, 0), (true, true, true, false, 0),
        (true, true, true, true, 11), (true, true, true, true, -1)
    ] {
        var policy = GoogleMeetAutoRecordingPolicy()
        let observation = GoogleMeetObservation(context: context, observedAt: now.addingTimeInterval(-age), isJoined: joined)
        #expect(policy.requestStart(observation: observation, at: now, optedIn: optedIn,
                                    captureReady: ready, visibleControlsAvailable: visible) == nil)
    }
}

@Test("polling, missing evidence and opt-out do not restart a handled call")
func meetStartIsOncePerSession() throws {
    let context = try #require(GoogleMeetContext(url: URL(string: "https://meet.google.com/abc-defg-hij")!))
    let now = Date(timeIntervalSince1970: 100)
    let observation = GoogleMeetObservation(context: context, observedAt: now, isJoined: true)
    var policy = GoogleMeetAutoRecordingPolicy()
    #expect(policy.requestStart(observation: observation, at: now, optedIn: true,
                                captureReady: true, visibleControlsAvailable: true) == context)
    #expect(policy.requestStart(observation: nil, at: now, optedIn: false,
                                captureReady: true, visibleControlsAvailable: true) == nil)
    #expect(policy.requestStart(observation: observation, at: now, optedIn: true,
                                captureReady: true, visibleControlsAvailable: true) == nil)
}
