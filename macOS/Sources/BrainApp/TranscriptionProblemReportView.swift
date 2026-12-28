import AppKit
import BrainAppSupport
import BrainCore
import SwiftUI
import UniformTypeIdentifiers

struct TranscriptionProblemReportView: View {
    let source: TranscriptionProblemReportSource
    let retry: ((TranscriptionLanguage) -> Void)?
    let close: () -> Void
    @State private var problem = TranscriptionProblem.wrongWords
    @State private var comment = ""
    @State private var includeAudio = false
    @State private var isWorking = false
    @State private var preparedZIP: URL?
    @State private var errorMessage: String?
    @State private var savedName: String?
    @State private var savedURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Report a Problem").font(.title2.weight(.semibold))
            Text(source.title).foregroundStyle(.secondary).lineLimit(2)
            Picker("Problem", selection: $problem) {
                ForEach(TranscriptionProblem.allCases) { Text($0.rawValue).tag($0) }
            }.disabled(isWorking)
            TextField("What went wrong? (optional)", text: $comment, axis: .vertical).lineLimit(3...5).disabled(isWorking)
            VStack(alignment: .leading, spacing: 8) {
                Text("ZIP contents").font(.headline)
                Text("transcript.md — recognized text and timestamps\ndiagnostics.json — app version, model, language and audio availability")
                    .font(.callout).foregroundStyle(.secondary)
                Toggle("Include Audio", isOn: $includeAudio).disabled(source.availableAudioCount == 0)
                Text("\(source.availableAudioCount) audio tracks available. Review the files before sharing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(isWorking)
            if let errorMessage { Text(errorMessage).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            if let savedName, let savedURL {
                HStack {
                    Text("Saved \(savedName)").font(.callout).foregroundStyle(.secondary)
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([savedURL]) }
                }
            }
            HStack {
                if let retry {
                    Menu("Re-transcribe…") {
                        ForEach(TranscriptionLanguage.allCases, id: \.self) { language in
                            Button(language.displayName) { retry(language) }
                        }
                    }.disabled(isWorking || source.availableAudioCount == 0)
                }
                Spacer()
                if let preparedZIP { ShareLink(item: preparedZIP) { Text("Share ZIP…") }.disabled(isWorking) }
                Button("Done", action: close).disabled(isWorking)
                Button("Save ZIP…", action: save).buttonStyle(.borderedProminent).disabled(isWorking)
                if isWorking { ProgressView().controlSize(.small) }
            }
        }
        .padding(24).frame(width: 620)
        .onChange(of: problem) { invalidatePreparedReport() }
        .onChange(of: comment) { invalidatePreparedReport() }
        .onChange(of: includeAudio) { invalidatePreparedReport() }
    }

    private func invalidatePreparedReport() {
        preparedZIP = nil
        savedName = nil
        savedURL = nil
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Brain-transcription-report.zip"
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let target = panel.url else { return }
        isWorking = true
        errorMessage = nil
        let selectedProblem = problem
        let selectedComment = comment
        let audio = includeAudio
        Task {
            let scoped = target.startAccessingSecurityScopedResource()
            defer { if scoped { target.stopAccessingSecurityScopedResource() }; isWorking = false }
            do {
                let zip = try await Task.detached(priority: .userInitiated) {
                    try source.create(problem: selectedProblem, comment: selectedComment, includeAudio: audio)
                }.value
                var error: NSError?
                var result: Result<Void, Error> = .failure(CocoaError(.fileWriteUnknown))
                NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &error) { output in
                    result = Result { try Data(contentsOf: zip, options: .mappedIfSafe).write(to: output, options: .atomic) }
                }
                if let error { throw error }
                try result.get()
                preparedZIP = zip
                savedName = target.lastPathComponent
                savedURL = target
            } catch { errorMessage = error.localizedDescription }
        }
    }
}
