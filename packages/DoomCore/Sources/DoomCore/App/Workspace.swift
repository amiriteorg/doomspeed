import Foundation
import Observation

/// Everything the app knows, without its views.
@MainActor @Observable
public final class Workspace {
    public private(set) var threads: [ThreadInfo]
    public private(set) var current: ThreadModel!
    /// What the hosts said last about threads that are at work or wait for an answer.
    public private(set) var active: [String: HostSession] = [:]
    /// Something went wrong that belongs to no turn.
    public var problem: String?

    @ObservationIgnored public let store: ThreadStore
    @ObservationIgnored public let connections: Connections
    @ObservationIgnored public let measurements: Measurements
    @ObservationIgnored let engine = InstantEngine()
    @ObservationIgnored private let defaults: UserDefaults
    /// Asks the system for a little more time after the app was left. Returns what ends it.
    @ObservationIgnored let stayAwake: (@escaping @MainActor () -> Void) -> @MainActor () -> Void
    /// While the app isn't on the screen, no line to a host is opened, whatever still comes to its end.
    @ObservationIgnored private(set) var isPaused = false
    /// Threads with a run stay open when another one is looked at.
    @ObservationIgnored private var open: [String: ThreadModel] = [:]

    public init(
        store: ThreadStore, connections: Connections, measurements: Measurements = Measurements(), defaults: UserDefaults = .standard,
        stayAwake: @escaping (@escaping @MainActor () -> Void) -> @MainActor () -> Void = { _ in {} }
    ) {
        self.store = store
        self.connections = connections
        self.measurements = measurements
        self.defaults = defaults
        self.stayAwake = stayAwake
        threads = (try? store.threads()) ?? []
        untold = defaults.value([String: String].self, "untold") ?? [:]
        deleted = Set(untold.keys)
        if let id = defaults.string(forKey: "thread"), let info = try? store.thread(id) {
            current = model(for: info)
        } else {
            current = ThreadModel(workspace: self, route: lastRoute)
        }
        if let place = store.setAside { problem = "The history was damaged. The old file was kept as \(place.lastPathComponent)." }
    }

    // MARK: Threads

    /// The list has the newest ones only, so an older one is looked up.
    private func info(of id: String) -> ThreadInfo? { threads.first { $0.id == id } ?? (deleted.contains(id) ? nil : try? store.thread(id)) }

    private func model(for info: ThreadInfo) -> ThreadModel {
        if let known = open[info.id] { return known }
        return ThreadModel(workspace: self, info: info)
    }

    /// The route that was used last, if it is still there.
    private var lastRoute: Route? {
        if let last = defaults.value(Route.self, "route"), !isMissing(last) { return last }
        return connections.providers.first.map { .model(provider: $0.id, model: connections.model(nil, of: $0)?.id) }
    }

    public func isMissing(_ route: Route?) -> Bool {
        switch route {
        case nil: true
        case .model(let provider, _): connections.provider(provider) == nil
        case .agent(let route): connections.host(route.host) == nil
        }
    }

    public func startNew(_ route: Route? = nil) {
        guard !current.isEmpty || route != nil else { return }
        if current.isEmpty, let route { choose(route); return }
        show(ThreadModel(workspace: self, route: route ?? lastRoute))
    }

    public func select(_ id: String) {
        guard id != current.id, let info = info(of: id) else { return }
        show(model(for: info))
        current.follow()
    }

    private func show(_ next: ThreadModel) {
        let last: ThreadModel = current
        if last.isRunning {
            open[last.id] = last
            // Its run goes on without this phone. Only a model's answer arrives here and nowhere else.
            if case .agent = last.route { last.hangUp() }
        } else {
            last.close()
            open[last.id] = nil
        }
        current = next
        defaults.set(next.isEmpty ? nil : next.id, forKey: "thread")
    }

    /// Chooses who answers. In a thread that belongs to an agent, this starts a new one.
    public func choose(_ route: Route) {
        defaults.set(value: route, "route")
        if current.isBound || current.isRunning {
            let draft = current.draft
            current.draft = ""
            show(ThreadModel(workspace: self, route: route))
            current.draft = draft
        } else {
            current.use(route)
        }
    }

    public func adjust(_ change: (inout AgentRoute) -> Void) {
        current.adjust(change)
        if let route = current.route { defaults.set(value: route, "route") }
    }

    func changed(_ thread: ThreadModel) {
        guard !deleted.contains(thread.id) else { return }
        threads.removeAll { $0.id == thread.id }
        threads.insert(thread.info, at: threads.firstIndex { $0.updated <= thread.info.updated } ?? threads.endIndex)
        if thread === current { defaults.set(thread.id, forKey: "thread") }
        if let known = open[thread.id], known !== current, !known.isRunning { open[thread.id] = nil }
    }

    @ObservationIgnored private var deleted: Set<String>
    /// Threads that are deleted here while their host doesn't know it yet, each with its host.
    @ObservationIgnored private var untold: [String: String] { didSet { defaults.set(value: untold, "untold") } }

    /// Deletes a thread here and on its host.
    public func delete(_ id: String) {
        guard let info = info(of: id) else { return }
        deleted.insert(id)
        threads.removeAll { $0.id == id }
        active[id] = nil
        if current.id == id { show(ThreadModel(workspace: self, route: lastRoute)) }
        open[id]?.stop()
        open[id] = nil
        guard case .agent(let route) = info.route, let host = connections.client(for: route.host) else { return store.delete(id) }
        untold[id] = route.host
        store.delete(id)
        Task {
            do { try await tellDeleted(id, host) } catch { problem = "Deleted on this phone. \(host.name) couldn’t be told yet: \(error.localizedDescription)" }
        }
    }

    private func tellDeleted(_ id: String, _ host: HostClient) async throws {
        do { try await host.delete(id) } catch let problem as Problem where problem.status == 404 {}
        untold[id] = nil
    }

    public func search(_ text: String) -> [ThreadStore.Hit] { (try? store.search(text)) ?? [] }

    // MARK: Hosts

    /// Asks every host for its threads. Those that were started on another phone appear here too.
    public func refresh() async {
        async let all: Void = connections.refreshHosts() // threads don't wait for that
        for host in connections.hosts {
            guard let client = connections.client(for: host.id) else { continue }
            for (id, place) in untold where place == host.id { try? await tellDeleted(id, client) }
            guard let sessions = try? await client.sessions() else { continue }
            for session in sessions where !deleted.contains(session.id) {
                active[session.id] = session.run == nil && session.waiting?.isEmpty != false ? nil : session
                // One that has no prompt yet was only opened by a phone that is being typed on.
                guard let title = session.title, !title.isEmpty, self.info(of: session.id) == nil else { continue }
                var info = ThreadInfo(
                    id: session.id, title: title,
                    route: .agent(AgentRoute(host: host.id, worker: session.worker, agent: session.agent, folder: session.folder, model: session.model, access: session.access)),
                    created: Date(timeIntervalSince1970: Double(session.created) / 1000)
                )
                info.updated = Date(timeIntervalSince1970: Double(session.updated) / 1000)
                store.save(info)
                threads.insert(info, at: threads.firstIndex { $0.updated <= info.updated } ?? threads.endIndex)
            }
        }
        await all
    }

    /// The app is on the screen again.
    public func resume() {
        isPaused = false
        current.reconnect()
        Task { await refresh() }
    }

    /// The app was left. Everything that isn't stored yet is stored, and lines to hosts are closed.
    public func pause() {
        isPaused = true
        for thread in Array(open.values) + [current!] {
            if case .agent = thread.route { thread.hangUp() }
            thread.save()
        }
        store.settle()
    }

    // MARK: Words

    /// Who answers, and where that is.
    public func label(of route: Route, session: SessionInfo = SessionInfo()) -> (name: String, place: String) {
        switch route {
        case .model(let provider, let model):
            guard let known = connections.provider(provider) else { return (model ?? "Model", provider) }
            return (connections.model(model, of: known)?.name ?? model ?? "Model", known.name)
        case .agent(let route):
            let agent = connections.agent(route)?.name ?? route.agent
            // The agent's own default isn't news.
            let model = (route.model ?? session.current).flatMap { id in id == "default" ? nil : session.models.first { $0.id == id }?.name ?? route.model }
            return ([agent, model].compactMap(\.self).joined(separator: ", "), route.worker)
        }
    }

    /// The same as every turn says it.
    public func name(of route: Route, session: SessionInfo = SessionInfo()) -> String {
        let label = label(of: route, session: session)
        return "\(label.name), \(label.place)"
    }

    func report(_ error: any Error) { if !(error is CancellationError) { problem = error.localizedDescription } }
}
