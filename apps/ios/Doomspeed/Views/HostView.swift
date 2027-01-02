import DoomCore
import SwiftUI

struct PairView: View {
    @State var address = ""
    @State var key = ""
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                PasteButton(payloadType: String.self) { texts in
                    if let link = texts.first.flatMap({ URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }), let pairing = Pairing(link: link) {
                        Task { @MainActor in (address, key) = (pairing.address.absoluteString, pairing.key) }
                    }
                }
            } footer: { Text("Run “doomspeed link” on the host and point the Camera app at the code, or paste the link that it prints.") }
            .listRowBackground(Theme.sheet)
            Section {
                TextField("Address", text: $address).keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Pairing key", text: $key).textInputAutocapitalization(.never).autocorrectionDisabled()
            } footer: { Text("Only pair with a host that you trust. It sees what you send to its agents.") }
            .listRowBackground(Theme.sheet)
            Section {
                WorkButton(title: "Pair", isMain: true) { 
                    try await app.connections.pair(Pairing(address: Address.read(address), key: key))
                    if app.workspace.isMissing(app.workspace.current.route), app.sheet != .route { app.sheet = .route } else { dismiss() }
                }.disabled(address.isEmpty || key.isEmpty)
            }
            .listRowBackground(Theme.sheet)
        }
        .page("Pair with a host")
    }
}

struct HostView: View {
    let host: Host
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var devices: [PairedDevice] = []
    @State private var name = ""
    @State private var isLeaving = false

    var body: some View {
        let fleet = app.connections.fleets[host.id]
        List {
            Section {
                TextField("Name", text: $name).onSubmit { app.connections.rename(host, to: name) }
                LabeledContent("Address") { Text(host.address.absoluteString).font(.system(.footnote, design: .monospaced)) }
                if let problem = fleet?.problem { Label(problem.message, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.bad).font(.footnote) }
            }
            .listRowBackground(Theme.sheet)
            ForEach(fleet?.workers ?? []) { worker in WorkerSection(host: host, worker: worker) }
            if !devices.isEmpty {
                Section("Paired devices") {
                    ForEach(devices) { device in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(device.id == host.device ? "\(device.name), this iPhone" : device.name)
                            Text("Last used \(Date(timeIntervalSince1970: Double(device.used) / 1000).formatted(.relative(presentation: .named)))").font(.footnote).foregroundStyle(.secondary)
                        }
                        .swipeActions { if device.id != host.device { Button("Remove") { Task { await remove(device) } }.tint(Theme.bad) } }
                    }
                }
                .listRowBackground(Theme.sheet)
            }
            Section { Button("Unpair") { isLeaving = true }.foregroundStyle(Theme.bad) }.listRowBackground(Theme.sheet)
        }
        .page(host.name)
        .task {
            name = host.name
            await app.connections.refresh(host)
            devices = (try? await app.connections.client(for: host)?.devices()) ?? []
        }
        .confirmationDialog("Unpair from \(host.name)?", isPresented: $isLeaving, titleVisibility: .visible) {
            Button("Unpair", role: .destructive) {
                Task {
                    do { try await app.connections.unpair(host) } catch { app.workspace.problem = "This iPhone forgot \(host.name), but \(host.name) couldn’t be told. Remove this iPhone there. \(error.localizedDescription)" }
                    dismiss()
                }
            }
        } message: { Text("Threads stay on this iPhone, but can’t go on until you pair again.") }
    }

    private func remove(_ device: PairedDevice) async {
        guard let client = app.connections.client(for: host) else { return }
        do { try await client.removeDevice(device.id); devices.removeAll { $0.id == device.id } } catch { app.workspace.problem = error.localizedDescription }
    }
}

private struct WorkerSection: View {
    let host: Host, worker: Worker
    @Environment(AppModel.self) private var app
    @State private var accounts: [String: AgentAccount] = [:]

    var body: some View {
        Section {
            if !worker.online { Text("Offline").foregroundStyle(.secondary) }
            ForEach(worker.agents) { agent in
                if agent.signsIn == true, worker.online {
                    NavigationLink { AgentAccountView(host: host, worker: worker, agent: agent, account: accounts[agent.id], changed: load) } label: { row(agent) }
                } else { row(agent) }
            }
        } header: { Text("\(worker.name), \(worker.system)") }
        .listRowBackground(Theme.sheet)
        .task(id: worker.online) { await load() }
    }

    private func load() async {
        guard worker.online, let client = app.connections.client(for: host), let found = try? await client.accounts(on: worker.name) else { return }
        accounts = Dictionary(found.map { ($0.agent, $0) }) { $1 }
    }

    private func row(_ agent: Agent) -> some View {
        HStack(spacing: 12) {
            Glyph(id: agent.id, name: agent.name)
            VStack(alignment: .leading, spacing: 1) {
                Text(agent.name)
                if let account = accounts[agent.id], let text = account.text { Text(text).font(.footnote).foregroundStyle(.secondary) }
            }
        }
    }
}

private extension AgentAccount {
    /// Nothing if the agent can't say.
    var text: String? { switch state { case .in: who ?? "Signed in"; case .out: "Not signed in"; case .unknown: nil } }
}

/// The agent's own sign-in, on the worker. This phone only shows the provider's page and carries a code back.
private struct AgentAccountView: View {
    let host: Host, worker: Worker, agent: Agent
    let account: AgentAccount?
    let changed: () async -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var signIn: AgentSignIn?
    @State private var code = ""
    @State private var problem: String?

    var body: some View {
        List {
            Section {
                if let text = account?.text { LabeledContent("Account", value: text) }
                switch signIn?.state {
                case nil, .failed:
                    if account?.state == .in {
                        WorkButton(title: "Sign out") {
                            try await app.connections.client(for: host)?.signOut(of: agent.id, on: worker.name)
                            await changed()
                            dismiss()
                        }
                    } else {
                        WorkButton(title: "Sign in to \(agent.name)", glyph: agent.id, isMain: true) {
                            guard let client = app.connections.client(for: host) else { throw Problem("Pair with this host again.") }
                            signIn = try await client.signIn(to: agent.id, on: worker.name)
                        }
                    }
                case .starting: HStack(spacing: 10) { Text("Starting the sign-in"); ProgressView() }
                case .open: steps
                case .done: Label("Signed in", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.good)
                }
                if let text = signIn?.state == .failed ? signIn?.text ?? "The sign-in failed." : problem { Text(text).font(.footnote).foregroundStyle(Theme.bad) }
            } footer: { Text("\(agent.name) signs in itself, on \(worker.name), and keeps the account there. doomspeed sees neither your password nor the account’s token.") }
            .listRowBackground(Theme.sheet)
        }
        .page(agent.name)
        .task(id: signIn?.id) { await follow() }
        .onDisappear {
            guard let signIn, signIn.state == .open || signIn.state == .starting, let client = app.connections.client(for: host) else { return }
            Task { try? await client.giveUp(signIn.id) }
        }
    }

    @ViewBuilder private var steps: some View {
        if let shown = signIn?.code {
            LabeledContent("Code for the page") { Text(shown).font(.system(.title3, design: .monospaced).weight(.semibold)).textSelection(.enabled) }
        }
        if let page = signIn?.url.flatMap(URL.init(string:)), page.scheme == "https" {
            Button("Open the sign-in page") {
                if let shown = signIn?.code { UIPasteboard.general.string = shown }
                openURL(page)
            }
            .fontWeight(.semibold).foregroundStyle(Theme.light)
            Text(page.host() ?? "").font(.footnote).foregroundStyle(.secondary)
        }
        if signIn?.asks == true {
            TextField("Code from the page", text: $code).textInputAutocapitalization(.never).autocorrectionDisabled().font(.system(.body, design: .monospaced))
            WorkButton(title: "Send the code") {
                guard let signIn, let client = app.connections.client(for: host) else { return }
                try await client.enter(code.trimmingCharacters(in: .whitespacesAndNewlines), for: signIn.id)
                code = ""
            }
            .disabled(code.isEmpty)
        } else { HStack(spacing: 10) { Text("Waiting for the page").foregroundStyle(.secondary); ProgressView() } }
    }

    /// The line breaks when the person is in the browser, so it is picked up again as often as needed.
    private func follow() async {
        guard let id = signIn?.id, let client = app.connections.client(for: host) else { return }
        while !Task.isCancelled {
            do {
                for try await state in client.follow(signIn: id) {
                    signIn = state
                    problem = nil
                    if state.state == .done { await changed() }
                    if state.state == .done || state.state == .failed { return }
                }
            } catch let failure as Problem where failure.status == 404 {
                signIn = nil
                problem = "The sign-in took too long. Start it again."
                return
            } catch { problem = error.localizedDescription }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
