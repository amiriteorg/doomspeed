import DoomCore
import SwiftUI

/// The thread. Everything else in the app is a sheet over it.
struct ChatView: View {
    let thread: ThreadModel

    @State private var isAtEnd = true
    @State private var position = ScrollPosition(edge: .bottom)

    /// The answer to a question that is still being typed is an entry too. Its id stays when it is sent.
    private struct Entry: Identifiable {
        let id: String
        let turn: TurnModel?
    }

    private var draftInstant: Instant? { thread.isRunning ? nil : thread.reading?.instant }

    private var entries: [Entry] {
        thread.turns.map { Entry(id: $0.id, turn: $0) } + (draftInstant == nil ? [] : [Entry(id: thread.draftID, turn: nil)])
    }

    var body: some View {
        GeometryReader { window in
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    list(entries)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: window.size.height)
            }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .scrollDismissesKeyboard(.interactively)
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: Edges.self) { geometry in
                Edges(top: geometry.contentOffset.y + geometry.contentInsets.top < 300, end: geometry.contentSize.height + geometry.contentInsets.bottom - geometry.visibleRect.maxY < 60)
            } action: { _, edges in
                isAtEnd = edges.end
                if edges.top, thread.hasEarlier { thread.loadEarlier() }
            }
        }
        .id(thread.id)
        // The ground of an empty thread. It is gone with the first letter.
        .background { if thread.isEmpty, thread.draft.isEmpty { Image(decorative: "Engraving").resizable().scaledToFit().padding(.horizontal, 10) } }
        .overlay(alignment: .bottomTrailing) {
            if !isAtEnd, !thread.isEmpty {
                Button { position.scrollTo(edge: .bottom) } label: {
                    Image(systemName: "arrow.down").font(.system(size: 15, weight: .semibold)).frame(width: 44, height: 44).contentShape(.circle)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .padding(.trailing, 14).padding(.bottom, 12)
                .accessibilityLabel("Go to the end")
            }
        }
        .safeAreaBar(edge: .top, spacing: 0) { TopBar(thread: thread) }
        .safeAreaBar(edge: .bottom, spacing: 0) { Composer(thread: thread) }
        .background { Theme.paper.ignoresSafeArea() }
    }

    private func list(_ entries: [Entry]) -> some View {
        // Each part of an answer is a row of its own, with its distance to the one above. A long answer costs only what is seen of it.
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(entries) { entry in
                EntryView(turn: entry.turn, draft: entry.turn == nil ? draftInstant : nil, isFirst: entry.id == entries.first?.id, isLast: entry.id == thread.turns.last?.id, thread: thread)
            }
        }
    }

    private struct Edges: Equatable { let top, end: Bool }
}

/// Where the thread goes, and the two ways to another one.
private struct TopBar: View {
    let thread: ThreadModel
    @Environment(AppModel.self) private var app

    var body: some View {
        let waits = app.workspace.active.values.contains { $0.waiting?.isEmpty == false && $0.id != thread.id }
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button { app.sheet = .threads } label: { BarSymbol(name: "line.3.horizontal") }
                    .overlay(alignment: .topTrailing) { if waits { Circle().fill(Theme.light).frame(width: 10, height: 10).offset(x: -2, y: 2).accessibilityHidden(true) } }
                    .accessibilityLabel(waits ? "Threads. An approval is waiting." : "Threads")
                Spacer(minLength: 0)
                Button { app.sheet = .route } label: { route }
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .accessibilityIdentifier("route")
                Spacer(minLength: 0)
                if thread.isEmpty { Color.clear.frame(width: 44, height: 44) } else {
                    Button { app.workspace.startNew() } label: { BarSymbol(name: "square.and.pencil") }.accessibilityLabel("New thread")
                }
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    @ViewBuilder private var route: some View {
        let isMissing = app.workspace.isMissing(thread.route)
        HStack(spacing: 9) {
            if let route = thread.route {
                let label = app.workspace.label(of: route, session: thread.session)
                Glyph(id: route.glyph, name: label.name, size: 16)
                VStack(alignment: .leading, spacing: 0) {
                    Text(label.name).font(.subheadline.weight(.semibold))
                    Text(isMissing ? "Not connected" : detail(route, label.place)).font(.caption2).foregroundStyle(isMissing ? AnyShapeStyle(Theme.bad) : AnyShapeStyle(.secondary))
                }
                .lineLimit(1)
            } else {
                Text(app.connections.isEmpty ? "Connect a model or agent" : "Choose a model or agent").font(.subheadline.weight(.semibold))
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
        .contentShape(.capsule)
    }

    private func detail(_ route: Route, _ place: String) -> String {
        guard case .agent(let agent) = route else { return place }
        return [place, agent.folder.flatMap { $0.split(separator: "/").last.map(String.init) }].compactMap(\.self).joined(separator: ", ")
    }
}

private struct BarSymbol: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 17, weight: .medium))
            .frame(width: 44, height: 44)
            .contentShape(.circle)
            .glassEffect(.regular.interactive(), in: .circle)
    }
}

extension Route {
    /// Which of the small dotted pictures stands for it.
    var glyph: String { switch self { case .model(let provider, _): provider; case .agent(let agent): agent.agent } }
}
