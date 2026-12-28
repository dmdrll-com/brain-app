#if os(macOS) || os(iOS)
import Foundation
import CryptoKit
import CTranscribe
import SwiftUI

public enum SpeechModel: String, Sendable, CaseIterable, Identifiable {
    case tiny, bundled, ultra, custom
    public var id: String { rawValue }
    public static let key = "Brain.SpeechModel.v1"
    public static let ultraFile = "parakeet-ultra-Q8_0.gguf"
    public static let digest = "007a59761e9258779f189df396b50d12b83bb5b79e66df4b955c230d2f2a0a59"
    public static var ultraURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Brain/Models/" + ultraFile)
    }
    public static var selected: Self {
        if let value = UserDefaults.standard.string(forKey: key), let model = Self(rawValue: value) { return model }
        return CustomWhisperModel().displayName == nil ? .tiny : .custom
    }
    public static var available: [Self] {
        allCases.filter { model in
            switch model {
            case .tiny, .bundled: true
            case .ultra: FileManager.default.isReadableFile(atPath: ultraURL.path)
            case .custom: CustomWhisperModel().displayName != nil
            }
        }
    }
    public var title: String {
        switch self {
        case .tiny: "Telegram TinyASR"
        case .bundled:
            #if os(iOS)
            "Whisper Small"
            #else
            "Whisper Large v3"
            #endif
        case .custom: "Custom Whisper"
        case .ultra: "Parakeet Ultra"
        }
    }
    public func url() throws -> URL {
        let file: URL?
        switch self {
        case .bundled:
            #if os(iOS)
            file = Bundle.main.url(forResource: "ggml-small-q8_0", withExtension: "bin")
            #else
            file = Bundle.main.url(forResource: "ggml-large-v3-q5_0", withExtension: "bin")
            #endif
        case .tiny: file = Bundle.main.url(forResource: "en-ru-uk", withExtension: "tzf")
        case .custom: file = try CustomWhisperModel().selectedURL()
        case .ultra: file = Self.ultraURL
        }
        guard let file, FileManager.default.isReadableFile(atPath: file.path) else { throw SpeechFailure.missing }
        return file
    }
    public static func verify(_ url: URL) throws {
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        var hash = SHA256()
        while let bytes = try stream.read(upToCount: 1 << 20), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else { throw SpeechFailure.invalid }
    }

    @concurrent static func download() async throws {
        let source = URL(string: "https://huggingface.co/handy-computer/parakeet-ultra-gguf/resolve/39eeb55181f0d354fd934f06e92fd8d5037fed8e/" + ultraFile)!
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (temporary, response) = try await session.download(from: source)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SpeechFailure.invalid }
        try verify(temporary)
        try Task.checkCancellation()
        var folder = ultraURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        try FileManager.default.moveItem(at: temporary, to: ultraURL)
    }
}

public enum SpeechFailure: LocalizedError {
    case missing, invalid, recognition
    public var errorDescription: String? {
        switch self {
        case .missing: "Model unavailable. Choose a model in Settings."
        case .invalid: "Could not verify the download. Please retry."
        case .recognition: "Parakeet could not process this audio. Try the built-in Whisper model."
        }
    }
}

/// Owned by one transcription job. Never share a session across concurrent tasks.
public final class UltraSession {
    // Cut long 16 kHz inputs near a low-energy pause in the last five seconds.
    public static func cut(_ samples: UnsafeBufferPointer<Float>) -> Int {
        guard samples.count >= 480_000 else { return samples.count }
        var best = 480_000
        var minimum = Float.greatestFiniteMagnitude
        for start in stride(from: 400_000, through: 478_400, by: 800) {
            var sum: Float = 0
            for i in start..<(start + 1600) { sum += samples[i] * samples[i] }
            if sum <= minimum { best = start + 800; minimum = sum }
        }
        return best
    }

    public static func ranges(_ samples: [Float]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        while start < samples.count {
            let end = min(samples.count, start + 480_000)
            let count = end == samples.count ? end - start : samples[start..<end].withUnsafeBufferPointer { cut($0) }
            ranges.append(start..<(start + count))
            start += count
        }
        return ranges
    }
    private let session: OpaquePointer
    public init(url: URL) throws {
        var handle: OpaquePointer?
        guard transcribe_open(url.path, nil, nil, &handle) == TRANSCRIBE_OK, let handle else { throw SpeechFailure.recognition }
        session = handle
    }
    deinit { transcribe_close(session) }
    public func run(_ samples: UnsafeBufferPointer<Float>) throws -> String {
        try Task.checkCancellation()
        guard !samples.isEmpty, transcribe_run(session, samples.baseAddress, Int32(samples.count), nil) == TRANSCRIBE_OK,
              let text = transcribe_full_text(session) else { throw SpeechFailure.recognition }
        return String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor
private final class ModelDownload: ObservableObject {
    static let shared = ModelDownload()
    @Published var task: Task<Void, Never>?
    @Published var message: String?
    @Published var installed = SpeechModel.available.contains(.ultra)

    func start() {
        guard task == nil, !installed else { return }
        task = Task {
            defer { task = nil }
            do {
                try await SpeechModel.download()
                installed = true
                message = "Download complete. Select Parakeet Ultra above to use it."
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }
}

public struct SpeechCatalog: View {
    @AppStorage(SpeechModel.key) private var choice = SpeechModel.selected.rawValue
    @ObservedObject private var downloads = ModelDownload.shared
    @State private var privacy = false
    @State private var notices = false
    private static let licenses = #"""

LICENSE
MIT License

Copyright (c) 2026 The transcribe.cpp authors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

LICENSE.ggml
MIT License

Copyright (c) 2023-2026 The ggml authors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

LICENSE.miniz
Copyright 2013-2014 RAD Game Tools and Valve Software
Copyright 2010-2014 Rich Geldreich and Tenacious Software LLC

All Rights Reserved.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.

LICENSE.silero_vad
MIT License

Copyright (c) 2020-present Silero Team

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
"""#
    let busy: Bool
    let custom: String?
    public init(busy: Bool, custom: String?) { self.busy = busy; self.custom = custom }
    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Link("TinyASR · GPL v3+ · Source code", destination: URL(string: "https://github.com/dmdrll-com/brain")!)
            ForEach(SpeechModel.available) { model in
                Button {
                    choice = model.rawValue
                    downloads.message = nil
                } label: {
                    Label(model == .custom ? (custom ?? model.title) : model.title,
                          systemImage: choice == model.rawValue ? "checkmark.circle.fill" : "circle")
                }.buttonStyle(.borderless).disabled(busy)
            }
            Text("TinyASR recognizes Russian, English and Ukrainian locally. Choose Whisper for other languages. Parakeet auto-detects 25 languages, including English and Russian.")
                .font(.caption).foregroundStyle(.secondary)
            if downloads.installed {
                Button("Remove Parakeet Ultra", role: .destructive) {
                    do {
                        try FileManager.default.removeItem(at: SpeechModel.ultraURL)
                        if choice == SpeechModel.ultra.rawValue { choice = SpeechModel.bundled.rawValue }
                        downloads.installed = false
                        downloads.message = nil
                    } catch { downloads.message = error.localizedDescription }
                }.buttonStyle(.borderless).disabled(busy)
            } else if let task = downloads.task {
                ProgressView("Downloading and verifying Parakeet Ultra…")
                Button("Cancel download") { task.cancel() }.buttonStyle(.borderless)
            } else {
                Button("Download Parakeet Ultra (706 MB)") {
                    downloads.message = nil
                    downloads.start()
                }.buttonStyle(.borderless).disabled(busy)
            }
            if let message = downloads.message { Text(message).font(.caption) }
            Text("Parakeet Ultra by [Moondream](https://huggingface.co/moondream/parakeet-ultra), based on NVIDIA Parakeet v3. [GGUF conversion by Handy](https://huggingface.co/handy-computer/parakeet-ultra-gguf) · [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)")
                .font(.caption2).foregroundStyle(.secondary)
            Button("Privacy Policy") { privacy = true }.buttonStyle(.borderless)
                .sheet(isPresented: $privacy) {
                    VStack(alignment: .leading, spacing: 16) {
                        Button("Done") { privacy = false }
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                Text("Privacy Policy").font(.title2.bold())
                                Text("Brain recognizes speech on your Mac, iPhone or iPad. Recordings and transcripts are stored locally. Standard recordings from Apple Watch transfer to the paired iPhone for transcription. In Text only mode, the watch processes speech locally without saving audio. A text draft stays on the watch until you discard it or send it to the paired iPhone. Opening a note on Apple Watch requests its text from your iPhone.")
                                Text("Audio is never sent to an AI service. Choosing a shared folder allows iCloud Drive or your selected provider to sync notes and folder settings. Audio is kept separately. Removing a note does not remove the recording.")
                                Text("The included model works offline. Downloading Parakeet requests model files from Hugging Face and its delivery providers. They receive the model requested and ordinary network information such as your IP address. No recording or transcript is included.")
                                Text("You can remove downloaded models here and revoke recording permission in system settings. Contact chrome@dmdrll.com with privacy questions.")
                                Link("Privacy and support", destination: URL(string: "https://brain.dmdrll.com/privacy")!)
                                Link("Hugging Face privacy policy", destination: URL(string: "https://huggingface.co/privacy")!)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.padding().frame(minWidth: 280, minHeight: 320)
                }
            Button("Open Source Licenses") { notices = true }.buttonStyle(.borderless)
                .sheet(isPresented: $notices) {
                    VStack {
                        Button("Done") { notices = false }
                        ScrollView { Text(verbatim: Self.licenses).font(.caption).textSelection(.enabled) }
                    }.padding().frame(minWidth: 280, minHeight: 300)
                }
        }

    }
}
#endif
