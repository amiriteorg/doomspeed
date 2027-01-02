import DoomCore
import SwiftUI

/// Everything that stays the same from one thread to the next.
struct SettingsView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let connections = app.connections
        List {
            if connections.providers.isEmpty { Section { ChatGPTButton() } header: { Text("Models") } }
            Section {
                ForEach(connections.providers) { provider in
                    if provider == .chatGPT {
                        NavigationLink { ChatGPTView() } label: { ListRow(glyph: provider.id, name: provider.name, detail: connections.chatGPTAccount?.email ?? "Signed in") }
                    } else {
                        NavigationLink { KeyView(provider: provider) } label: { ListRow(glyph: provider.id, name: provider.name, detail: "\(connections.models[provider.id]?.count ?? 0) models") }
                    }
                }
                NavigationLink("Add an account or key") { ProviderList() }
            } header: { if !connections.providers.isEmpty { Text("Models") } }
            .listRowBackground(Theme.sheet)

            ForEach(connections.hosts) { HostSection(host: $0) }
            Section { NavigationLink(connections.hosts.isEmpty ? "Pair with a host" : "Pair with another host") { PairView() } } footer: {
                if connections.hosts.isEmpty { Text("Claude, Google, Codex and Cursor accounts work through their own agents, and those run on a host.") }
            }
            .listRowBackground(Theme.sheet)

            Section {
                LockRow(lock: app.lock)
                NavigationLink("Speed") { SpeedView() }
                NavigationLink("About") { AboutView() }
            } header: { Text("This iPhone") }
            .listRowBackground(Theme.sheet)
        }
        .page("Settings")
        .task { await connections.refreshHosts() }
    }
}

/// Something with a name of its own, and how it is.
struct ListRow: View {
    let glyph: String, name: String, detail: String
    var isBad = false

    var body: some View {
        HStack(spacing: 12) {
            Glyph(id: glyph, name: name)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(isBad ? AnyShapeStyle(Theme.bad) : AnyShapeStyle(.secondary)).lineLimit(2) }
            }
        }
    }
}

/// A host, and what its agents have.
private struct HostSection: View {
    let host: Host
    @Environment(AppModel.self) private var app

    var body: some View {
        let fleet = app.connections.fleets[host.id]
        Section {
            NavigationLink { HostView(host: host) } label: { LabeledContent("Agents", value: Self.summary(fleet?.workers ?? [])) }
            // A host that is older than this page doesn't have a vault yet.
            if let vault = app.connections.vaults[host.id] {
                NavigationLink { ConnectorsView(host: host) } label: { LabeledContent("Connectors", value: vault.locked == true ? "Locked" : Self.summary(vault.connectors)) }
                NavigationLink { VaultView(host: host) } label: { LabeledContent("Vault", value: vault.locked == true ? "Locked" : vault.secrets.isEmpty ? "Empty" : Self.count(vault.secrets.count, "secret")) }
            }
        } header: { Text(host.name) } footer: { if let problem = fleet?.problem { Text(problem.message).foregroundStyle(Theme.bad) } }
        .listRowBackground(Theme.sheet)
    }

    private static func count(_ number: Int, _ name: String) -> String { "\(number) \(name)\(number == 1 ? "" : "s")" }

    private static func summary(_ workers: [Worker]) -> String {
        let online = workers.filter(\.online)
        return online.isEmpty ? "Offline" : "\(count(online.reduce(0) { $0 + $1.agents.count }, "agent")) on \(online.map(\.name).joined(separator: ", "))"
    }

    private static func summary(_ connectors: [Connector]) -> String {
        let broken = connectors.filter { $0.isOn && $0.state != .ready }
        if let first = broken.first { return broken.count > 1 ? "\(broken.count) need you" : first.state == .signIn ? "Sign in to \(first.title)" : "\(first.title) doesn’t work" }
        return connectors.isEmpty ? "None" : connectors.count > 2 ? "\(connectors.count)" : connectors.map(\.title).joined(separator: ", ")
    }
}

// MARK: This phone

/// The phone's own question when the app opens.
private struct LockRow: View {
    let lock: Lock
    @State private var way: String? = "Face ID"

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(way.map { "Lock with \($0)" } ?? "Lock", isOn: Binding(get: { lock.isOn }, set: { isOn in Task { await lock.turn(on: isOn) } }))
                .tint(Theme.light)
                .disabled(way == nil)
            Text(way == nil ? "This iPhone has no passcode, so there is nothing to ask for." : "Asks when doomspeed opens and after a minute away. Once you leave, the app switcher shows an empty page.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .onAppear { way = Lock.way }
    }
}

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
            } footer: { Text("Cities and coastlines are from Natural Earth. The marks of agents, providers and connectors belong to their makers, and only say who is meant. doomspeed isn’t affiliated with any of them.") }
            .listRowBackground(Theme.sheet)
        }
        .page("About")
    }
}
