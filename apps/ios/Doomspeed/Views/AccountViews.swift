import DoomCore
import SwiftUI

struct ChatGPTButton: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        WorkButton(title: "Continue with ChatGPT", glyph: Provider.chatGPT.id, isMain: true) {
            let connections = app.connections, chatGPT = connections.chatGPT
            try await BrowserSignIn.run(path: ChatGPT.callbackPath, host: "127.0.0.1") { callback in
                let attempt = try await chatGPT.begin(callback: callback)
                return (attempt.page, { try await connections.finishChatGPT(attempt, with: $0) })
            }
            _ = app.connected(.chatGPT)
        }
    }
}

struct ChatGPTView: View {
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

struct ProviderList: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let connections = app.connections, known = connections.providers
        List {
            // Before there is anything, the page before this one has it.
            if !known.isEmpty, connections.provider(Provider.chatGPT.id) == nil { Section { ChatGPTButton() } }
            Section {
                if connections.provider(Provider.openRouter.id) == nil {
                    WorkButton(title: "Continue with OpenRouter", glyph: Provider.openRouter.id) {
                        let key = try await BrowserSignIn.run(path: "/openrouter", host: "localhost") { callback in
                            let attempt = OpenRouter.begin(callback: callback)
                            return (attempt.page, { try await OpenRouter.finish(attempt, with: $0) })
                        }
                        try await connections.add(.openRouter, key: key)
                        _ = app.connected(.openRouter)
                    }
                }
            }
            .listRowBackground(Theme.sheet)
            Section { ForEach(Provider.known.filter { connections.provider($0.id) == nil }) { provider in
                NavigationLink { KeyView(provider: provider) } label: { ListRow(glyph: provider.id, name: provider.name, detail: "") }
            } } header: { Text("With a key") } footer: { Text("Keys stay in this iPhone’s Keychain and are only sent to their provider.") }
            .listRowBackground(Theme.sheet)
            Section { NavigationLink("Another server") { ServerView() } } footer: { Text("Any server that understands OpenAI’s chat interface, such as Ollama, LM Studio or vLLM.") }
                .listRowBackground(Theme.sheet)
        }
        .page("Add an account or key")
    }
}

struct KeyView: View {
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
            }
            if isKnown { Section { WorkButton(title: "Remove \(provider.name)") { try await app.connections.remove(provider); dismiss() } }.listRowBackground(Theme.sheet) }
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
