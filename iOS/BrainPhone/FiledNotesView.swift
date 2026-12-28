import BrainCore
import BrainMobileCore
import SwiftUI
import UIKit

struct FiledNotesView: View {
    @ObservedObject var inbox: InboxController
    let browse: (InboxDestination) async throws -> InboxSnapshot
    let read: (InboxItem, InboxDestination) async throws -> String?
    @State private var filed: [Filed] = []
    @State private var warnings: [String] = []
    @State private var loading = true

    @ObservedObject private var recording = MobileRecordingController.shared

    private struct Row: Identifiable {
        let id: String
        let date: Date
        let title: String
        let source: String
        let load: @MainActor () async throws -> String?
    }

    private var rows: [Row] {
        var files = [String: Row]()
        var ids = Set<UUID>()
        func add(_ item: InboxItem, folder: InboxDestination?) {
            let key = item.url.standardizedFileURL.path
            guard files[key] == nil, ["md", "markdown", "txt"].contains(item.url.pathExtension.lowercased()) else { return }
            if let id = item.brainID { ids.insert(id) }
            files[key] = Row(id: key, date: item.sortDate, title: item.name, source: folder?.name ?? "Inbox") {
                if let folder { return try await read(item, folder) }
                return try await inbox.readInboxNote(item)
            }
        }
        for item in inbox.items { add(item, folder: nil) }
        for entry in filed { add(entry.item, folder: entry.folder) }
        for record in recording.recordings where !record.exported && record.exportedToInbox != true && !ids.contains(record.id) {
            guard let text = record.transcript, !text.isEmpty else { continue }
            let id = record.id.uuidString
            files[id] = Row(id: id, date: record.startedAt, title: String(text.prefix(90)),
                            source: "On this iPhone · Not exported") { text }
        }
        return files.values.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            if $0.title != $1.title { return $0.title < $1.title }
            return $0.id < $1.id
        }
    }

    private struct Filed {
        let item: InboxItem
        let folder: InboxDestination
    }

    var body: some View {
        let notes = rows
        List {
            ForEach(notes) { row in
                NavigationLink {
                    FiledNoteReader(title: row.title) { try await row.load() }
                } label: {
                    VStack(alignment: .leading) {
                        Text(row.title).lineLimit(2)
                        Text(row.source).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if loading { ProgressView() }
            let issues = inbox.issues + warnings
            ForEach(issues.indices, id: \.self) { index in Text(issues[index]).foregroundStyle(.secondary) }
            if !loading && notes.isEmpty && issues.isEmpty {
                ContentUnavailableView("No notes yet", systemImage: "doc.text",
                    description: Text("Check the Inbox and shared folder in Settings."))
            }
        }
        .navigationTitle("Notes")
        .task(id: inbox.destinations.map(\.id)) {
            await refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                await inbox.refresh()
                if !Task.isCancelled { await refresh() }
            }
        }
        .refreshable { await inbox.refresh(); await refresh() }
    }

    private func refresh() async {
        loading = filed.isEmpty
        var found: [Filed] = []
        var errors: [String] = []
        for folder in inbox.destinations {
            do {
                let result = try await browse(folder)
                found += result.items.map { Filed(item: $0, folder: folder) }
                errors += result.issues
            } catch { errors.append(folder.name + " — " + error.localizedDescription) }
        }
        guard !Task.isCancelled else { return }
        filed = found
        warnings = errors
        loading = false
    }
}

private struct FiledNoteReader: View {
    let title: String
    let read: () async throws -> String?
    @State private var text: String?
    @State private var message: String?
    @State private var copied = false

    var body: some View {
        Group {
            if let text {
                ScrollView {
                    Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
            } else if let message {
                ContentUnavailableView {
                    Label(message, systemImage: "doc")
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let text {
                Button {
                    UIPasteboard.general.string = text
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy Text", systemImage: copied ? "checkmark" : "document.on.document")
                }
                ShareLink(item: text)
            }
        }
        .task {
            do {
                text = try await read()
                if text == nil { message = "This file is not a Markdown or text note." }
            } catch { message = error.localizedDescription }
        }
    }
}
