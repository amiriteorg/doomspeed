import DoomCore
import SwiftUI

/// The thread. Everything else in the app is a sheet over it.
struct ChatView: View {
    let thread: ThreadModel

    var body: some View {
        ThreadView(thread: thread)
            .id(thread.id)
            // The ground of an empty thread. It is gone with the first letter.
            .background { if thread.isEmpty, !thread.hasDraft { Image(decorative: "Engraving").resizable().scaledToFit().padding(.horizontal, 10) } }
            .safeAreaBar(edge: .top, spacing: 0) { TopBar(thread: thread) }
            .safeAreaBar(edge: .bottom, spacing: 0) { Composer(thread: thread) }
            .background { Theme.paper.ignoresSafeArea() }
    }
}

/// Only the rows near the screen are built, and those really are. A lazy stack guesses how high the others are, and with a long
/// table among them it opened the thread beyond its end, where nothing is.
private struct ThreadView: View {
    let thread: ThreadModel

    /// The first row that is built.
    @State private var start: Row.ID?
    @State private var isAtEnd = true
    @State private var isNearTop = false
    @State private var hold = Hold()
    @State private var position = ScrollPosition(edge: .bottom)

    /// The answer to a question that is still being typed is an entry too. Its id stays when it is sent.
    private struct Entry: Identifiable {
        let id: String
        let turn: TurnModel?
    }

    private var draftInstant: Instant? { thread.isRunning ? nil : thread.reading?.instant }

    private func entries(from start: Row.ID?) -> [Entry] {
        let first = thread.turns.firstIndex { $0.id == start?.turn } ?? 0
        return thread.turns[first...].map { Entry(id: $0.id, turn: $0) } + (draftInstant == nil ? [] : [Entry(id: thread.draftID, turn: nil)])
    }

    /// About one screen. More follows when the first one is there.
    private static let screen = 900.0

    var body: some View {
        let start = start ?? thread.start(reaching: Self.screen)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(entries(from: start)) { entry in
                    EntryView(turn: entry.turn, draft: entry.turn == nil ? draftInstant : nil, start: start, isFirst: entry.id == (thread.turns.first?.id ?? thread.draftID), isLast: entry.id == thread.turns.last?.id, thread: thread)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background { HoldView(hold: hold) }
        }
        .modifier(Rests())
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom)
        // At the end the thread follows the answer. Further up, what is read stays where it is.
        .defaultScrollAnchor(isAtEnd ? .bottom : .top, for: .sizeChanges)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .scrollDismissesKeyboard(.interactively)
        .scrollIndicators(.hidden)
        .onScrollGeometryChange(for: Edges.self) { Edges($0) } action: { _, edges in
            (isAtEnd, isNearTop) = (edges.isAtEnd, edges.isNearTop)
            // What was added while the answer grew, or while somebody looked further up, isn't needed anymore.
            if edges.isAtEnd, edges.screens >= 4 { begin(with: thread.start(reaching: 2 * Self.screen)) }
        }
        .task(id: isNearTop) {
            // A row at a time, so that no frame has much to do.
            while isNearTop, !Task.isCancelled, let start = self.start, begin(with: thread.start(above: start)) { try? await Task.sleep(for: .seconds(1) / 60) }
        }
        .onChange(of: thread.turns.isEmpty, initial: true) { if self.start == nil { self.start = thread.start(reaching: Self.screen) } }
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
    }

    /// Returns whether that changes anything.
    @discardableResult private func begin(with row: Row.ID?) -> Bool {
        guard row != start else { return false }
        hold.isNeeded = true
        start = row
        return true
    }

    private struct Edges: Equatable {
        let isNearTop, isAtEnd: Bool
        let screens: Int

        init(_ scroll: ScrollGeometry) {
            isNearTop = scroll.contentOffset.y + scroll.contentInsets.top < screen
            isAtEnd = scroll.contentSize.height + scroll.contentInsets.bottom - scroll.visibleRect.maxY < 60
            screens = Int(scroll.contentSize.height / screen)
        }
    }
}

/// Keeps what is read in its place when rows come or go above it. SwiftUI's own anchor lets go of it while the thread moves.
private final class Hold {
    /// Whether the next change of the height is one above.
    var isNeeded = false
    private var height: NSKeyValueObservation?

    func take(_ scroll: UIScrollView) {
        height = scroll.observe(\.contentSize, options: [.old, .new]) { [weak self] scroll, change in
            MainActor.assumeIsolated {
                guard let self, self.isNeeded, let old = change.oldValue, let new = change.newValue, new.height != old.height else { return }
                self.isNeeded = false
                // Set like this, a flick goes on.
                scroll.contentOffset.y += new.height - old.height
            }
        }
    }
}

private struct HoldView: UIViewRepresentable {
    let hold: Hold

    final class Finder: UIView {
        var hold: Hold?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            var view = superview
            while let some = view, !(some is UIScrollView) { view = some.superview }
            if let scroll = view as? UIScrollView { hold?.take(scroll) }
        }
    }

    func makeUIView(context: Context) -> Finder {
        let view = Finder()
        view.isUserInteractionEnabled = false
        view.hold = hold
        return view
    }

    func updateUIView(_ view: Finder, context: Context) {}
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
                Glyph(id: route.glyph, name: label.name, size: 20)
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
        .padding(.vertical, 5)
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
    /// Whose mark stands for it.
    var glyph: String { switch self { case .model(let provider, _): provider; case .agent(let agent): agent.agent } }
}
