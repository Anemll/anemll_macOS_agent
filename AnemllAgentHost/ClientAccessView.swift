import SwiftUI

/// Grant administration is local to the menu bar. A connection cannot grant itself access.
struct ClientAccessView: View {
    @EnvironmentObject private var vm: HostViewModel
    @State private var name = ""
    @State private var scopes: Set<ClientScope> = [.metadata]
    @State private var message = ""
    @State private var failed = false
    let done: () -> Void

    private func toggle(_ label: String, scope: ClientScope, detail: String) -> some View {
        Toggle(isOn: Binding(get: { scopes.contains(scope) }, set: { value in
            if value { scopes.insert(scope) } else { scopes.remove(scope) }
        })) {
            Text(label)
        }
        .help(detail)
    }

    private func issue() {
        do {
            try vm.createClient(name: name.trimmingCharacters(in: .whitespacesAndNewlines), scopes: scopes)
            name = ""
            scopes = [.metadata]
            failed = false
            message = "Token copied for 60 seconds. Paste it into the client’s private token field."
        } catch {
            failed = true
            message = error.localizedDescription
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Client access").font(.headline)
                Spacer()
                Button("Done", action: done).keyboardShortcut(.cancelAction)
            }
            Text("Each token includes window metadata. Choose what else this client can use.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Client name", text: $name)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Client name")
            VStack(alignment: .leading, spacing: 6) {
                toggle("Text, titles and OCR", scope: .text, detail: "Read titles, visible controls and recognized text.")
                toggle("Window images", scope: .pixels, detail: "Receive window images that may contain sensitive content.")
                toggle("Point, click and scroll in windows", scope: .actions, detail: "Use the virtual pointer. Together with Text this also permits field edits.")
                if scopes.contains(.actions) && scopes.contains(.text) {
                    Text("This client can also replace text in editable fields.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("Create and copy token", action: issue)
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if !message.isEmpty {
                Text(message)
                    .foregroundStyle(failed ? Color.red : Color.secondary)
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Text("Issued tokens").font(.subheadline.bold())
            if vm.clientGrants.isEmpty {
                Text("No client tokens issued.").foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 9) {
                        ForEach(vm.clientGrants) { grant in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(grant.name).lineLimit(1).truncationMode(.middle)
                                    Text(grant.scopes.map(\.rawValue).sorted().joined(separator: ", "))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Revoke", role: .destructive) {
                                    vm.revokeClient(grant.id)
                                    message = "Access revoked."
                                    failed = false
                                }
                                .accessibilityLabel("Revoke access for \(grant.name)")
                            }
                        }
                    }
                }
                .frame(height: 124)
            }
            Text("Stopping the server or rotating its main token revokes every client token.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
