import DoomCore
import SwiftUI

/// The servers whose tools every agent of a host can use.
struct ConnectorsView: View {
    let host: Host
    @Environment(AppModel.self) private var app
    @State private var problem: String?

    var body: some View {
        let vault = app.connections.vaults[host.id] ?? Vault()
        List {
            if let problem { Text(problem).font(.footnote).foregroundStyle(Theme.bad).listRowBackground(Theme.sheet) }
            if vault.locked == true { LockedVault(host: host) } else {
                if !vault.connectors.isEmpty {
                    Section { ForEach(vault.connectors) { connector in
                        NavigationLink { ConnectorView(host: host, name: connector.name) } label: { ListRow(glyph: connector.known?.id ?? "mcp", name: connector.title, detail: connector.summary, isBad: connector.isOn && connector.state != .ready) }
                    } }
                    .listRowBackground(Theme.sheet)
                }
                Section { NavigationLink("Add a connector") { ConnectorList(host: host) } } footer: {
                    Text("An MCP server gives agents tools, such as your issues or your database. \(host.name) calls it for them and keeps its key. No agent ever sees it.")
                }
                .listRowBackground(Theme.sheet)
            }
        }
        .page("Connectors")
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do { try await app.connections.refreshVault(of: host); problem = nil } catch is CancellationError {} catch { problem = error.localizedDescription }
    }
}

private extension Connector {
    var summary: String {
        if !isOn { return "Off" }
        return switch state {
        case .ready: "\(tools.count) \(tools.count == 1 ? "tool" : "tools")"
        case .signIn: key == .key ? "Needs another key" : "Needs a sign-in"
        case .failed: text ?? "Doesn’t work"
        }
    }
}

private extension Connector.Ask {
    var name: String { switch self { case .changes: "Before changes"; case .always: "Every time"; case .never: "Never" } }
    var explanation: String {
        switch self {
        case .changes: "What only reads is used at once. Everything else is asked first, unless the thread has full access."
        case .always: "Every tool is asked first, also in a thread with full access."
        case .never: "Agents do anything with it without asking."
        }
    }
}

private struct ConnectorList: View {
    let host: Host
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    /// Those that were there when the page opened. One that is just being added stays until it is done.
    @State private var taken: Set<String>?

    var body: some View {
        let taken = taken ?? hosts
        List {
            Section { ForEach(Connector.known.filter { !taken.contains($0.address.host() ?? "") }) { known in
                if case .key(let page) = known.entry {
                    NavigationLink { NewConnector(host: host, known: known, page: page) } label: { ListRow(glyph: known.id, name: known.title, detail: "").frame(minHeight: 28) }
                } else {
                    WorkButton(title: known.title, glyph: known.id) {
                        try await app.connect(known.title, at: known.address.absoluteString, on: host)
                        dismiss()
                    }
                }
            } } footer: { Text("Each opens its own sign-in page if it needs one.") }
            .listRowBackground(Theme.sheet)
            Section { NavigationLink("Another server") { NewConnector(host: host) } } footer: { Text("Any MCP server that \(host.name) can reach over https.") }
                .listRowBackground(Theme.sheet)
        }
        .page("Add a connector")
        .onAppear { self.taken = hosts }
    }

    private var hosts: Set<String> { Set((app.connections.vaults[host.id]?.connectors ?? []).map(\.host)) }
}

private struct NewConnector: View {
    let host: Host
    var known: Connector.Known?
    var page: URL?

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var key = ""

    var body: some View {
        List {
            Section {
                if known == nil {
                    TextField("Name", text: $name)
                    TextField("Address, such as mcp.example.com/mcp", text: $address).keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                SecretField(title: known == nil ? "Key, if it needs one" : "Key", text: $key)
                if let page { Link("Get a key", destination: page) }
            } footer: { SecretNote(text: "The key goes into the vault on \(host.name) and from there only to this server.", host: host) }
            .listRowBackground(Theme.sheet)
            Section {
                WorkButton(title: "Connect", isMain: true) {
                    let address = try known?.address ?? Connector.address(address)
                    try await app.connect(known?.title ?? (name.isEmpty ? address.host() ?? "Server" : name), at: address.absoluteString, key: key, on: host)
                    dismiss()
                }
                .disabled(known == nil ? address.isEmpty : key.isEmpty)
            }
            .listRowBackground(Theme.sheet)
        }
        .page(known?.title ?? "Another server")
    }
}

private struct ConnectorView: View {
    let host: Host, name: String
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var problem: String?
    @State private var isLeaving = false

    var body: some View {
        List {
            if let connector = app.connections.vaults[host.id]?.connectors.first(where: { $0.name == name }) {
                Section {
                    LabeledContent("Server") { Text(connector.host).font(.system(.footnote, design: .monospaced)) }
                    Toggle("On", isOn: Binding(get: { connector.isOn }, set: { isOn in change { try await $0.change(connector, isOn: isOn, on: host) } })).tint(Theme.light)
                    if let text = problem ?? (connector.state == .failed ? connector.text : nil) { Text(text).font(.footnote).foregroundStyle(Theme.bad) }
                }
                .listRowBackground(Theme.sheet)
                access(to: connector)
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Picker("Asks", selection: Binding(get: { connector.ask }, set: { ask in change { try await $0.change(connector, ask: ask, on: host) } })) { ForEach(Connector.Ask.allCases, id: \.self) { Text($0.name).tag($0) } }
                        Text(connector.ask.explanation).font(.footnote).foregroundStyle(connector.ask == .never ? AnyShapeStyle(Theme.warning) : AnyShapeStyle(.secondary))
                    }
                }
                .listRowBackground(Theme.sheet)
                if !connector.tools.isEmpty {
                    Section {
                        ForEach(connector.tools) { tool in LabeledContent(tool.title ?? tool.name, value: tool.reads == true ? "Only reads" : "") }
                    } header: { Text("Tools") } footer: { Text("Which ones only read is what \(connector.title) says\(connector.tools.contains { $0.reads == true } ? "." : ", and it doesn’t say so of any.")") }
                    .listRowBackground(Theme.sheet)
                }
                Section { Button("Remove") { isLeaving = true }.foregroundStyle(Theme.bad) }.listRowBackground(Theme.sheet)
                .confirmationDialog("Remove \(connector.title)?", isPresented: $isLeaving, titleVisibility: .visible) {
                    Button("Remove", role: .destructive) { change { try await $0.disconnect(connector, on: host); dismiss() } }
                } message: { Text("Agents can’t use it anymore, and \(host.name) forgets its key.") }
            }
        }
        .page(app.connections.vaults[host.id]?.connectors.first { $0.name == name }?.title ?? name)
    }

    /// What lets the host in, and above all what does when it isn't.
    @ViewBuilder private func access(to connector: Connector) -> some View {
        if connector.key == .key {
            Section {
                SecretField(title: "New key", text: $key)
                WorkButton(title: "Replace key") {
                    let new = try await app.connections.change(connector, key: key, on: host)
                    key = ""
                    if let text = new.failure { throw Problem(text) }
                }
                .disabled(key.isEmpty)
            } footer: {
                if connector.state == .signIn { Text("\(connector.title) doesn’t accept the old one.").foregroundStyle(Theme.bad) } else if let risk = host.risk { Text(risk).foregroundStyle(Theme.warning) }
            }
            .listRowBackground(Theme.sheet)
        } else if connector.state == .signIn {
            Section { WorkButton(title: "Sign in", isMain: true) { try await app.signIn(to: connector, on: host) } } footer: { if let text = connector.text { Text(text) } }
        } else if connector.key == .account {
            Section { WorkButton(title: "Sign in again") { try await app.signIn(to: connector, on: host) } }.listRowBackground(Theme.sheet)
        }
        if connector.state == .failed {
            Section { WorkButton(title: "Try again") { try await app.connections.change(connector, on: host) } }.listRowBackground(Theme.sheet)
        }
    }

    private func change(_ work: @escaping (Connections) async throws -> Void) {
        problem = nil
        Task { do { try await work(app.connections) } catch { problem = error.localizedDescription } }
    }
}

private extension Connector {
    /// Why it can't be used, if it can't.
    var failure: String? { switch state { case .ready: nil; case .signIn: "The server doesn’t accept this key."; case .failed: text ?? "The server didn’t answer." } }
}

private extension AppModel {
    /// Adds a connector and lets the host in, if the server wants that.
    func connect(_ title: String, at address: String, key: String = "", on host: Host) async throws {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let new = try await connections.connect(title, at: address, key: key.isEmpty ? nil : key, on: host)
        if new.state == .signIn, key.isEmpty { return try await signIn(to: new, on: host) }
        guard let text = new.failure else { return }
        // What never worked isn't worth a place in the list.
        try? await connections.disconnect(new, on: host)
        throw Problem(text)
    }
}
