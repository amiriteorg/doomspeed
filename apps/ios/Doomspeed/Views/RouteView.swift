import DoomCore
import SwiftUI

/// Who answers: a model that this phone asks directly, or an agent on a host.
struct RouteView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let connections = app.connections, thread = app.workspace.current!
        List {
            if query.isEmpty, case .agent(let route)? = thread.route { ThisThread(route: route, thread: thread) }
            ForEach(connections.hosts) { host in
                let fleet = connections.fleets[host.id]
                ForEach(fleet?.workers ?? []) { worker in
                    let agents = worker.agents.filter { matches($0.name) || matches(worker.name) }
                    if !agents.isEmpty {
                        Section {
                            ForEach(agents) { agent in
                                NavigationLink { AgentStart(host: host, worker: worker, agent: agent, leave: { dismiss() }) } label: {
                                    HStack(spacing: 12) { Glyph(id: agent.id, name: agent.name); Text(agent.name) }
                                }
                                .disabled(!worker.online)
                            }
                        } header: { Text(worker.online ? "Agents on \(worker.name)" : "Agents on \(worker.name), offline") }
                    }
                }
                if query.isEmpty, let problem = fleet?.problem { Section(host.name) { Text(problem.message).font(.footnote).foregroundStyle(Theme.bad) } }
            }
            .listRowBackground(Theme.sheet)
            ForEach(connections.providers) { provider in
                let all = connections.models[provider.id] ?? [], found = all.filter { matches($0.name) || matches($0.id) || matches(provider.name) }
                if !found.isEmpty {
                    Section {
                        ForEach(found.prefix(query.isEmpty ? 5 : 40)) { ModelRow(provider: provider, model: $0) { dismiss() } }
                        if query.isEmpty, all.count > 5 {
                            NavigationLink("All \(all.count) models") { ModelList(provider: provider, models: all, leave: { dismiss() }) }
                        }
                    } header: { HStack(spacing: 8) { Glyph(id: provider.id, name: provider.name, size: 16); Text(provider.name) } }
                }
            }
            .listRowBackground(Theme.sheet)
            if !query.isEmpty, !hasMatch { Text("Nothing by that name").foregroundStyle(.secondary).listRowBackground(Color.clear) }
            if query.isEmpty {
                Section {
                    NavigationLink { SettingsView() } label: { Text(connections.isEmpty ? "Connect an account, key or host" : "Settings").fontWeight(connections.isEmpty ? .semibold : .regular) }
                } footer: {
                    if connections.isEmpty { Text("Sign in with ChatGPT or OpenRouter, add a provider’s key, or pair with a host that runs Claude Code, Codex, Gemini and other agents.") }
                }
                .listRowBackground(Theme.sheet)
            }
        }
        .page("Who answers")
        .modifier(SearchIfUseful(query: $query, isUseful: !connections.isEmpty))
        .task { await connections.refreshHosts() }
    }

    private var hasMatch: Bool {
        let connections = app.connections
        return connections.hosts.contains { host in (connections.fleets[host.id]?.workers ?? []).contains { worker in worker.agents.contains { matches($0.name) || matches(worker.name) } } }
            || connections.providers.contains { provider in (connections.models[provider.id] ?? []).contains { matches($0.name) || matches($0.id) || matches(provider.name) } }
    }

    private func matches(_ text: String) -> Bool { query.isEmpty || text.localizedCaseInsensitiveContains(query) }
}

private struct SearchIfUseful: ViewModifier {
    @Binding var query: String
    let isUseful: Bool

    func body(content: Content) -> some View {
        if isUseful { content.searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Models and agents") } else { content }
    }
}

private struct ModelRow: View {
    let provider: Provider
    let model: Model
    let leave: () -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        let route = Route.model(provider: provider.id, model: model.id), isChosen = app.workspace.current.route == route
        Button {
            app.workspace.choose(route)
            leave()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.name)
                    if model.name != model.id { Text(model.id).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if isChosen { Image(systemName: "checkmark").foregroundStyle(Theme.light).accessibilityLabel("Chosen") }
            }
            .contentShape(.rect)
        }
        .foregroundStyle(Theme.ink)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

private struct ModelList: View {
    let provider: Provider, models: [Model]
    let leave: () -> Void
    @State private var query = ""

    var body: some View {
        List(models.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query) }) {
            ModelRow(provider: provider, model: $0, leave: leave).listRowBackground(Theme.sheet)
        }
        .page(provider.name)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Models")
    }
}

/// What can still be changed about the agent of the open thread.
private struct ThisThread: View {
    let route: AgentRoute
    let thread: ThreadModel
    @Environment(AppModel.self) private var app

    var body: some View {
        let agent = app.connections.agent(route)
        Section("This thread") {
            LabeledContent("Agent", value: agent?.name ?? route.agent)
            LabeledContent("Folder", value: route.folder.flatMap { $0.isEmpty ? nil : $0 } ?? "Work folder")
            if !thread.session.models.isEmpty {
                Picker("Model", selection: Binding(get: { route.model ?? thread.session.current ?? "" }, set: { model in app.workspace.adjust { $0.model = model } })) {
                    if route.model == nil, thread.session.current == nil { Text("Agent’s default").tag("") }
                    ForEach(thread.session.models) { Text($0.name).tag($0.id) }
                }
                .disabled(thread.isRunning)
            }
            if agent?.asks != false { AccessPicker(access: Binding(get: { route.access }, set: { access in app.workspace.adjust { $0.access = access } })).disabled(thread.isRunning) }
        }
        .listRowBackground(Theme.sheet)
    }
}

private struct AccessPicker: View {
    @Binding var access: Access

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Picker("Access", selection: $access) { ForEach(Access.allCases, id: \.self) { Text($0.name).tag($0) } }
            Text(access.explanation).font(.footnote).foregroundStyle(access == .full ? AnyShapeStyle(Theme.warning) : AnyShapeStyle(.secondary))
        }
    }
}

/// Where an agent works and how much it may do, before a thread with it starts.
private struct AgentStart: View {
    let host: Host, worker: Worker, agent: Agent
    let leave: () -> Void

    @Environment(AppModel.self) private var app
    @State private var folder = ""
    @State private var isChoosing = false
    @State private var access = Access.ask

    var body: some View {
        List {
            Section {
                Button { isChoosing = true } label: {
                    HStack {
                        LabeledContent("Folder", value: folder.isEmpty ? "Work folder" : folder)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .contentShape(.rect)
                }
                .foregroundStyle(Theme.ink)
                if agent.asks { AccessPicker(access: $access) } else {
                    Text("\(agent.name) decides itself when to ask.").font(.footnote).foregroundStyle(.secondary)
                }
            } footer: { Text("\(worker.name) runs \(worker.system). The run goes on there while this iPhone is away.") }
            .listRowBackground(Theme.sheet)
            Section {
                Button {
                    app.workspace.choose(.agent(AgentRoute(host: host.id, worker: worker.name, agent: agent.id, folder: folder.isEmpty ? nil : folder, access: access)))
                    leave()
                } label: { Text("Use \(agent.name)").fontWeight(.bold).frame(maxWidth: .infinity, minHeight: 52).contentShape(.rect) }
                    .buttonStyle(Slab())
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
        .page(agent.name)
        // Closing this one also closes the folders that were opened from it.
        .navigationDestination(isPresented: $isChoosing) { FolderList(host: host, worker: worker, path: "", choose: { folder = $0; isChoosing = false }) }
        .onAppear {
            // The same place as last time is the most likely one.
            if folder.isEmpty, case .agent(let last)? = app.workspace.current.route, last.host == host.id, last.worker == worker.name { (folder, access) = (last.folder ?? "", last.access) }
        }
    }
}

private struct FolderList: View {
    let host: Host, worker: Worker, path: String
    let choose: (String) -> Void

    @Environment(AppModel.self) private var app
    @State private var folders: [String]?
    @State private var problem: String?
    @State private var isNaming = false
    @State private var name = ""

    var body: some View {
        List {
            Section {
                Button("Use this folder") { choose(path) }.fontWeight(.semibold).foregroundStyle(Theme.light)
                Button("New folder") { isNaming = true }.foregroundStyle(Theme.ink)
            }
            .listRowBackground(Theme.sheet)
            Section {
                if let folders {
                    if folders.isEmpty { Text("No folders in here").foregroundStyle(.secondary) }
                    ForEach(folders, id: \.self) { name in
                        NavigationLink { FolderList(host: host, worker: worker, path: Self.join(path, name), choose: choose) } label: { Label(name, systemImage: "folder") }
                    }
                } else if let problem { Text(problem).font(.footnote).foregroundStyle(Theme.bad) } else { ProgressView() }
            }
            .listRowBackground(Theme.sheet)
        }
        .page(path.isEmpty ? "Work folder" : path.split(separator: "/").last.map(String.init) ?? path)
        .task { await load() }
        .alert("New folder", isPresented: $isNaming) {
            TextField("Name", text: $name).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Create") { Task { await create() } }
            Button("Cancel", role: .cancel) { name = "" }
        }
    }

    private static func join(_ path: String, _ name: String) -> String { path.isEmpty ? name : "\(path)/\(name)" }

    private func load() async {
        guard let client = app.connections.client(for: host) else { problem = "Pair with this host again."; return }
        do { folders = try await client.folders(on: worker.name, at: path).folders; problem = nil } catch { problem = error.localizedDescription }
    }

    private func create() async {
        let new = name.trimmingCharacters(in: .whitespaces)
        name = ""
        guard !new.isEmpty, let client = app.connections.client(for: host) else { return }
        do { _ = try await client.folders(on: worker.name, at: Self.join(path, new), create: true); await load() } catch { problem = error.localizedDescription }
    }
}
