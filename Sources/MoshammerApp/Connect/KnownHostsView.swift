#if canImport(UIKit)
import SessionKit
import SwiftUI

/// The hosts whose keys were trusted on first use. Deleting an entry is the deliberate step
/// that lets a host present a new key (the next connection asks again).
struct KnownHostsView: View {
    let store: FileKnownHostsStore

    @State private var hosts: [KnownHost] = []
    @State private var failure: String?
    @State private var toDelete: KnownHost?

    var body: some View {
        List {
            if let failure {
                Section {
                    Text(failure)
                        .font(.footnote)
                        .foregroundStyle(Color.errorText)
                }
            }
            Section {
                ForEach(hosts) { host in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(host.host):\(String(host.port))")
                            .font(.headline)
                        ForEach(host.keys, id: \.self) { key in
                            Text(key.keyType)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(key.fingerprintSHA256)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        Text(
                            host.firstSeen.map { "First seen \($0.formatted(date: .abbreviated, time: .shortened))" }
                                ?? "First seen: not recorded"
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            toDelete = host
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            } footer: {
                if !hosts.isEmpty {
                    Text(
                        "Swipe left to delete an entry. Only do that when you know the server's key was replaced; the next connection then shows the new fingerprint to confirm."
                    )
                }
            }
        }
        .overlay {
            if hosts.isEmpty, failure == nil {
                ContentUnavailableView {
                    Label("No known hosts", systemImage: "checkmark.shield")
                } description: {
                    Text("A host is added when you trust its key on the first connection.")
                }
            }
        }
        .navigationTitle("Known hosts")
        .task { await reload() }
        .confirmationDialog(
            "Delete the stored key of \(toDelete?.id ?? "")?",
            isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
            titleVisibility: .visible, presenting: toDelete
        ) { host in
            Button("Delete host key", role: .destructive) {
                Task {
                    do {
                        try await store.removeAll(host: host.host, port: host.port)
                    } catch {
                        failure = "The known hosts file could not be changed."
                    }
                    await reload()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The next connection to this host will ask you to verify its fingerprint again.")
        }
    }

    private func reload() async {
        do {
            hosts = try await store.allHosts()
            failure = nil
        } catch {
            hosts = []
            failure = "The known hosts file could not be read. It was left unchanged."
        }
    }
}
#endif
