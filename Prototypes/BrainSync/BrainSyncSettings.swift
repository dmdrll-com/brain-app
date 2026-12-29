#if BRAIN_SYNC_LAB
import SwiftUI

@MainActor
final class BrainSyncPanel: ObservableObject {
    enum Action {
        case refresh, configure(Set<String>), sync, revoke(String), erase, importNotes(Set<String>)
        case resolve(String, SyncClient.Resolution)
    }
    @Published private(set) var status: SyncStatus?
    @Published private(set) var selected: Set<String> = []
    @Published private(set) var pending = 0
    @Published private(set) var conflicts = [String:Replica]()
    @Published private(set) var candidates = [PublishedMarkdown]()
    @Published private(set) var working = false
    @Published private(set) var deleted = false
    @Published private(set) var error: String?
    private let client: SyncClient
    private let history: [PublishedMarkdown]

    init(client: SyncClient, history: [PublishedMarkdown] = []) {
        self.client = client
        self.history = history
    }

    var enabled: Bool { status?.enabled == 1 && !selected.isEmpty }
    var entitled: Bool { (status?.until_ms ?? 0) > Int64(Date().timeIntervalSince1970 * 1000) }
    var grants: [SyncStatus.Grant] {
        status?.connections.filter { $0.revoked == 0 && ($0.expires ?? 0) > Int64(Date().timeIntervalSince1970 * 1000) } ?? []
    }

    func perform(_ action: Action) async {
        guard !working, !deleted else { return }
        working = true
        error = nil
        defer { working = false }
        do {
            switch action {
            case .refresh: break
            case .configure(let collections): try await client.configure(collections)
            case .sync: try await client.sync()
            case .revoke(let id): try await client.revoke(id)
            case .erase:
                try await client.eraseCloud()
                status = nil
                deleted = true
            case .importNotes(let ids):
                guard enabled, entitled else { throw SyncFailure.disabled }
                for item in candidates where ids.contains(item.id) {
                    try await client.published(item,history:true,importHistory:true)
                }
                try await client.sync()
            case .resolve(let id, let decision):
                try await client.resolve(id,using:decision)
                try await client.sync()
            }
            if !deleted { status = try await client.status() }
        } catch SyncFailure.rejected(403) {
            error = "Sync unavailable. Check your subscription and sync permissions."
        } catch SyncFailure.rejected(401) {
            status = nil
            error = "Sign in again to manage your cloud copy."
        } catch {
            self.error = "Could not confirm the change. Refresh to check. Local notes are safe."
        }
        selected = await client.selected
        pending = await client.queued
        conflicts = await client.conflicts
        let known = await client.knownIDs
        candidates = history.filter { selected.contains($0.collection) && !known.contains($0.id) }
    }
}

struct BrainSyncSettings: View {
    @ObservedObject var panel: BrainSyncPanel
    @State private var collections:Set<String> = ["inbox"]
    @State private var imports:Set<String> = []
    @State private var confirmDelete = false
    @State private var confirmDisable = false
    @State private var confirmImport = false
    @State private var replace: String?
    private func run(_ action: BrainSyncPanel.Action) {
        Task { await panel.perform(action) }
    }
    private func selection(_ item:String, _ set:Binding<Set<String>>) -> Binding<Bool> {
        Binding(get:{ set.wrappedValue.contains(item) }, set:{ enabled in
            if enabled { set.wrappedValue.insert(item) } else { set.wrappedValue.remove(item) }
        })
    }
    var body: some View {
        Form {
            Section("Subscription") {
                Text(panel.status?.product == "brain.sync.yearly" ? "Yearly" :
                    panel.status?.product == "brain.sync.monthly" ? "Monthly" : "No subscription")
                if let status = panel.status, let state = status.status {
                    Text(panel.entitled ? state.capitalized : "Expired").foregroundStyle(.secondary)
                }
                Text("Synthetic account · No purchases. Recording and Markdown export stay free.").font(.caption)
            }
            Section("Sync Status") {
                if panel.deleted { Label("Cloud copy deleted",systemImage:"checkmark.circle") }
                else {
                    Toggle("Brain Sync",isOn:Binding(get:{panel.enabled},set:{ on in
                        if on { run(.configure(collections)) } else { confirmDisable = true }
                    })).disabled(!panel.enabled && (!panel.entitled || collections.isEmpty))
                    Text("Only selected text and metadata are synced. Brain can read cloud text for search.").font(.caption)
                    LabeledContent("Queued, including paused",value:String(panel.pending))
                    Button("Sync Now") { run(.sync) }.disabled(!panel.enabled || !panel.entitled)
                    Button("Refresh Status") { run(.refresh) }
                }
                if let message = panel.error { Text(message).foregroundStyle(.orange) }
                if panel.working { ProgressView() }
            }
            if !panel.deleted {
                Section("Selected Notes") {
                    Toggle("Inbox",isOn:selection("inbox",$collections))
                    Toggle("Work",isOn:selection("work",$collections))
                    if panel.enabled && collections != panel.selected {
                        Button("Apply Selection") { run(.configure(collections)) }.disabled(collections.isEmpty)
                    }
                    Text("Deselecting pauses queued uploads. It does not remove existing cloud notes or revoke access.").font(.caption)
                }
                Section("Import History") {
                    Text("Existing notes stay local unless selected here.").font(.caption)
                    ForEach(panel.candidates,id:\.id) { item in
                        Toggle(String(item.text.prefix(48)),isOn:selection(item.id,$imports))
                    }
                    Button("Import Selected (\(imports.count))") { confirmImport = true }
                        .disabled(!panel.enabled || !panel.entitled || imports.isEmpty)
                }
                if !panel.conflicts.isEmpty {
                    Section("Conflicts") {
                        ForEach(panel.conflicts.keys.sorted(),id:\.self) { id in
                            if let remote = panel.conflicts[id] {
                                Text(remote.deleted ? "Deleted remotely" : String(remote.text.prefix(80)))
                                Button("Use Cloud Version") { replace = id }
                                if !remote.deleted && remote.part == nil {
                                    Button("Keep Local Version") { run(.resolve(id,.local)) }
                                }
                            }
                        }
                    }
                }
                Section("Connected AI Assistants") {
                    Text("Connect in your assistant and approve access separately. Revoking stops future reads.").font(.caption)
                    ForEach(panel.grants) { grant in
                        Text(grant.client)
                        Text(grant.collections + (grant.cutoff == nil ? " · Includes history" : " · New only")).font(.caption)
                        Button("Revoke Access",role:.destructive) { run(.revoke(grant.id)) }
                    }
                }
                Section("Access History") {
                    let events = panel.status?.history ?? []
                    if events.isEmpty { Text("No activity") }
                    ForEach(events.indices,id:\.self) { index in
                        let event = events[index]
                        let name = panel.status?.connections.first { $0.id == event.grant_id }?.client ?? "Assistant"
                        Text(name + " · " + event.tool)
                        Text(Date(timeIntervalSince1970:Double(event.at_ms)/1000),format:.dateTime).font(.caption)
                    }
                }
                Section("Delete Cloud Data") {
                    Button("Delete Cloud Data",role:.destructive) { confirmDelete = true }
                }
            }
        }
        .formStyle(.grouped).navigationTitle("Brain Sync")
        .disabled(panel.working)
        .task {
            await panel.perform(.refresh)
            if !panel.selected.isEmpty { collections = panel.selected }
        }
        .onChange(of:panel.candidates.map(\.id)) { _, ids in imports.formIntersection(ids) }
        .confirmationDialog("Delete cloud notes and revoke all assistants? Local notes will remain.",isPresented:$confirmDelete,titleVisibility:.visible) {
            Button("Delete Cloud Data",role:.destructive) { run(.erase) }
        }
        .confirmationDialog("Disable sync for this account and revoke all assistants?",isPresented:$confirmDisable,titleVisibility:.visible) {
            Button("Disable Sync",role:.destructive) { run(.configure([])) }
        }
        .confirmationDialog("Upload selected history to Brain?",isPresented:$confirmImport,titleVisibility:.visible) {
            Button("Import") { run(.importNotes(imports)) }
        }
        .confirmationDialog("Discard the pending local edit?",isPresented:Binding(get:{replace != nil},set:{ if !$0 { replace = nil } }),titleVisibility:.visible) {
            Button("Use Cloud Version",role:.destructive) { if let id = replace { run(.resolve(id,.remote)) } }
        }
    }
}
#endif
