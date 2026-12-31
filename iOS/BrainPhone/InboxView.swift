import BrainCore
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct InboxView: View {
    let items: [InboxItem]
    let issues: [String]
    let refresh: () async -> Void
    let preview: (InboxItem) async throws -> String?
    let fullText: (InboxItem) async throws -> String?
    let nativePreviewAccess: () throws -> InboxPreviewAccess

    var body: some View {
        List {
            ForEach(items, id: \.url) { item in
                NavigationLink {
                    InboxItemView(item: item, preview: preview, fullText: fullText,
                                  nativePreviewAccess: nativePreviewAccess)
                } label: {
                    Label(item.name, systemImage: "doc")
                }
            }
            if items.isEmpty && issues.isEmpty {
                ContentUnavailableView("Inbox is empty", systemImage: "tray")
            }
            ForEach(issues, id: \.self) { issue in
                Text(issue).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Inbox")
        .refreshable { await refresh() }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                await refresh()
            }
        }
    }
}

private struct InboxItemView: View {
    let item: InboxItem
    let preview: (InboxItem) async throws -> String?
    let fullText: (InboxItem) async throws -> String?
    let nativePreviewAccess: () throws -> InboxPreviewAccess

    @State private var isLoading = true
    @State private var text: String?
    @State private var nativePreview: URL?
    @State private var nativeAccess: InboxPreviewAccess?
    @State private var issue: String?

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
            } else if let text {
                ScrollView {
                    Text(text).frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding()
                }
            } else {
                ContentUnavailableView {
                    Label(item.name, systemImage: "doc")
                } actions: {
                    Button("Open Preview") {
                        openNativePreview()
                    }
                }
            }
        }
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .quickLookPreview($nativePreview)
        .onChange(of: nativePreview) { _, url in
            if url == nil { nativeAccess = nil }
        }
        .alert("Inbox", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("OK") { issue = nil }
        } message: {
            Text(issue ?? "")
        }
        .toolbar {
            if text != nil {
                ExportTranscriptButton(name: item.url.deletingPathExtension().lastPathComponent) {
                    try await fullText(item)
                }
                Button("Open Full File") { openNativePreview() }
            }
        }
        .task(id: item.url) {
            defer { isLoading = false }
            do { text = try await preview(item) }
            catch { issue = error.localizedDescription }
        }
    }
    private func openNativePreview() {
        do {
            nativeAccess = try nativePreviewAccess()
            nativePreview = item.url
        } catch {
            issue = error.localizedDescription
        }
    }

}
