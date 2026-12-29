#if BRAIN_SYNC_LAB
import SwiftUI

// Standalone design fixture. It cannot initialize StoreKit, read files or contact any endpoint.
struct BrainSyncSettings: View {
    @State private var plan = "None"
    @State private var enabled = false
    @State private var inbox = true
    @State private var work = false
    @State private var history = false
    @State private var confirmDelete = false
    @State private var request: String?
    @State private var allowHistory = false
    @State private var shared = "Inbox"
    @State private var grants = [String:String]()
    @State private var events = [String]()
    private var selected: [String] { (inbox ? ["Inbox"] : []) + (work ? ["Work"] : []) }

    var body: some View {
        Form {
            Section("Subscription") {
                Text("Prototype · Synthetic notes only").font(.caption)
                Picker("Simulated plan", selection: $plan) {
                    ForEach(["None","Monthly","Yearly"], id: \.self) { Text($0) }
                }
                Button("Simulate Restore Purchases") { plan = "Monthly" }
                Text("Recording, transcription and Markdown export stay free.").font(.caption)
            }
            Section("Sync Status") {
                Toggle("Sync new notes to Brain", isOn: $enabled)
                    .disabled(plan == "None" || selected.isEmpty)
                Text(enabled ? "Lab · Local simulation" : "Off · Local only")
                Text("Only text and metadata. Brain can read synced text for search.").font(.caption)
            }
            Section("Selected Notes") {
                Toggle("Inbox", isOn: $inbox)
                Toggle("Work", isOn: $work)
            }
            Section("Import History") {
                Text(history ? "Two sample notes imported" : "Existing notes stay on this device.")
                Button("Import 2 sample notes") { history = true }
                    .disabled(!enabled || history)
            }
            Section("Connected AI Assistants") {
                ForEach(["Assistant A","Assistant B"], id: \.self) { name in
                    if let access = grants[name] {
                        Text(name + " · " + access)
                        Button("Revoke " + name, role: .destructive) {
                            grants[name] = nil
                            events.append("Revoked " + name)
                        }
                    } else {
                        Button("Review " + name) {
                            shared = selected.first ?? ""
                            allowHistory = false
                            request = name
                        }.disabled(!enabled)
                    }
                }
                if let name = request, enabled {
                    Picker("Collection", selection: $shared) {
                        ForEach(selected, id: \.self) { Text($0) }
                    }
                    Toggle("Include existing notes", isOn: $allowHistory)
                    Text("Allow this assistant to read note text. Copies it already received may remain after revocation.").font(.caption)
                    Button("Allow read access for " + name) {
                        grants[name] = shared + (allowHistory ? " · All" : " · New only")
                        events.append("Allowed " + name)
                        request = nil
                    }.disabled(!selected.contains(shared))
                    Button("Cancel") { request = nil }
                }
            }
            Section("Access History") {
                if events.isEmpty { Text("No activity") }
                ForEach(events.indices,id: \.self) { i in Text(events[i]) }
            }
            Section("Delete Cloud Data") {
                Button("Delete Cloud Data", role: .destructive) { confirmDelete = true }
                    .confirmationDialog("Delete the cloud copy and revoke all assistants? Local notes stay on the device.",
                                        isPresented: $confirmDelete, titleVisibility: .visible) {
                        Button("Delete cloud copy", role: .destructive) {
                            enabled = false
                            history = false
                            grants.removeAll()
                            events.removeAll()
                        }
                    }
            }
        }.formStyle(.grouped).navigationTitle("Brain Sync")
        .onChange(of: plan) { _, value in if value == "None" { enabled = false } }
        .onChange(of: enabled) { _, value in
            if !value { grants.removeAll(); request = nil }
        }
        .onChange(of: selected) { _, list in
            request = nil
            grants.removeAll()
            if list.isEmpty { enabled = false }
        }
    }
}
#endif
