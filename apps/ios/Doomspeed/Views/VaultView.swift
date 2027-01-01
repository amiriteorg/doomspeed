import DoomCore
import SwiftUI

/// The secrets that agents of a host use by name. Nobody can read one back, also not this phone.
struct VaultView: View {
    let host: Host
    @Environment(AppModel.self) private var app
    @State private var problem: String?

    var body: some View {
        let vault = app.connections.vaults[host.id] ?? Vault()
        List {
            if let problem { Text(problem).font(.footnote).foregroundStyle(Theme.bad).listRowBackground(Theme.sheet) }
            if vault.locked == true { LockedVault(host: host) } else {
                if !vault.secrets.isEmpty {
                    Section { ForEach(vault.secrets) { secret in
                        NavigationLink { SecretView(host: host, secret: secret) } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(secret.name).font(.system(.callout, design: .monospaced))
                                Text("Only for \(secret.hosts.formatted())").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    } }
                    .listRowBackground(Theme.sheet)
                }
                Section { NavigationLink("Add a secret") { SecretView(host: host) } } footer: {
                    Text("Agents use a secret by its name and never see it. \(host.name) asks you first, unless the thread has full access, and sends it only where it belongs.")
                }
                .listRowBackground(Theme.sheet)
            }
        }
        .page("Vault")
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do { try await app.connections.refreshVault(of: host); problem = nil } catch is CancellationError {} catch { problem = error.localizedDescription }
    }
}

/// For a value that only the host keeps. Called a password, iOS would offer to save it on the phone as well.
struct SecretField: View {
    let title: String
    @Binding var text: String

    var body: some View { SecureField(title, text: $text).textContentType(.oneTimeCode).textInputAutocapitalization(.never).autocorrectionDisabled() }
}

/// What becomes of a secret, and who else could read it on the way to its vault.
struct SecretNote: View {
    let text: String
    let host: Host?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
            if let risk = host?.risk { Text(risk).foregroundStyle(Theme.warning) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Writes a secret, or writes over one. Where it may go is part of it: whoever wants to change that has to know it.
private struct SecretView: View {
    let host: Host
    var secret: Vault.Secret?

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var hosts = ""
    @State private var value = ""
    @State private var isLeaving = false

    var body: some View {
        List {
            Section {
                if let secret {
                    LabeledContent("Added", value: Self.day(secret.created))
                    LabeledContent("Last used", value: secret.used.map(Self.day) ?? "Never")
                } else {
                    TextField("Name, such as DEPLOY_TOKEN", text: $name).font(.system(.body, design: .monospaced)).textInputAutocapitalization(.characters).autocorrectionDisabled()
                        .onChange(of: name) { name = Vault.Secret.name(for: name) }
                }
                TextField("Host, such as api.example.com", text: $hosts).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecretField(title: secret == nil ? "Secret" : "New secret", text: $value)
            } footer: { SecretNote(text: "It is only ever sent to this host. Separate several with commas.", host: host) }
            .listRowBackground(Theme.sheet)
            Section {
                WorkButton(title: secret == nil ? "Save" : "Replace", isMain: true) {
                    try await app.connections.keep(value, as: secret?.name ?? name, for: hosts.split { ", \n".contains($0) }.map(String.init), on: host)
                    dismiss()
                }
                .disabled(value.isEmpty || hosts.isEmpty || secret == nil && name.isEmpty)
                if secret != nil { Button("Delete") { isLeaving = true }.foregroundStyle(Theme.bad) }
            }
            .listRowBackground(Theme.sheet)
        }
        .page(secret?.name ?? "Add a secret")
        .onAppear { if hosts.isEmpty, let secret { hosts = secret.hosts.joined(separator: ", ") } }
        .confirmationDialog("Delete \(secret?.name ?? "")?", isPresented: $isLeaving, titleVisibility: .visible, presenting: secret) { secret in
            Button("Delete", role: .destructive) {
                Task { do { try await app.connections.forget(secret: secret.name, on: host); dismiss() } catch { app.workspace.problem = error.localizedDescription } }
            }
        } message: { _ in Text("Nobody can bring it back. Where it was made, it stays valid.") }
    }

    private static func day(_ time: Int64) -> String { Date(timeIntervalSince1970: Double(time) / 1000).formatted(date: .abbreviated, time: .omitted) }
}

/// The host got another key, and what the old one closed stays closed.
struct LockedVault: View {
    let host: Host
    @Environment(AppModel.self) private var app
    @State private var isErasing = false

    var body: some View {
        Section {
            Text("This vault was closed with another host key")
            Button("Erase the vault") { isErasing = true }.foregroundStyle(Theme.bad)
        } footer: { Text("Start \(host.name) with its old key to open it again. Nobody can open it without that.") }
        .listRowBackground(Theme.sheet)
        .confirmationDialog("Erase the vault on \(host.name)?", isPresented: $isErasing, titleVisibility: .visible) {
            Button("Erase", role: .destructive) { Task { do { try await app.connections.eraseVault(of: host) } catch { app.workspace.problem = error.localizedDescription } } }
        } message: { Text("All of its connectors and secrets are gone then.") }
    }
}
