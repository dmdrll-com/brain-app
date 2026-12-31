# Brain — Call Transcription 0.2.0

Google Meet keeps its existing Chrome integration. Zoom Web, Teams Web and Telegram Web (A/K individual calls) need the matching macOS client and are off by default.

1. Connect the Chrome extension to Brain on Mac.
2. Open the extension and grant optional site access for the service. Reload any existing call tab.
3. In Brain → Settings → Automatic transcription, enable the corresponding **Web** switch. The native Zoom and Telegram switches are independent.
4. Join a call. Check that Brain starts, pauses on loss of call controls and finishes after leaving. Stop in Brain to suppress automatic restart for the current session.

The new adapters inspect top-level call controls every two seconds. Telegram also requires a visible elapsed timer. The extension sends a random session ID, service label and state with the existing profile, tab and time envelope. It sends no chat text, page title, invitation URL, participant list or media from these adapters. Brain captures audio locally, which may include other tabs or applications.

If controls disappear, capture pauses. After 12 seconds without controls while online the adapter reports a leave. Brief interruptions keep the same ID within one document. Tab closure uses Brain's stale-signal timeout. Reloads, long interruptions and collapsed controls can split a call. Embedded frames are unsupported. FaceTime stays native on Mac.

## Verification

Run `node --test tests/*.test.js` here, open `tests/web-controls.html` in Chrome and run `swift test` from macOS. These checks use synthetic controls and capture. Before distribution test the actual web clients with two test accounts, including remote audio, lobby, minimized panels, Stop, reconnect and leave. Check both permission revocation and simultaneous calls.
