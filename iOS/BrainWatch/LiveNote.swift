@preconcurrency import AVFoundation
import BrainCore
import SwiftUI
import WatchConnectivity

// Audio stays in bounded memory. The audio callback never runs the decoder.
private final class LiveInput: @unchecked Sendable {
    let blocks = AsyncThrowingStream<[Float], Error>.makeStream(bufferingPolicy: .bufferingOldest(16))
    func accept(_ buffer: AVAudioPCMBuffer, _: AVAudioTime) {
        guard let samples = buffer.floatChannelData?[0] else {
            blocks.continuation.finish(throwing: TinyError.decode)
            return
        }
        if case .dropped = blocks.continuation.yield(Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))) {
            blocks.continuation.finish(throwing: TinyError.decode)
        }
    }

    @concurrent func recognize(rate: Double, language: String, update: @MainActor @Sendable (String) -> Void) async throws -> String {
        guard let url = Bundle.main.url(forResource: "en-ru-uk", withExtension: "tzf"),
              let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let target = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let converter = AVAudioConverter(from: source, to: target) else { throw TinyError.missing }
        let model = try TinyRecognizer(url: url, threads: 1)
        let stream = try TinyRecognizer.Stream(owner: model, language: language)
        var previous = ""
        for try await block in blocks.stream {
            guard !block.isEmpty else { continue }
            let count = AVAudioFrameCount(block.count)
            let capacity = AVAudioFrameCount(ceil(Double(count) * 16000 / rate)) + 256
            guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: count),
                  let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { throw TinyError.decode }
            input.frameLength = count
            input.floatChannelData![0].update(from: block, count: block.count)
            var error: NSError?
            let supply = Supply(input)
            let status = converter.convert(to: output, error: &error, withInputFrom: supply.next)
            guard status != .error else { throw TinyError.decode }
            if output.frameLength == 0 { continue }
            let text = try stream.push(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
            if previous != text { await update(text); previous = text }
        }
        return try stream.finish()
    }

    // AVAudioConverter consumes the buffer synchronously and may ask for more.
    private final class Supply: @unchecked Sendable {
        var buffer: AVAudioPCMBuffer?
        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        func next(_: AVAudioPacketCount, _ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            guard let buffer else { status.pointee = .noDataNow; return nil }
            self.buffer = nil
            status.pointee = .haveData
            return buffer
        }
    }
}

@MainActor final class LiveNote: ObservableObject {
    @Published var text = UserDefaults.standard.string(forKey: "watch.draft.text") ?? "" {
        didSet { UserDefaults.standard.set(text, forKey: "watch.draft.text") }
    }
    @Published var message = ""
    @Published var active = false
    @Published var finishing = false
    @Published var sending = false
    private var engine: AVAudioEngine?
    private var input: LiveInput?
    private var recording: MobileRecordingController { .shared }

    func start(_ language: String) async {
        guard !active, !finishing, text.isEmpty, !recording.isRecording, !recording.isStarting else { return }
        active = true
        recording.liveBusy = true
        message = "Starting…"
        defer {
            stop()
            recording.liveBusy = false
            finishing = false
        }
        let audio = AVAudioSession.sharedInstance()
        let granted = await withCheckedContinuation { c in
            audio.requestRecordPermission { c.resume(returning: $0) }
        }
        guard granted, active else { message = granted ? "" : "Microphone access needed"; return }
        do {
            try audio.setCategory(.record, mode: .default)
            try audio.setActive(true)
            defer { try? audio.setActive(false) }
            let engine = AVAudioEngine()
            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw TinyError.decode }
            let input = LiveInput()
            self.input = input
            self.engine = engine
            node.installTap(onBus: 0, bufferSize: 2048, format: nil, block: input.accept)
            try engine.start()
            message = "Listening…"
            UserDefaults.standard.set(UUID().uuidString, forKey: "watch.draft.id")
            UserDefaults.standard.set(Date(), forKey: "watch.draft.date")
            let result = try await input.recognize(rate: format.sampleRate, language: language) { [weak self] in self?.text = $0 }
            if !result.isEmpty { text = result }
            message = text.isEmpty ? "No speech detected" : "Saved on watch"
        } catch { message = "Stopped. " + error.localizedDescription }
    }

    func stop() {
        guard active else { return }
        active = false
        finishing = true
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        input?.blocks.continuation.finish()
        input = nil
    }

    func send() {
        let defaults = UserDefaults.standard
        guard !active, !finishing, !sending, !text.isEmpty, WCSession.default.isReachable,
              let id = UUID(uuidString: defaults.string(forKey: "watch.draft.id") ?? ""),
              let created = defaults.object(forKey: "watch.draft.date") as? Date,
              let data = try? JSONEncoder().encode(WatchTextNote(id: id, created: created, text: text)) else {
            message = "Open Brain on iPhone and retry"; return
        }
        sending = true
        WCSession.default.sendMessageData(data) { reply in
            Task { @MainActor in
                self.sending = false
                if reply == Data([1]) { self.text = ""; self.message = "Saved to Inbox" }
                else { self.message = "Check iPhone Inbox and retry" }
            }
        } errorHandler: { _ in
            Task { @MainActor in self.sending = false; self.message = "Could not send. Retry." }
        }
    }
}

struct LiveNoteView: View {
    @StateObject private var note = LiveNote()
    @AppStorage("watch.live.language") private var language = "ru"
    @State private var confirm = false
    @Environment(\.scenePhase) private var phase
    var body: some View {
        ScrollView {
            VStack {
                if note.active {
                    Button("Stop", role: .destructive) { note.stop() }
                } else if note.finishing { ProgressView() }
                else if note.text.isEmpty {
                    Picker("Language", selection: $language) {
                        Text("Русский").tag("ru")
                        Text("English").tag("en")
                        Text("Українська").tag("uk")
                    }.pickerStyle(.navigationLink)
                    Button("Start") { Task { await note.start(language) } }
                    Text("TinyASR on Watch. Only text is saved.").font(.footnote)
                } else {
                    Button("Send to Inbox") { note.send() }.disabled(note.sending)
                    Button("Discard", role: .destructive) { confirm = true }.disabled(note.sending)
                }
                Text(note.message).font(.caption)
                Text(note.text).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.navigationTitle("Text only")
        .onDisappear { note.stop() }
        .onChange(of: phase) { _, value in if value == .background { note.stop() } }
        .confirmationDialog("Discard text?", isPresented: $confirm) {
            Button("Discard", role: .destructive) { note.text = ""; note.message = "" }
        }
    }
}
