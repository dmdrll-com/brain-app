# Brain

Record a meeting or a voice note and save the transcript as Markdown. Speech recognition runs on your device. Choose a local folder or use the same iCloud Drive folder on your Mac and iPhone. Apple Watch transfers audio to the paired iPhone for transcription.

[App Store](https://apps.apple.com/app/id6829224558) · [Privacy](https://brain.dmdrll.com/privacy)

## Source layout

Both apps live on `main`. Each directory is an independent Swift package and Xcode project. The released apps use different revisions of shared code, so build each from its own directory.

| Directory | Source baseline | Xcode scheme | Minimum OS |
| --- | --- | --- | --- |
| [macOS](macOS) | 0.5.36 (63) | BrainMac | macOS 15, Apple silicon |
| [iOS](iOS) | 1.0 (62) | BrainMobile, BrainWatch | iOS 18, watchOS 11 |

These are development projects with example bundle identifiers and automatic signing. No distribution profiles or signing keys are required for simulator builds.

## Build

Use a Mac with Xcode 26 or later and Swift 6.2 or later. Install the iOS and watchOS platforms for the mobile project. Choose one directory from the repository root.

```sh
cd macOS  # or cd iOS
./scripts/prepare-whisper-assets.sh
open BrainMobile.xcodeproj
```

The script downloads and verifies Whisper Large v3 Q5_0 on Mac or Small Q8_0 on iOS. Xcode resolves the pinned binary frameworks. Select the scheme above, choose a destination and press Run. For device builds, select your own team and replace the example bundle identifiers consistently across the app, Watch companion and widget. Keep WKCompanionAppBundleIdentifier in sync with the iOS app.

To change project settings, edit the relevant project.yml and run `xcodegen generate` in that directory. The generated projects are included. Run `swift test` inside each directory to test its Swift package. Some integration tests require local models or audio fixtures.

## Speech models

Whisper works offline after installation. To try another engine, download Parakeet Ultra in Settings and select it. To compare results without overwriting a note, choose **Re-transcribe as Copy** on a recording whose original audio is still on the device.

## License

SPDX-License-Identifier: GPL-3.0-or-later

Brain is free software. You may redistribute and modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License or, at your option, any later version. Brain comes without any warranty. See [LICENSE](LICENSE).

Third-party code, fonts and model weights retain their respective licenses. The model weights are downloaded separately. See the [Mac notices](macOS/BrainMac/ThirdPartyNotices.txt), [mobile notices](iOS/BrainMac/ThirdPartyNotices.txt), [Chrome extension notices](macOS/Integrations/GoogleMeet/extension/ThirdPartyNotices.txt), [Nunito license](iOS/Brand/Nunito/OFL.txt), [transcribe.cpp license](Licenses/transcribe.cpp-MIT.txt) and [Parakeet Ultra model card](https://huggingface.co/handy-computer/parakeet-ultra-gguf).

Please use synthetic examples for bug reports. Keep personal recordings, meeting transcripts, signing material and private logs out of issues and pull requests.
