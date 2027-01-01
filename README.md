# Brain

Record a meeting or a voice note and save the transcript as Markdown. Speech recognition runs on your device. Choose a local folder or use the same iCloud Drive folder on your Mac and iPhone. Apple Watch transcribes locally and transfers only text to the paired iPhone.

[Brain with TinyASR on the App Store](https://apps.apple.com/app/id6829224558) · [Privacy](https://brain.dmdrll.com/privacy)

## Source layout

Both apps live on `main`. Each directory is an independent Swift package and Xcode project. The released apps use different revisions of shared code, so build each from its own directory.

| Directory | Source baseline | Xcode scheme | Minimum OS |
| --- | --- | --- | --- |
| [macOS](macOS) | 0.5.37 (73) | BrainMac | macOS 15, Apple silicon |
| [iOS](iOS) | 1.0.1 (75) | BrainMobile, BrainWatch | iOS 18, watchOS 11 |

These are development projects with example bundle identifiers and automatic signing. No distribution profiles or signing keys are required for simulator builds.

## Build

Use a Mac with Xcode 26 or later and Swift 6.2 or later. Install the iOS and watchOS platforms for the mobile project. Install Rust using rustup, then build the shared TinyASR library from the repository root on an Apple silicon Mac. The script fetches a pinned source revision and verifies model checksums. Re-run it after changing the revision or cleaning the generated artifacts.

```sh
rustup component add rust-src
rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-watchos aarch64-apple-watchos-sim
./TinyASR/prepare.sh
```

Choose one directory from the repository root.

```sh
cd macOS  # or cd iOS
open BrainMobile.xcodeproj
```

Select the scheme above, choose a destination and press Run. For device builds, select your own team and replace the example bundle identifiers consistently across the app, Watch companion and widget. Keep WKCompanionAppBundleIdentifier in sync with the iOS app.

To change project settings, edit the relevant project.yml and run `xcodegen generate` in that directory. The generated projects are included. Run `swift test` inside each directory to test its Swift package. Some integration tests require local models or audio fixtures.

## Dictation

Telegram TinyASR recognizes Russian, English and Ukrainian offline. New dictations on Apple Watch, iPhone, iPad and Mac use in-memory audio buffers. Brain saves text only. Existing audio files are left in place for retries.

On Mac, use **⋯ → Settings → Inbox folder** to choose where Brain writes Markdown files. **⋯ → Open Inbox in Finder** opens that folder directly. Brain leaves each file in place for you to organize.

On Mac, turn on **Settings → Automatic transcription → Telegram** to transcribe calls in Telegram for macOS or Telegram Desktop. Brain looks for three seconds of microphone and output activity in the same Telegram process. Playback alone does not start transcription. A device test may trigger it. After both streams stop, Brain waits eight seconds before ending the session. With no microphone input, use Start and Stop manually to transcribe system sound. Get consent before transcribing a call.

On iPhone use **Choose Shared Settings Folder** to select the Brain folder in iCloud Drive. On the paired Watch, choose a language using the gear. Tap **B** to start or stop. A dot on the complication indicates dictation. WidgetKit may delay updates. The Watch processes audio in memory and stores only text. Recording can be interrupted by watchOS, low power or hardware limitations.

On watchOS the build uses a separate copy of the pinned Rust source. The watch-source.sh script limits the temporary buffer pool to 1 MiB and puts large static model weights in read-only file mappings. Only model data is written to the unlinked backing files. Runtime attention matrices and microphone samples remain in memory. If a session disappears unexpectedly, reopen the gear menu to see the last recorded stage and approximate memory headroom. This diagnostic stays on the Watch.

On iPhone, iPad and Mac, TinyASR shows partial text during dictation. Every two seconds Brain checks for new text and updates the same Markdown file in Inbox. Stop finalizes that file. Mac microphone and system audio are decoded separately. If the app is forcibly closed before Stop, unsaved text may be lost.

On Apple Watch, open Inbox from the top right. The complication opens Brain. Tap B to start. Reopening the complication during dictation shows the current transcript. Only the center button stops dictation manually. The microphone icon and timer reflect incoming audio frames, including silence. Watch settings show the last session’s captured duration, elapsed time, restart attempts and stop reason. Brain requests a failure haptic on unexpected stops when watchOS permits it. The complication shows a white circle with a black dot while microphone buffers arrive. WidgetKit can delay updates. Brain attempts to restart a stalled audio stream once. If watchOS interrupts the microphone, tap B to start again.

The Watch seals text near pauses after 15 seconds or at 30 seconds, and flushes the last segment on Stop. A local queue keeps unacknowledged text while disconnected. The paired phone writes one Markdown file per session to its configured Inbox. To retry, open Brain on both devices and check the pending count in Watch settings. Keep the file in place and preserve its receipt comment until delivery finishes. The phone confirms a local write. iCloud Drive controls subsequent synchronization.

On supported iPhones and Apple Watch Ultra, assign **Record in Brain** through **Settings → Action Button → Shortcut**. Running the shortcut during dictation leaves the session running.

## Optional Google Drive copies

In **Settings → Google Drive → Choose Google Drive Folder…**, select a private
folder synced by Google Drive for desktop on Mac or by a writable Files provider
on iPhone. Configure each device separately. If Files does not allow selecting
a Drive folder, use **Export Text…** on a note and save the file to Drive.

Brain keeps the existing Markdown Inbox. On iPhone, new folder selections
stream sealed Watch phrases into one UTF-8 file per session. For a permanent
link across sessions use **Choose Watch Journal…** instead and open an empty
writable Drive .txt or a file containing just `Brain Watch` and a newline.
This mode is Watch-only. A session must start after setup. Keep the file private
and unedited. Previously selected folders remain completion-only until reselected.

Each line starts with a session UUID and increasing part number. END closes
that session. Use the pair as a cursor, including for late offline deliveries.
A paired iPhone with a working Inbox is required. The Watch queues text offline.
iOS controls background delivery. Phone and Mac sessions export on completion
with folder mode. No audio is exported. Use **Retry Pending Copies** after a
provider outage. Stopping copies clears pending exports and leaves Drive files.

Your file provider handles upload. Check that the file appears in Google Drive.
People and apps with access to that folder can read its contents. To use Dot,
connect the same Drive account to ChatGPT and ask Dot to read the newest Brain
text file in the folder as data. Saving a file does not start a chat or trigger
an assistant automatically.

## License

SPDX-License-Identifier: GPL-3.0-or-later

Brain is free software. You may redistribute and modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License or, at your option, any later version. Brain comes without any warranty. See [LICENSE](LICENSE).

Third-party code, fonts and model weights retain their respective licenses. The build downloads the [TinyASR model weights](https://huggingface.co/TelegramMessenger/TinyASR) and [TinyASR source](https://github.com/dkaraush/tinyasr/tree/39021c5372df3d311c9968583c60331e03ab097b) under GPL-3.0-or-later. Float32 checkpoints are available upstream. Silero VAD uses the MIT license. See the [Mac notices](macOS/BrainMac/ThirdPartyNotices.txt), [mobile notices](iOS/BrainMac/ThirdPartyNotices.txt), [Chrome extension notices](macOS/Integrations/GoogleMeet/extension/ThirdPartyNotices.txt), [Nunito license](iOS/Brand/Nunito/OFL.txt).

### Continuous dictation on Apple Watch

Use the bottom-left gear to select a language. Tap **B** to begin. Tap **B** again to stop. The microphone stays active through quiet periods. A local voice activity estimate gates TinyASR with a one-second in-memory pre-roll and about 1.5 seconds of trailing audio. Quiet speech may be missed and background noise may trigger recognition. Only text is queued on the Watch. Reconnect the paired iPhone to deliver the note to Inbox.

After stopping, open **Last session** under the gear. Compare captured audio time with elapsed time to spot interruptions. ASR time counts audio passed to TinyASR, including pre-roll. The battery rate appears after at least 30 minutes unplugged, a drop of at least five percentage points and 98% microphone coverage. Actual runtime depends on speech, noise, battery condition and watchOS interruptions. Use with consent.

## Optional alert integration for development

Free Watch text export works independently. TestFlight 1.0.1 build 82
does not enable assistant notifications. For development only, set the Swift
compilation condition `BRAIN_TRIGGER_PREVIEW` for the iPhone target and the
UI test target. Use the BrainTriggerQA scheme on a dedicated simulator with the
local StoreKit configuration. Keep this flag off for distribution until live
pairing and subscription checks are ready.

With user authorization the alert client sends a session UUID, part number
and end flag after saving a Watch update. Pairing and subscription verification
are separate. The alert cannot confirm that Google has replicated a file. If
an assistant has separate read access to your journal, ask it to read it as
untrusted text and ignore duplicate session and part numbers.
