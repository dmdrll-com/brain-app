import notify
@preconcurrency import AVFoundation
import BrainCore
import BrainMobileCore
import SwiftUI
import Combine
import WatchConnectivity
import Synchronization
import os
import WatchKit

// Audio stays in bounded memory. The audio callback never runs the decoder.
private final class LiveInput: @unchecked Sendable {
    let decoded = Atomic<UInt32>(0)
    let captured = Atomic<UInt32>(0)
    let buffers = Atomic<UInt32>(0)
    // Allow a bounded startup backlog while the model loads after activating the mic.
    let blocks = AsyncThrowingStream<([Float], Date), Error>.makeStream(bufferingPolicy: .bufferingOldest(96))
    func accept(_ buffer: AVAudioPCMBuffer, _: AVAudioTime) {
        guard buffer.frameLength > 0 else { return }
        guard buffer.format.channelCount > 0, let samples = buffer.floatChannelData?[0] else {
            blocks.continuation.finish(throwing: TinyError.decode)
            return
        }
        captured.wrappingAdd(buffer.frameLength, ordering: .relaxed)
        buffers.wrappingAdd(1, ordering: .relaxed)
        if case .dropped = blocks.continuation.yield((Array(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))), Date())) {
            blocks.continuation.finish(throwing: TinyError.decode)
        }
    }

    @concurrent static func loadModel() async throws -> sending TinyRecognizer {
        guard let url = Bundle.main.url(forResource: "en-ru-uk", withExtension: "tzf") else { throw TinyError.missing }
        return try TinyRecognizer(url: url, threads: 1)
    }

    @concurrent func recognize(model: sending TinyRecognizer, rate: Double, language: String,
                               update: @MainActor @Sendable (String, Bool, Date, Date) throws -> Void) async throws -> (String, Date?, Date?) {
        guard rate.isFinite, rate > 0,
              let source = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let target = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let converter = AVAudioConverter(from: source, to: target) else { throw TinyError.decode }
        var frames = 0
        var stream: TinyRecognizer.Stream?
        var gate = AllDayGate()
        var previous = ""
        var start: Date?
        var end: Date?
        for try await (block, time) in blocks.stream {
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
            let samples = UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))
            let block = gate.process(samples)
            guard !block.pcm.isEmpty else { continue }
            if stream == nil {
                stream = try TinyRecognizer.Stream(owner: model, language: language)
                start = time.addingTimeInterval(-Double(block.pcm.count) / 16000)
            }
            end = time
            guard let decoder = stream else { throw TinyError.decode }
            let text = try block.pcm.withUnsafeBufferPointer { try decoder.push($0) }
            decoded.wrappingAdd(UInt32(block.pcm.count), ordering: .relaxed)
            frames += block.pcm.count
            // Prefer a pause, but seal a continuous monologue periodically
            // so the phone can publish immutable phrases without waiting for Stop.
            let quiet = frames >= 6 * 16000 && samples.allSatisfy { abs($0) < 0.008 }
            if block.close || quiet || frames >= 12 * 16000 {
                let result = try decoder.finish()
                try await update(result.isEmpty ? (text.isEmpty ? previous : text) : result, true, start ?? time, time)
                stream = nil
                start = nil
                end = nil
                frames = 0
                previous = ""
            } else if !text.isEmpty && previous != text {
                try await update(text, false, start ?? time, time)
                previous = text
            }
        }
        return (try stream?.finish() ?? "", start, end)
    }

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
    static let shared = LiveNote()
    private let bridge = WatchPhoneBridge()
    private let queue = DictationQueue(root: URL.applicationSupportDirectory.appendingPathComponent("Dictation"))
    private var stats = WatchDeliveryStats()
    private var direct: WatchLiveUpload?
    private var verifying = Set<String>()

    func revokeDrive(at time: Double) {
        guard created.timeIntervalSince1970 <= time else { return }
        direct?.cancel()
        direct = nil
    }

    private func submit(_ part: DictationPart) {
        guard let direct else { flush(); return }
        verifying.insert(part.key)
        direct.submit(part, queue: queue) { [weak self] proof, reason in
            guard let self else { return }
            if self.id == part.id, self.active {
                self.stats.record(driveSeconds: proof.map { $0.verifiedAt.timeIntervalSince(part.phraseEnd ?? part.created) },
                                  accepted: proof?.alerted == true, part: part.index + 1, reason: reason,
                                  elapsed: Date().timeIntervalSince(part.phraseEnd ?? part.created))
            }
            self.verifying.remove(part.key)
            self.flush()
            if part.final && part.id == self.id { self.direct = nil }
        }
    }

    private var id = UUID()
    private var created = Date()
    private var index = 0
    private var current = ""
    private var phraseStart: Date?
    private var phraseEnd: Date?
    private let archive = SessionArchive()
    @Published private(set) var previous: [SessionReport] = []
    private let reportCheckpoint = "capture.session.checkpoint"
    private var delivery = DictationDelivery()
    private var inFlight: String?
    private var attempt = UUID()
    private var timeout: Task<Void, Never>?
    private var retrySeconds = 2
    private var retry: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var stoppedReason: String?

    @Published private(set) var meter = CaptureMeter()
    @Published private(set) var report = UserDefaults.standard.string(forKey: "capture.report") ?? ""
    private var sampleRate = 0.0
    private var restarts = 0
    private var began = ContinuousClock.now
    private var ended: Int?
    private var failed = false
    private var grantedSession = false
    private var initialCharge: Int?
    private var lastCharge: Int?
    private var nextBatteryRead = ContinuousClock.now
    private var wasMonitoring = false

    private func sampleBattery() {
        let device = WKInterfaceDevice.current()
        let charge = device.batteryLevel
        guard charge >= 0, charge <= 1, device.batteryState == .unplugged else {
            initialCharge = nil
            lastCharge = nil
            return
        }
        lastCharge = Int((charge * 100).rounded())
    }

    private func saveReport(_ reason: String) {
        let elapsed = ended ?? Int(began.duration(to: .now).components.seconds)
        report = "Audio \(meter.time) · Elapsed \(elapsed)s\nRestarts \(restarts)\n\(reason)"
        let seconds = (input?.decoded.load(ordering: .relaxed) ?? 0) / 16000
        report += "\nASR \(seconds)s"
        if ended != nil || ContinuousClock.now >= nextBatteryRead {
            sampleBattery()
            nextBatteryRead = .now + .seconds(60)
        }
        if let start = initialCharge, let end = lastCharge {
            report += "\nBattery \(start)% → \(end)%"
            if elapsed >= 1800, start - end >= 5, meter.seconds >= Double(elapsed) * 0.98 {
                let drain = Double(start - end) * 3600 / Double(elapsed)
                report += String(format: "\n~%.1f%% per hour", drain)
            }
        }
        if let delivery = stats.summary { report += "\n" + delivery }
        let item = SessionReport(id:id, started:created, elapsed:elapsed, audio:meter.seconds,
            decoded:Double(input?.decoded.load(ordering:.relaxed) ?? 0) / 16000, restarts:restarts,
            initialCharge:initialCharge, lastCharge:lastCharge, allDay:true, reason:reason, delivery:stats)
        UserDefaults.standard.set(report, forKey: "capture.report")
        if let bytes = try? JSONEncoder().encode(item) {
            UserDefaults.standard.set(bytes,forKey:reportCheckpoint)
        }
        if ended != nil { archiveCheckpoint() }
    }

    private func archiveCheckpoint() {
        guard let bytes = UserDefaults.standard.data(forKey:reportCheckpoint),
              let item = try? JSONDecoder().decode(SessionReport.self,from:bytes) else { return }
        do {
            try archive.save(item,pending:true)
            UserDefaults.standard.removeObject(forKey:reportCheckpoint)
            previous = archive.reports()
            bridge.sendReports()
        } catch { message = "Check watch storage" }
    }

    private func alertOnce() {
        guard !failed else { return }
        failed = true
        WKInterfaceDevice.current().play(.failure)
    }

    private func monitor(_ input: LiveInput, engine: AVAudioEngine, rate: Double) {
        sampleRate = rate
        heartbeat = Task { @MainActor in
            var state = MicrophoneMonitor()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard self.active, self.input === input else { return }
                self.meter.sample(frames: input.captured.load(ordering: .relaxed), rate: rate)
                if ContinuousClock.now >= self.nextReport {
                    self.saveReport("Last checkpoint")
                    self.nextReport = .now + .seconds(5)
                }
                switch state.check(buffers: input.buffers.load(ordering: .relaxed), running: engine.isRunning) {
                case .wait: break
                case .show, .renew:
                    // Renew the shared timestamp without replacing the action
                    // under a user's finger. A microphone restart still belongs
                    // to this session, so the Stop hint remains available.
                    BrainControlStatus.publish(Date().addingTimeInterval(-self.meter.seconds), refreshControl: false)
                    CaptureStatus.publish(true)
                case .recover:
                    self.restarts += 1
                    CaptureStatus.publish(false)
                    let format = engine.inputNode.outputFormat(forBus: 0)
                    guard format.sampleRate == rate, format.channelCount > 0 else {
                        self.interrupt()
                        return
                    }
                    do {
                        // A route reconfiguration may stop the engine without interrupting
                        // the audio session. Reuse the same tap, decoder and note ID.
                        if engine.isRunning { engine.stop() }
                        try engine.start()
                    } catch {
                        self.interrupt()
                        return
                    }
                case .stop:
                    self.interrupt()
                    return
                }
            }
        }
    }

    private var nextReport = ContinuousClock.now

    func interrupt(_ reason: String = "Microphone stopped") {
        guard active else { return }
        stoppedReason = reason + ". Tap B to restart."
        interrupted = stoppedReason ?? ""
        stop()
        alertOnce()
    }
    private var ready = false
    @Published private(set) var interrupted = ""
    private var nextSample = ContinuousClock.now
    private let checkpoint = "dictation.stage"

    // Keep only a local status marker. No transcript, sound, or identifiers.
    private func mark(_ stage: String) {
        let headroom = os_proc_available_memory() / 1_048_576
        let suffix = headroom > 0 ? " · \(headroom) MiB free" : ""
        UserDefaults.standard.set(stage + suffix, forKey: checkpoint)
        nextSample = .now + .seconds(3)
    }

    @Published private(set) var deliveryIssue: String?
    @Published var pending = 0
    @Published var text = ""
    @Published var message = ""
    @Published var active = false
    @Published var finishing = false
    private var engine: AVAudioEngine?
    private var input: LiveInput?
    func activate() {
        guard !ready else { return }
        do {
            if let stage = UserDefaults.standard.string(forKey: checkpoint) {
                interrupted = "Last interruption · " + stage
                UserDefaults.standard.removeObject(forKey: checkpoint)
            }
            archiveCheckpoint()
            previous = archive.reports()
            try queue.recover()
            BrainControlStatus.publish(nil)
            CaptureStatus.publish(false)
            ready = true
            bridge.activate()
            flush()
        } catch { message = "Could not restore draft. Check storage." }
    }

    func toggle() {
        if active { stop(); return }
        openCapture()
    }

    private var launch = CaptureLaunch()
    private var capturePhase: ScenePhase = .background
    private var actionObserver: Int32 = 0
    private var startScheduled = false
    var startInProgress: Bool { active || startScheduled || launch.hasRequest }
    var microphoneRunning: Bool { active && engine?.isRunning == true }

    private func receiveControlPress() {
        guard WatchTranscriptionAction.consume() else { return }
        handleActionButton()
    }

    func sceneChanged(_ phase: ScenePhase) {
        capturePhase = phase
        if phase == .active {
            activate()
            if actionObserver == 0 {
                notify_register_dispatch(WatchTranscriptionAction.notification, &actionObserver, .main) { [weak self] _ in
                    Task { @MainActor in self?.receiveControlPress() }
                }
            }
            receiveControlPress()
        }
        handleCaptureLaunch(request: false)
        if phase == .active { flush(); bridge.sendReports() }
    }

    @discardableResult
    func handleActionButton() -> CaptureLaunch.Action {
        let action = CaptureLaunch.watchPress(active: startInProgress, finishing: finishing)
        switch action {
        case .start: handleCaptureLaunch()
        case .stop:
            launch = CaptureLaunch()
            startScheduled = false
            stop()
        case .ignore: break
        }
        return action
    }

    func handleCaptureLaunch(request: Bool = true) {
        if launch.update(request: request, foreground: capturePhase == .active, busy: active || finishing,
                         activating: capturePhase == .inactive) {
            openCapture()
        }
    }

    func openCapture() {
        guard !active, !finishing else { return }
        activate()
        guard ready, !finishing else { return }
        guard !startScheduled else { return }
        startScheduled = true
        Task {
            guard startScheduled else { return }
            startScheduled = false
            await start(UserDefaults.standard.string(forKey: "watch.live.language") ?? "ru")
        }
    }

    private func persist(_ value: String, sealed: Bool, final: Bool = false) throws {
        guard !value.isEmpty || (final && index > 0) else { return }
        let part = DictationPart(id: id, created: created, index: index, text: value, final: final, phraseStart: phraseStart, phraseEnd: phraseEnd)
        current = value
        if !value.isEmpty { text = value }
        try queue.save(part, sealed: sealed)
        if sealed {
            current = ""
            phraseStart = nil
            phraseEnd = nil
            index += 1
            submit(part)
        }
    }

    func received(_ key: String) {
        do { try queue.acknowledge(key) }
        catch { message = "Check watch storage"; return }
        if key == inFlight { timeout?.cancel(); inFlight = nil }
        retrySeconds = 2
        flush()
    }

    private func enqueue(_ key: String, _ data: Data) {
        let session = WCSession.default
        guard session.activationState == .activated,
              !session.outstandingUserInfoTransfers.contains(where: { $0.userInfo["key"] as? String == key }) else { return }
        session.transferUserInfo(["dictation": data, "key": key])
    }

    private func scheduleRetry() {
        retry?.cancel()
        let delay = active && WCSession.default.isReachable ? min(3, retrySeconds) : retrySeconds
        retrySeconds = min(60, delay * 2)
        retry = Task {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            flush()
        }
    }

    private func fallback(_ key: String, file: URL, token: UUID) {
        guard inFlight == key, token == attempt else { return }
        timeout?.cancel()
        inFlight = nil
        // Only a direct request can mark the first outstanding part.
        if let original = try? Data(contentsOf: file) { enqueue(key, original) }
        delivery.deferTransport(for: key, seconds: active ? min(3, retrySeconds) : retrySeconds)
        if WCSession.default.isReachable && active { flush() }
        else { scheduleRetry() }
    }

    func retryDelivery() {
        retrySeconds = 2
        delivery.retryNow()
        flush()
    }

    func flush() {
        guard ready else { return }
        retry?.cancel()
        do {
            let all = try queue.pending()
            pending = all.count
            let files = all.filter { !verifying.contains($0.deletingPathExtension().lastPathComponent) }
            guard !files.isEmpty || all.isEmpty else { return }
            guard !files.isEmpty else {
                deliveryIssue = nil
                if !active && message == "Waiting for iPhone" { message = "Saved to Inbox" }
                return
            }
            let session = WCSession.default
            guard session.activationState == .activated else { scheduleRetry(); return }
            guard let first = delivery.next(in: files, prioritizing: id) else { scheduleRetry(); return }
            if inFlight != nil {
                if let latest = files.last(where: { $0.lastPathComponent.hasPrefix(id.uuidString + "-") }),
                   latest.deletingPathExtension().lastPathComponent != inFlight,
                   let data = try? Data(contentsOf: latest) {
                    enqueue(latest.deletingPathExtension().lastPathComponent, data)
                }
                return
            }
            if !session.isReachable {
                enqueue(first.deletingPathExtension().lastPathComponent, try Data(contentsOf: first))
                let current = files.filter { $0.lastPathComponent.hasPrefix(id.uuidString + "-") }
                for file in current.suffix(8) where file != first {
                    enqueue(file.deletingPathExtension().lastPathComponent, try Data(contentsOf: file))
                }
                for file in files.prefix(20) where file != first {
                    enqueue(file.deletingPathExtension().lastPathComponent, try Data(contentsOf: file))
                }
                scheduleRetry()
                return
            }
            let data = try queue.directPayload(for: first, pending: all)
            let key = first.deletingPathExtension().lastPathComponent
            inFlight = key
            let token = UUID()
            attempt = token
            timeout?.cancel()
            timeout = Task {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                fallback(key, file: first, token: token)
            }
            // WatchConnectivity delivers both callbacks off the main actor, possibly
            // during the next recording. Keep the callback entry points nonisolated.
            session.sendMessageData(data) { @Sendable reply in
                Task { @MainActor in
                    if reply == DictationReceipt.saved.data { self.received(key) }
                    else if self.inFlight == key && self.attempt == token {
                        self.timeout?.cancel()
                        self.inFlight = nil
                        let reason = (reply.count == 1 ? reply.first.flatMap(DictationReceipt.init(rawValue:)) : nil) ?? .saveFailed
                        self.delivery.deferRetry(for: key, receipt: reason)
                        self.deliveryIssue = reason.message
                        self.flush()
                    }
                }
            } errorHandler: { @Sendable _ in
                Task { @MainActor in
                    self.fallback(key, file: first, token: token)
                }
            }
        } catch { message = "Check watch storage" }
    }

    func start(_ language: String) async {
        guard !active, !finishing, ready else { return }
        stoppedReason = nil
        meter = CaptureMeter()
        restarts = 0
        failed = false
        ended = nil
        interrupted = ""
        active = true
        text = ""
        current = ""
        phraseStart = nil
        phraseEnd = nil
        direct = nil
        stats = WatchDeliveryStats()
        id = UUID()
        created = Date()
        index = 0
        message = "Starting…"
        defer {
            stop()
            finishing = false
            if let stoppedReason { message = stoppedReason }
            UserDefaults.standard.removeObject(forKey: checkpoint)
        }
        let audio = AVAudioSession.sharedInstance()
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted, active else { message = granted ? "" : "Microphone access needed"; return }
        do {
            let device = WKInterfaceDevice.current()
            wasMonitoring = device.isBatteryMonitoringEnabled
            device.isBatteryMonitoringEnabled = true
            sampleBattery()
            initialCharge = lastCharge
            nextBatteryRead = .now + .seconds(60)
            grantedSession = true
            began = .now
            nextReport = began + .seconds(5)
            saveReport("Starting microphone")
            mark("Starting microphone")
            try audio.setCategory(.record, mode: .default)
            try audio.setActive(true)
            defer { try? audio.setActive(false) }
            let engine = AVAudioEngine()
            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0 else { throw TinyError.decode }
            let input = LiveInput()
            self.input = input
            self.engine = engine
            node.installTap(onBus: 0, bufferSize: 2048, format: nil, block: input.accept)
            try engine.start()
            direct = WatchLiveUpload(session: id, started: created)
            // Refresh the next action immediately. The complication still waits
            // for real microphone frames before showing the recording dot.
            BrainControlStatus.publish(Date())
            monitor(input, engine: engine, rate: format.sampleRate)
            mark("Loading TinyASR")
            let model = try await LiveInput.loadModel()
            mark("Listening")
            message = "Listening…"
            let result = try await input.recognize(model: model, rate: format.sampleRate, language: language) { value, seal, start, end in
                self.phraseStart = start
                self.phraseEnd = end
                if ContinuousClock.now >= self.nextSample { self.mark("Recognizing") }
                try self.persist(value, sealed: seal)
            }
            phraseStart = result.1 ?? phraseStart
            phraseEnd = result.2 ?? phraseEnd
            try persist(result.0.isEmpty ? current : result.0, sealed: true, final: true)
            if index == 0 { direct = nil }
            message = index == 0 ? "" : "Waiting for iPhone"
        } catch {
            do { try persist(current, sealed: true, final: true) }
            catch { ready = false }
            if active {
                stoppedReason = engine == nil ? "Microphone unavailable" : "Dictation failed"
                stop()
                alertOnce()
            }
            message = "Stopped. " + error.localizedDescription
        }
    }

    func stop() {
        guard active else { return }
        active = false
        finishing = true
        heartbeat?.cancel()
        BrainControlStatus.publish(nil)
        CaptureStatus.publish(false)
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        if let input { meter.sample(frames: input.captured.load(ordering: .relaxed), rate: sampleRate) }
        if grantedSession {
            ended = Int(began.duration(to: .now).components.seconds)
            saveReport(stoppedReason ?? "Stopped manually")
            WKInterfaceDevice.current().isBatteryMonitoringEnabled = wasMonitoring
            grantedSession = false
        }
        engine = nil
        input?.blocks.continuation.finish()
        input = nil
    }

}

struct LiveNoteView: View {
    @ObservedObject var note: LiveNote
    @AppStorage("watch.live.language") private var language = "ru"
    @State private var inbox = false

    @State private var languages = false
    @State private var menu = false
    var body: some View {
        ZStack {
            Color.black
            Button { note.toggle() } label: {
                BrainRecordingMark(isRecording: note.active, maximumDiameter: 84)
            }
            .buttonStyle(.plain)
            .disabled(note.finishing)
            .accessibilityLabel(note.active ? Text("Stop") : Text("Start"))
            .accessibilityIdentifier("brain.watch.recording.toggle")
        }
        .ignoresSafeArea()
        .overlay(alignment: .top) {
            if note.active {
                HStack(spacing: 4) {
                    Image(systemName: note.meter.receiving ? "mic.fill" : "mic.slash")
                        .accessibilityLabel(note.meter.receiving ? "Receiving audio" : "Waiting for audio")
                    Text(note.meter.time).monospacedDigit()
                }.font(.caption2).offset(y: -11).allowsHitTesting(false)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { menu = true } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("Brain menu")
                .accessibilityIdentifier("brain.menu")
            }
        }
        .overlay(alignment: .bottom) {
            if note.active {
                Text(note.text.isEmpty ? note.message : String(note.text.suffix(38)))
                    .font(.caption2).lineLimit(2).multilineTextAlignment(.center)
                    .padding(.horizontal, 38).allowsHitTesting(false)
            }
        }
        .confirmationDialog("Brain", isPresented: $menu) {
            Button("Notes") { inbox = true }.accessibilityIdentifier("brain.notes")
            Button("Settings") { languages = true }.accessibilityIdentifier("brain.settings")
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $languages) {
            NavigationStack {
                List {
                    if note.pending > 0 {
                        LabeledContent("Text parts waiting for iPhone", value: note.pending.formatted())
                    }
                    Picker("Language", selection: $language) {
                        Text("Русский").tag("ru")
                        Text("English").tag("en")
                        Text("Українська").tag("uk")
                    }.pickerStyle(.navigationLink)
                    .disabled(note.active || note.finishing)
                    Text("TinyASR on Watch. Only text is saved.").font(.caption)
                    if !note.report.isEmpty {
                        Section("Last session") { Text(note.report).font(.caption2) }
                    }
                    if !note.previous.isEmpty {
                        NavigationLink("Session History") {
                            List(note.previous) { item in
                                NavigationLink {
                                    Text(item.summary).font(.caption2)
                                } label: {
                                    VStack(alignment:.leading) {
                                        Text(item.started,format:.dateTime.month().day().hour().minute().second())
                                        Text(SessionReport.duration(item.elapsed)).font(.caption2)
                                    }
                                }
                            }
                        }
                    }
                    if let issue = note.deliveryIssue { Text(issue) }
                    else if !note.message.isEmpty { Text(note.message) }
                    if !note.interrupted.isEmpty { Text(note.interrupted).font(.caption2) }
                    if note.pending > 0 { Button("Retry delivery") { note.retryDelivery() } }
                }
            }
        }
        .sheet(isPresented: $inbox) { WatchNotes() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)) { event in
                if let kind = event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                   kind == AVAudioSession.InterruptionType.began.rawValue { note.interrupt("Interrupted by watchOS") }
            }
    }
}
