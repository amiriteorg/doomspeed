import DoomCore
import SwiftUI

struct SheetView: View {
    let sheet: AppModel.Sheet
    @Environment(\.dismiss) private var dismiss
    /// iOS moves a sheet only when everything in it is made, and then nothing holds the movement up. So it starts empty, and
    /// what is in it follows at once: it is there as early as before, and the sheet begins in half the time.
    @State private var isMoving = false

    var body: some View {
        Group { if isMoving { page } else { Theme.paper.ignoresSafeArea() } }
            .onAppear { DispatchQueue.main.async { isMoving = true } }
            .presentationDragIndicator(.visible)
    }

    private var page: some View {
        NavigationStack {
            Group {
                switch sheet {
                case .threads: ThreadsView()
                case .route: RouteView()
                case .settings: SettingsView()
                case .run(let id): RunView(id: id)
                case .pair(let address, let key): PairView(address: address.absoluteString, key: key)
                }
            }
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Close", systemImage: "xmark") { dismiss() } } }
        }
    }
}

extension View {
    /// Lists look the same in every sheet.
    func page(_ title: String) -> some View {
        navigationTitle(title).navigationBarTitleDisplayMode(.inline).scrollContentBackground(.hidden).background(Theme.paper)
    }
}

/// A button that waits for something, says that it does, and shows what went wrong under it.
struct WorkButton: View {
    let title: String
    var glyph: String?
    var isMain = false
    let work: () async throws -> Void

    @State private var isWorking = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                isWorking = true
                problem = nil
                Task {
                    do { try await work() } catch is CancellationError {} catch { problem = error.localizedDescription }
                    isWorking = false
                }
            } label: {
                HStack(spacing: glyph == nil ? 10 : 12) {
                    if let glyph { Glyph(id: glyph, name: title) }
                    Text(title).fontWeight(isMain ? .bold : .regular)
                    if isWorking { ProgressView().tint(isMain ? Theme.paper : Theme.ink) }
                }
                .frame(maxWidth: .infinity, minHeight: isMain ? 52 : 28, alignment: isMain ? .center : .leading)
                .contentShape(.rect)
            }
            .buttonStyle(Slab(isFilled: isMain))
            .disabled(isWorking)
            if let problem { Text(problem).font(.footnote).foregroundStyle(Theme.bad).fixedSize(horizontal: false, vertical: true).padding(.horizontal, isMain ? 16 : 0) }
        }
        .listRowInsets(isMain ? EdgeInsets() : nil)
        .listRowBackground(isMain ? Color.clear : Theme.sheet)
    }
}

/// The one thing to do on a page.
struct Slab: ButtonStyle {
    var isFilled = true
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isFilled ? Theme.paper : Theme.ink)
            .background(isFilled ? AnyShapeStyle(Theme.ink) : AnyShapeStyle(.clear), in: .rect(cornerRadius: Theme.panel, style: .continuous))
            .opacity(configuration.isPressed ? 0.7 : isEnabled ? 1 : 0.35)
    }
}

// MARK: Threads

private struct ThreadsView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var hits: [ThreadStore.Hit] = []
    @State private var deleting: ThreadInfo?
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let workspace = app.workspace
        let waiting = workspace.threads.filter { workspace.active[$0.id]?.waiting?.isEmpty == false }
        let running = workspace.threads.filter { info in workspace.active[info.id].map { $0.waiting?.isEmpty != false && $0.run != nil } ?? false }
        List {
            if query.isEmpty {
                if !waiting.isEmpty { Section("Approvals") { rows(waiting) } }
                if !running.isEmpty { Section("Running") { rows(running) } }
                Section { rows(workspace.threads.filter { info in !waiting.contains { $0.id == info.id } && !running.contains { $0.id == info.id } }) }
            } else {
                ForEach(hits) { hit in row(hit.thread, excerpt: hit.excerpt) }
            }
        }
        .overlay {
            if query.isEmpty, workspace.threads.isEmpty { ContentUnavailableView("No threads yet", systemImage: "text.bubble", description: Text("What you ask is kept here, on this iPhone.")) }
            if !query.isEmpty, hits.isEmpty { ContentUnavailableView.search(text: query) }
        }
        .page("Threads")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search")
        .onChange(of: query) { hits = workspace.search(query) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { NavigationLink { SettingsView() } label: { Label("Settings", systemImage: "gearshape") } }
        }
        .task { await workspace.refresh() }
        .refreshable { await workspace.refresh() }
        .confirmationDialog(
            "Delete this thread?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting
        ) { info in
            Button("Delete", role: .destructive) { workspace.delete(info.id) }
        } message: { info in
            Text(host(of: info).map { "It is deleted on this iPhone and on \($0)." } ?? "It is only on this iPhone.")
        }
    }

    private func host(of info: ThreadInfo) -> String? {
        guard case .agent(let route)? = info.route else { return nil }
        return app.connections.host(route.host)?.name
    }

    private func rows(_ threads: [ThreadInfo]) -> some View { ForEach(threads) { row($0, excerpt: "") } }

    private func row(_ info: ThreadInfo, excerpt: String) -> some View {
        Button {
            NextFrame.after { app.workspace.measurements.record(.open, $0) }
            app.workspace.select(info.id)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Glyph(id: info.route?.glyph ?? "", name: info.route.map { app.workspace.label(of: $0).name } ?? "D", size: 18).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(info.title.isEmpty ? "New thread" : info.title).lineLimit(type.isAccessibilitySize ? 3 : 1).fontWeight(info.id == app.workspace.current.id ? .semibold : .regular)
                    Text(excerpt.isEmpty ? subtitle(info) : excerpt).font(.footnote).foregroundStyle(.secondary).lineLimit(excerpt.isEmpty ? 1 : 2)
                }
                Spacer(minLength: 4)
                // With very large text the name needs the whole width, and the newest thread is on top anyway.
                if !type.isAccessibilitySize {
                    Text(Self.age(info.updated)).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                        .accessibilityLabel(info.updated.formatted(.relative(presentation: .numeric)))
                }
            }
            .contentShape(.rect)
        }
        .foregroundStyle(Theme.ink)
        .listRowBackground(Theme.sheet)
        .swipeActions { Button("Delete", systemImage: "trash") { deleting = info }.tint(Theme.bad) }
    }

    /// "3m", "2h", "5d".
    private static func age(_ date: Date) -> String {
        let age = max(60, Date.now.timeIntervalSince(date))
        return Duration.seconds(age).formatted(.units(allowed: [.weeks, .days, .hours, .minutes], width: .narrow, maximumUnitCount: 1, fractionalPart: .hide(rounded: .down)))
    }

    private func subtitle(_ info: ThreadInfo) -> String {
        if let request = app.workspace.active[info.id]?.waiting?.first { return request.subject.isEmpty ? request.title : request.subject }
        return info.route.map { app.workspace.name(of: $0) } ?? "On this phone"
    }
}

// MARK: Run

/// What is known about one run, and nothing that isn't.
private struct RunView: View {
    let id: String
    @Environment(AppModel.self) private var app

    var body: some View {
        List {
            if let turn = app.workspace.current.turns.first(where: { $0.id == id })?.turn {
                Section {
                    fact("Answered by", turn.source)
                    fact("Status", Self.name(turn.status))
                    fact("Sent", turn.sent.formatted(date: .abbreviated, time: .standard))
                    if let first = turn.first { fact("First output", "\(first.formatted(.number.precision(.fractionLength(2)))) s") }
                    if let all = turn.duration { fact("Complete", "\(all.formatted(.number.precision(.fractionLength(2)))) s") }
                }
                if let usage = turn.usage {
                    Section("Tokens") {
                        if let output = usage.outputTokens { fact("Output", output.formatted()) }
                        if let used = usage.contextUsed { fact("Context", usage.contextSize.map { "\(used.formatted()) of \($0.formatted())" } ?? used.formatted()) }
                    }
                }
                Section { fact("Run", turn.id, isCode: true) }
                let trace = turn.parts.enumerated().filter { switch $0.element { case .tool, .decision: true; default: false } }
                if !trace.isEmpty {
                    Section("Trace") {
                        ForEach(trace, id: \.offset) { _, part in
                            switch part {
                            case .tool(let call): ToolRow(call: call)
                            case .decision(let title, let subject, let choice, _): DecisionView(title: title, subject: subject, choice: choice)
                            default: EmptyView()
                            }
                        }
                    }
                    .listRowBackground(Theme.sheet)
                }
            }
        }
        .page("Run")
    }

    private func fact(_ name: String, _ value: String, isCode: Bool = false) -> some View {
        LabeledContent(name) { Text(value).font(isCode ? .system(.footnote, design: .monospaced) : .body).textSelection(.enabled).multilineTextAlignment(.trailing) }
            .listRowBackground(Theme.sheet)
    }

    private static func name(_ status: Turn.Status) -> String {
        switch status {
        case .sending: "Sending"
        case .queued: "Queued"
        case .running: "Running"
        case .finished: "Complete"
        case .stopped: "Cancelled"
        case .failed: "Failed"
        case .unknown: "Result unknown"
        }
    }
}
