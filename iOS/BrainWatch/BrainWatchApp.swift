import BrainCore
import BrainMobileCore
import SwiftUI

@main
struct BrainWatchApp: App {
    @StateObject private var note = LiveNote.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            NavigationStack { LiveNoteView(note: note) }
                .onOpenURL { url in
                    if url.scheme == "brain", url.host == "capture" { note.openCapture() }
                }
                .task { note.activate() }
        }
        .onChange(of: phase) { _, phase in
            if phase == .active { note.flush() }
        }
    }
}

struct WatchNotes: View {
    @State private var inboxOnly = true
    @State private var entries: [NotePage.Entry] = []
    @State private var next: Int?
    @State private var issue: String?
    @State private var loading = true

    var body: some View {
        NavigationStack {
            List {
                Picker("Show", selection: $inboxOnly) {
                    Text("Inbox").tag(true)
                    Text("Notes").tag(false)
                }
                ForEach(entries) { entry in
                    NavigationLink(entry.title) {
                        WatchNoteReader(entry: entry, inboxOnly: inboxOnly)
                    }
                }
                if loading { ProgressView() }
                else if let next { Button("More") { Task { await load(next) } } }
                else if entries.isEmpty && issue == nil { Text("No notes yet") }
                if let issue { Text(issue) }
                Button("Refresh") { Task { await load(0) } }.disabled(loading)
            }
            .navigationTitle(inboxOnly ? "Inbox" : "Notes")
            .task(id: inboxOnly) { await load(0) }
        }
    }

    private func load(_ offset: Int) async {
        let mode = inboxOnly
        if offset == 0 { entries = []; next = nil }
        loading = true
        issue = nil
        do {
            let result = try await WatchPhoneBridge.fetch(NoteRequest(inboxOnly: mode, offset: offset))
            guard !Task.isCancelled, mode == inboxOnly else { return }
            let known = Set(entries.map(\.id))
            entries += result.entries.filter { !known.contains($0.id) }
            next = result.next
            issue = result.issue
        } catch {
            guard !Task.isCancelled, mode == inboxOnly else { return }
            issue = "Open Brain on the paired iPhone and try again."
        }
        loading = false
    }
}

private struct WatchNoteReader: View {
    let entry: NotePage.Entry
    let inboxOnly: Bool
    @State private var text = ""
    @State private var next: Int? = 0
    @State private var loading = false
    @State private var failed = false

    var body: some View {
        ScrollView {
            Text(verbatim: text)
            if loading { ProgressView() }
            else if next != nil {
                if failed { Text("Check access on iPhone.") }
                Button(failed ? "Retry" : "More") { Task { await load() } }
            }
        }
        .navigationTitle(entry.title)
        .task { if text.isEmpty { await load() } }
    }

    private func load() async {
        guard let next, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await WatchPhoneBridge.fetch(NoteRequest(inboxOnly: inboxOnly, id: entry.id, offset: next))
            text += result.text ?? ""
            self.next = result.next
            failed = false
        } catch { failed = true }
    }
}
