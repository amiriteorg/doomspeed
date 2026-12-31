import DoomCore
import SwiftUI

struct ConnectionsView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let connections = app.connections
        List {
            Section {
                if connections.provider(Provider.chatGPT.id) != nil {
                    NavigationLink { ChatGPTView() } label: { row("chatgpt", "ChatGPT", connections.chatGPTAccount?.email ?? "Signed in") }
                } else {
                    WorkButton(title: "Continue with ChatGPT", isMain: true) {
                        let chatGPT = connections.chatGPT
                        try await BrowserSignIn.run(path: ChatGPT.callbackPath, host: "127.0.0.1") { callback in
                            let attempt = try await chatGPT.begin(callback: callback)
                            return (attempt.page, { try await connections.finishChatGPT(attempt, with: $0) })
                        }
                        _ = app.connected(.chatGPT)
                    }
                }
            } header: { Text("Accounts") }
            .listRowBackground(Theme.sheet)
            .listSectionSpacing(10)

            Section {
                if connections.provider(Provider.openRouter.id) == nil {
                    WorkButton(title: "Continue with OpenRouter") {
                        let key = try await BrowserSignIn.run(path: "/openrouter", host: "localhost") { callback in
                            let attempt = OpenRouter.begin(callback: callback)
                            return (attempt.page, { try await OpenRouter.finish(attempt, with: $0) })
                        }
                        try await connections.add(.openRouter, key: key)
                        _ = app.connected(.openRouter)
                    }
                }
            } footer: {
                Text("Claude, Google, Codex and Cursor accounts work through their own agents. Pair with a host, then sign in to the agent there.")
            }
            .listRowBackground(Theme.sheet)

            Section("Hosts") {
                ForEach(connections.hosts) { host in
                    let fleet = connections.fleets[host.id]
                    NavigationLink { HostView(host: host) } label: { row("host", host.name, fleet?.problem?.message ?? summary(fleet?.workers ?? [])) }
                }
                NavigationLink("Pair with a host") { PairView() }
            }
            .listRowBackground(Theme.sheet)

            Section {
                ForEach(connections.providers.filter { $0.id != Provider.chatGPT.id }) { provider in
                    NavigationLink { KeyView(provider: provider) } label: { row(provider.id, provider.name, "\(connections.models[provider.id]?.count ?? 0) models") }
                }
                NavigationLink("Add a key") { ProviderList() }
            } header: { Text("Providers") } footer: { Text("Keys stay in this iPhone’s Keychain and are only sent to their provider.") }
            .listRowBackground(Theme.sheet)

            Section {
                NavigationLink("Speed") { SpeedView() }
                NavigationLink("About") { AboutView() }
            }
            .listRowBackground(Theme.sheet)
        }
        .page("Connections")
        .task { await connections.refreshHosts() }
    }

    private func row(_ glyph: String, _ name: String, _ detail: String) -> some View {
        HStack(spacing: 12) {
            Glyph(id: glyph, name: name)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }

    private func summary(_ workers: [Worker]) -> String {
        let online = workers.filter(\.online), agents = online.reduce(0) { $0 + $1.agents.count }
        return online.isEmpty ? "Offline" : "\(online.map(\.name).joined(separator: ", ")), \(agents) \(agents == 1 ? "agent" : "agents")"
    }
}

// MARK: Accounts and keys

private struct ChatGPTView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                if let email = app.connections.chatGPTAccount?.email { LabeledContent("Account", value: email) }
                Link("Manage usage", destination: ChatGPT.usagePage)
            } footer: { Text("What you ask here counts towards your ChatGPT plan.") }
            .listRowBackground(Theme.sheet)
            Section { WorkButton(title: "Sign out") { try await app.connections.remove(.chatGPT); dismiss() } }.listRowBackground(Theme.sheet)
        }
        .page("ChatGPT")
    }
}

private struct ProviderList: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        List {
            Section { ForEach(Provider.known.filter { app.connections.provider($0.id) == nil }) { provider in
                NavigationLink { KeyView(provider: provider) } label: { HStack(spacing: 12) { Glyph(id: provider.id, name: provider.name); Text(provider.name) } }
            } }
            .listRowBackground(Theme.sheet)
            Section { NavigationLink("Another server") { ServerView() } } footer: { Text("Any server that understands OpenAI’s chat interface, such as Ollama, LM Studio or vLLM.") }
                .listRowBackground(Theme.sheet)
        }
        .page("Add a key")
    }
}

private struct KeyView: View {
    let provider: Provider
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""

    var body: some View {
        let isKnown = app.connections.provider(provider.id) != nil
        List {
            Section {
                SecureField(isKnown ? "New key" : "Key", text: $key).textContentType(.password).textInputAutocapitalization(.never).autocorrectionDisabled()
                if let page = provider.keys { Link("Get a key", destination: page) }
            } footer: { Text("It is tried first, then kept in this iPhone’s Keychain.") }
            .listRowBackground(Theme.sheet)
            Section {
                WorkButton(title: isKnown ? "Replace key" : "Connect", isMain: true) { try await app.connections.add(provider, key: key); if !app.connected(provider) { dismiss() } }.disabled(key.isEmpty && !provider.isCustom)
                if isKnown { WorkButton(title: "Remove \(provider.name)") { try await app.connections.remove(provider); dismiss() } }
            }
            .listRowBackground(Theme.sheet)
        }
        .page(provider.name)
    }
}

private struct ServerView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var key = ""

    var body: some View {
        List {
            Section {
                TextField("Name", text: $name)
                TextField("Address, such as 192.168.1.5:11434/v1", text: $address).keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Key, if it needs one", text: $key).textInputAutocapitalization(.never).autocorrectionDisabled()
            } footer: { Text("Outside your own network, the address has to use https.") }
            .listRowBackground(Theme.sheet)
            Section {
                WorkButton(title: "Connect", isMain: true) {
                    let base = try Address.read(address)
                    let server = Provider(id: "custom-\(UUID().uuidString.lowercased())", name: name.isEmpty ? base.host() ?? "Server" : name, base: base)
                    try await app.connections.add(server, key: key)
                    if !app.connected(server) { dismiss() }
                }
                .disabled(address.isEmpty)
            }
            .listRowBackground(Theme.sheet)
        }
        .page("Another server")
    }
}

// MARK: Hosts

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

private struct HostView: View {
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
                        WorkButton(title: "Sign in to \(agent.name)", isMain: true) {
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

// MARK: This phone

private struct SpeedView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let summaries = app.workspace.measurements.summaries
        List {
            Section {
                ForEach(summaries) { item in
                    LabeledContent {
                        Text(Self.text(item.most)).foregroundStyle(item.most > item.kind.goal ? Theme.warning : Theme.ink).monospacedDigit()
                    } label: {
                        Text(item.kind.rawValue)
                        Text("Goal \(Self.text(item.kind.goal)), \(item.count) measured").monospacedDigit()
                    }
                }
                if summaries.isEmpty { Text("Nothing was measured yet").foregroundStyle(.secondary) }
            } footer: { Text("19 of 20 were at least this fast, on this iPhone, since the app was opened. Nothing of it is sent anywhere.") }
            .listRowBackground(Theme.sheet)
        }
        .page("Speed")
    }

    private static func text(_ duration: Duration) -> String {
        let milliseconds = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        return "\(milliseconds.formatted(.number.precision(.fractionLength(milliseconds < 10 ? 1 : 0)))) ms"
    }
}

private struct AboutView: View {
    var body: some View {
        List {
            Section {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                Link("Source", destination: URL(string: "https://github.com/amiriteorg/doomspeed")!)
            } footer: { Text("Cities and coastlines are from Natural Earth. The pictures of agents and providers are our own drawings. doomspeed isn’t affiliated with any of them.") }
            .listRowBackground(Theme.sheet)
        }
        .page("About")
    }
}
