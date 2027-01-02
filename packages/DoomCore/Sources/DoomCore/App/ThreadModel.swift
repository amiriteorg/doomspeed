import Foundation
import Observation

/// One turn on the screen. Only the views of the turn that changes are laid out again while an answer arrives.
@MainActor @Observable
public final class TurnModel: Identifiable {
    public fileprivate(set) var turn: Turn
    public nonisolated let id: String
    /// Never changes, so a list of turns can look at it without being drawn again for every word.
    public nonisolated let isInstant: Bool

    init(_ turn: Turn) {
        self.turn = turn
        id = turn.id
        isInstant = turn.instant != nil
    }
}

/// A thread that is open.
@MainActor @Observable
public final class ThreadModel: Identifiable {
    /// The line to the host. Nothing is claimed about a run while it is down.
    public enum Line: Equatable {
        /// The phone talks to the model itself, or nothing was sent yet.
        case none
        case connecting
        case live(workerIsOnline: Bool)
        case lost(Problem)
        /// Trying again won't help.
        case refused(Problem)
    }

    public nonisolated let id: String
    public private(set) var turns: [TurnModel] = []
    public private(set) var title: String
    public private(set) var route: Route?
    public private(set) var line = Line.none
    public private(set) var session = SessionInfo()
    public private(set) var agentIsReady = false
    /// Why the agent can't start.
    public private(set) var agentProblem: String?
    public private(set) var isRunning = false
    public private(set) var approvals: [Approval] = []
    /// Prompts that wait until the run is over. They stay on this phone until then.
    public private(set) var queue: [String] = [] { didSet { thread.info.queue = queue.isEmpty ? nil : queue } }
    /// Whether there are older turns that aren't loaded.
    public private(set) var hasEarlier = false
    /// The person asked to stop, and the agent hasn't confirmed it yet.
    public private(set) var isStopping = false
    /// Approvals whose answer is on its way.
    public private(set) var deciding: Set<String> = []

    /// When the last word of the current run arrived. Not observed: a view that shows how long ago it was has a clock.
    @ObservationIgnored public private(set) var heard = Date()

    /// The question being typed. It keeps this id when it is sent, so its card stays where it is.
    public private(set) var draftID = ThreadInfo.newID()
    public var draft: String {
        get { written }
        set {
            guard newValue != written else { return }
            given += 1
            type(newValue)
        }
    }
    /// Not observed: a view that looked at it would be laid out again for every key, with everything around it. These say what
    /// a view needs to know.
    @ObservationIgnored private var written = ""
    public private(set) var hasDraft = false
    /// Whether there is something to send.
    public private(set) var hasWords = false
    /// Counts the drafts that didn't come from the field. It has to show those, and what is typed is already on it.
    public private(set) var given = 0
    public private(set) var reading: Reading?

    /// The truth. What is above is a copy of what changed in it.
    @ObservationIgnored private var thread: Conversation
    /// Where the first loaded turn is in the whole thread.
    @ObservationIgnored private var offset = 0
    /// Turns that changed since they were stored.
    @ObservationIgnored private var unsaved: Set<String> = []
    @ObservationIgnored private var lastSaved = ContinuousClock.now
    @ObservationIgnored private var isStored: Bool
    @ObservationIgnored private var savesDraft: Task<Void, Never>?

    /// They know each other for good: the workspace lives as long as the app.
    @ObservationIgnored private let workspace: Workspace
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var answering: Task<Void, Never>?
    /// The prompt that is on its way to the host.
    @ObservationIgnored private var delivering: String?
    /// The last change of the model or the access that is on its way to the host.
    @ObservationIgnored private var adjusting: Task<Void, Never>?
    @ObservationIgnored private var warmedUp: Route?

    init(workspace: Workspace, route: Route?) {
        self.workspace = workspace
        thread = Conversation(info: ThreadInfo(route: route, created: Date()))
        id = thread.info.id
        title = ""
        self.route = route
        isStored = false
    }

    /// Opens what is stored. The last turns are enough for the first screen.
    init(workspace: Workspace, info: ThreadInfo) {
        self.workspace = workspace
        let stored = (try? workspace.store.turns(of: info.id, limit: 12)) ?? (turns: [], position: 0)
        thread = Conversation(info: info, turns: stored.turns)
        offset = stored.position
        id = info.id
        title = info.title
        route = info.route
        isStored = true
        hasEarlier = offset > 0
        turns = thread.turns.map(TurnModel.init)
        publish()
        written = info.draft
        (hasDraft, hasWords) = (!draft.isEmpty, !draft.allSatisfy(\.isWhitespace))
        queue = info.queue ?? []
        reading = draft.isEmpty ? nil : workspace.engine.read(draft)
        // Whether an agent has worked here decides what may be changed, and it can be long ago.
        if case .agent = info.route { while hasEarlier, turns.allSatisfy(\.isInstant) { loadEarlier(200) } }
        if case .model = info.route, let last = thread.turns.last, !last.status.isOver {
            // The app was ended while the answer arrived. Whether the model got to the end can't be known.
            end(last.id, .unknown)
        } else if !isRunning {
            returnQueue()
        }
    }

    public var isEmpty: Bool { turns.isEmpty }
    public var info: ThreadInfo { thread.info }
    /// Once an agent has worked here, another one can't go on with its session. A thread that has a title but no turns yet
    /// is one from another phone.
    public var isBound: Bool { if case .agent = route { turns.isEmpty ? !title.isEmpty : turns.contains { !$0.isInstant } } else { false } }

    private var agent: AgentRoute? { if case .agent(let route) = route { route } else { nil } }
    private var host: HostClient? { if case .agent(let route) = route { workspace.connections.client(for: route.host) } else { nil } }

    // MARK: Typing

    /// What the person types into the field.
    public func type(_ text: String) {
        written = text
        if hasDraft == draft.isEmpty { hasDraft.toggle() }
        if hasWords == draft.allSatisfy(\.isWhitespace) { hasWords.toggle() }
        workspace.measurements.measure(.instant) {
            let new = workspace.engine.read(draft)
            if new != reading { reading = new }
        }
        thread.info.draft = draft
        if !draft.isEmpty { warmUp() }
        savesDraft?.cancel()
        guard isStored else { return }
        savesDraft = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { self?.save() }
        }
    }

    /// Gets the model's connection or the agent ready while the prompt is still being written. Nothing that was typed is
    /// sent.
    private func warmUp() {
        guard let route, warmedUp != route else { return }
        warmedUp = route
        switch route {
        case .model(let provider, _): Task { await workspace.connections.warmUp(provider) }
        case .agent(let agent):
            guard let host else { return }
            Task { [weak self, id] in
                guard (try? await host.open(id, agent)) != nil else { self?.warmedUp = nil; return }
                self?.follow()
            }
        }
    }

    public enum Way { case best, model }

    /// Keeps an answer that is already complete on the phone. `.model` asks the model or agent regardless.
    public func submit(_ way: Way = .best) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if way == .best, let instant = reading?.instant, instant.isComplete, !isRunning {
            add(Turn(id: draftID, prompt: text, instant: instant.kept(at: Date()), source: "On this phone", sent: Date()))
        } else if isRunning {
            queue.append(text)
            clearDraft()
            save()
        } else {
            send(text, as: draftID)
        }
    }

    /// Whether sending would keep the answer on the phone instead of asking anyone.
    public var keepsInstant: Bool { reading?.instant.isComplete == true && !isRunning }

    private func clearDraft() {
        draftID = ThreadInfo.newID()
        draft = ""
        reading = nil
    }

    private func add(_ turn: Turn) {
        if thread.info.title.isEmpty { thread.info.title = Conversation.title(for: turn.prompt) }
        thread.info.updated = Date()
        thread.turns.append(turn)
        turns.append(TurnModel(turn))
        clearDraft()
        unsaved.insert(turn.id)
        heard = Date()
        publish()
        save()
        workspace.changed(self)
    }

    public func removeFromQueue(at index: Int) { 
        guard queue.indices.contains(index) else { return }
        queue.remove(at: index)
        save()
    }

    /// What was waiting goes back to the person who wrote it.
    private func returnQueue() {
        guard !queue.isEmpty else { return }
        draft = (queue + [draft]).filter { !$0.isEmpty }.joined(separator: "\n\n")
        queue = []
        save()
    }

    // MARK: Sending

    /// The fastest screen shows 120 pictures in a second. Laying out more than that is work that nobody sees, so what comes
    /// in between is shown together.
    private static let picture = Duration.seconds(1) / 120

    private func send(_ text: String, as run: String) {
        guard let route else { return }
        // A model has no memory of its own and is told the whole thread each time.
        if case .model = route { while offset > 0 { loadEarlier(1000) } }
        let history = thread.history
        add(Turn(id: run, prompt: text, source: workspace.name(of: route, session: session), sent: Date()))
        switch route {
        case .model(let provider, let model): ask(run, history + [Message(.user, text)], provider, model)
        case .agent(let route): deliver(run, text, route)
        }
    }

    private func ask(_ run: String, _ messages: [Message], _ provider: String, _ model: String?) {
        let connections = workspace.connections
        // The rest of an answer often fits into the few seconds that the system allows after the app was left.
        let release = workspace.stayAwake { [weak self] in
            self?.end(run, .failed("The app was in the background for too long. This answer isn’t complete."))
            self?.answering?.cancel()
        }
        answering = Task { [weak self] in
            defer { release() }
            do {
                guard let provider = connections.provider(provider) else { throw Problem("This provider isn’t connected anymore. Choose another model.") }
                guard let model = connections.model(model, of: provider) else { throw Problem("Choose a model first.") }
                var key = try await connections.key(for: provider), isFirst = true
                self?.change(run) { $0.status = .queued }
                while true {
                    do {
                        for try await events in connections.client.answer(messages, from: model, of: provider, key: key).every(Self.picture) {
                            self?.take(events, for: run)
                        }
                        try Task.checkCancellation()
                        break
                    } catch let problem as Problem where problem.status == 401 && isFirst && provider == .chatGPT {
                        // The token was refused before the model saw anything, so asking again doesn't cost twice.
                        isFirst = false
                        key = try await connections.key(for: provider, after: key)
                    }
                }
                self?.end(run, .finished)
            } catch is CancellationError {
                self?.end(run, .stopped)
            } catch {
                self?.end(run, .failed(error.localizedDescription), code: (error as? Problem)?.code)
            }
        }
    }

    private func take(_ events: [Event], for run: String) {
        workspace.measurements.measure(.apply) { change(run) { turn in for event in events { turn.apply(event, at: Date()) } } }
        saveNowAndThen()
    }

    /// Hands a prompt to the host. The host starts a run with the same id only once, so nothing here can start two.
    private func deliver(_ run: String, _ text: String, _ route: AgentRoute) {
        guard let host else { return end(run, .failed("This phone isn’t paired with the host anymore.")) }
        delivering = run
        answering = Task { [weak self, id, adjusting] in
            do {
                // An older choice may not arrive after the prompt.
                await adjusting?.value
                try await host.open(id, route)
                // The model is the one that this turn names. Less access counts from the moment it is chosen.
                var route = route
                if let now = self?.agent { route.access = now.access }
                try await host.run(run, text, route, in: id)
                guard let self else { return }
                // The host has it now. Its journal says the same in a moment.
                delivering = nil
                change(run) { if $0.status == .sending { $0.status = .queued } }
                save()
                follow()
            } catch {
                guard let self else { return }
                delivering = nil
                if error is CancellationError { return end(run, .stopped) }
                if let problem = error as? Problem, let status = problem.status, status < 500 { return end(run, .failed(problem.message)) }
                // It may have arrived although the answer to it didn't. The journal tells, on a line that starts after this.
                reconnect()
            }
        }
    }

    /// Asks the last prompt again, as a new run. Only a person decides that.
    public func sendAgain() {
        guard let last = thread.turns.last, last.status.isOver, last.instant == nil, route != nil else { return }
        send(last.prompt, as: ThreadInfo.newID())
    }

    public func stop() {
        guard let last = thread.turns.last, !last.status.isOver, !isStopping else { return }
        returnQueue()
        guard case .agent = route else { answering?.cancel(); return }
        guard let host else { return end(last.id, .unknown) }
        if last.status == .sending {
            // If it did get there, the journal shows it again.
            answering?.cancel()
            end(last.id, .stopped)
            Task { [id] in try? await host.cancel(id) }
            return
        }
        isStopping = true
        Task { [weak self, id] in
            do { try await host.cancel(id) } catch {
                self?.isStopping = false
                self?.workspace.report(error)
            }
        }
    }

    public func answer(_ request: Approval, with option: Approval.Option, secret: String? = nil) {
        guard let host, !deciding.contains(request.id) else { return }
        deciding.insert(request.id)
        Task { [weak self, id] in
            do { try await host.answer(request.id, with: option.id, secret: secret, in: id) } catch {
                self?.deciding.remove(request.id)
                self?.workspace.report(error)
            }
        }
    }

    // MARK: The host

    /// Reads the host's journal from where this phone is, and then what is added to it.
    public func follow() {
        guard following == nil, !workspace.isPaused, let host else { return }
        line = .connecting
        following = Task { [weak self, id, start = thread.info.synced] in
            var end: Problem?
            do {
                for try await signals in host.follow(id, after: start).every(Self.picture) {
                    guard let self, !Task.isCancelled else { return }
                    take(signals)
                }
            } catch { end = error as? Problem }
            guard let self, !Task.isCancelled, let end else { return }
            following = nil
            line = .refused(end)
            // The host has never heard of a thread whose first prompt didn't get there.
            if end.status == 404, thread.info.synced == 0 {
                line = .none
                settleUnsent()
            }
        }
    }

    /// Nothing is lost by hanging up: the journal is on the host.
    public func hangUp() {
        following?.cancel()
        following = nil
        if case .live = line { line = .connecting }
    }

    public func reconnect() {
        hangUp()
        follow()
    }

    private func take(_ signals: [HostClient.Signal]) {
        guard let route else { return }
        var changed: Set<Int> = [], known = false, isMissingSome = false
        workspace.measurements.measure(.apply) {
            signals: for signal in signals {
                switch signal {
                case .entry(let entry):
                    known = true
                    switch thread.apply(entry, source: workspace.name(of: route, session: thread.session)) {
                    case .applied(let index?): changed.insert(index)
                    case .applied(nil), .known: break
                    case .gap:
                        isMissingSome = true
                        break signals
                    }
                case .live(_, let online):
                    line = .live(workerIsOnline: online)
                    settleUnsent()
                case .lost(let problem): line = .lost(problem)
                }
            }
            for index in changed.sorted() { show(index) }
            publish()
        }
        // What came before the gap is kept, and the line is asked for what follows it.
        if isMissingSome { reconnect() }
        // The next run can have begun in the same moment.
        let over = changed.map { thread.turns[$0] }.filter(\.status.isOver), ends = over.map(\.status)
        if !ends.isEmpty {
            // It can have ended long ago, and only be read now.
            thread.info.updated = over.reduce(thread.info.updated) { max($0, $1.sent + ($1.duration ?? 0)) }
            save()
            workspace.changed(self)
            runsAreOver(ends)
        } else if known {
            saveNowAndThen()
        }
        sendNext()
    }

    /// The host has sent everything it ever got, and this prompt isn't in it.
    private func settleUnsent() {
        for turn in thread.turns where turn.status == .sending && turn.id != delivering { end(turn.id, .failed("This wasn’t sent.")) }
    }

    // MARK: Changes

    private func change(_ run: String, _ change: (inout Turn) -> Void) {
        guard let index = thread.turns.lastIndex(where: { $0.id == run }) else { return }
        change(&thread.turns[index])
        show(index)
        publish()
    }

    private func show(_ index: Int) {
        let turn = thread.turns[index]
        unsaved.insert(turn.id)
        heard = Date()
        if index < turns.count { turns[index].turn = turn } else { turns.append(TurnModel(turn)) }
    }

    /// Everything here is looked at by more than one view, so it is only set when it is something new.
    private func publish() {
        let last = thread.turns.last, isBusy = last.map { !$0.status.isOver } ?? false
        if isRunning != isBusy { isRunning = isBusy }
        if approvals != last?.approvals ?? [] {
            approvals = last?.approvals ?? []
            deciding.formIntersection(approvals.map(\.id))
        }
        if agentIsReady != thread.agentIsReady { agentIsReady = thread.agentIsReady }
        if title != thread.info.title { title = thread.info.title }
        if session != thread.session { session = thread.session }
        if agentProblem != thread.problem { agentProblem = thread.problem }
        if route != thread.info.route { route = thread.info.route }
    }

    /// Why the last run failed, if the provider named it. Some reasons have a way out that the app can offer.
    public private(set) var failure: String?

    private func end(_ run: String, _ status: Turn.Status, code: String? = nil) {
        guard let index = thread.turns.lastIndex(where: { $0.id == run }), !thread.turns[index].status.isOver else { return }
        failure = code
        change(run) { $0.end(status, at: Date()) }
        save()
        workspace.changed(self)
        runsAreOver([thread.turns[index].status])
        sendNext()
    }

    private func runsAreOver(_ ends: [Turn.Status]) {
        isStopping = false
        // After a failure the next one would most likely fail the same way.
        if ends.contains(where: { $0 != .finished }) { returnQueue() }
    }

    private func sendNext() {
        guard !queue.isEmpty, !thread.isBusy else { return }
        // Until the host has told everything, another phone's run can be under way.
        if case .agent = route { guard case .live = line else { return } }
        // Sending stores the turn and the shorter queue at once. In two steps it could get lost or be sent twice.
        let typed = draft, next = queue.removeFirst()
        send(next, as: ThreadInfo.newID())
        draft = typed
    }

    // MARK: Storing

    /// Stores how far the thread is, always together with every turn that changed.
    public func save() {
        guard isStored || !thread.turns.isEmpty else { return }
        isStored = true
        lastSaved = .now
        let changed = thread.turns.indices.filter { unsaved.contains(thread.turns[$0].id) }
        workspace.store.save(thread.info, Dictionary(uniqueKeysWithValues: changed.map { (offset + $0, thread.turns[$0]) }))
        unsaved = []
    }

    /// If the app is ended in the middle, at most a second of an answer is missing, and a host still has that.
    private func saveNowAndThen() { if .now - lastSaved > .seconds(1) { save() } }

    public func loadEarlier(_ limit: Int = 40) {
        guard offset > 0, let more = try? workspace.store.turns(of: id, before: offset, limit: limit), !more.turns.isEmpty else { offset = 0; hasEarlier = false; return }
        offset = more.position
        thread.turns = more.turns + thread.turns
        turns = more.turns.map(TurnModel.init) + turns
        hasEarlier = offset > 0
    }

    // MARK: Choices

    /// Chooses who answers next. An agent that has worked here stays.
    public func use(_ new: Route) {
        guard new != route, !isBound, !isRunning else { return }
        leaveUnused()
        hangUp()
        line = .none
        thread.info.route = new
        thread.info.synced = 0
        thread.session = SessionInfo()
        thread.problem = nil
        warmedUp = nil
        publish()
        if isStored { save() }
    }

    /// Changes the model or the access of the agent.
    public func adjust(_ change: (inout AgentRoute) -> Void) {
        guard case .agent(let old) = route else { return }
        var new = old
        change(&new)
        guard new != old else { return }
        thread.info.route = .agent(new)
        publish()
        if isStored { save() }
        // Before the first prompt there is nothing to tell: it takes along what is chosen by then.
        guard isBound, let host else { return }
        // One after the other, and after a prompt that is on its way. Each one says what is chosen when it leaves.
        adjusting = Task { [weak self, id, adjusting, answering] in
            await adjusting?.value
            await answering?.value
            guard let now = self?.agent else { return }
            do { try await host.change(id, model: now.model, access: now.access) } catch let problem as Problem where problem.status == 404 {
                // The host never got a prompt of this thread. The next one says it.
            } catch { self?.workspace.report(error) }
        }
    }

    /// A session that was only opened to be ready doesn't stay on the host.
    private func leaveUnused() {
        guard case .agent? = warmedUp, !isBound, let host else { return }
        warmedUp = nil
        Task { [id] in try? await host.delete(id) }
    }

    func close() {
        savesDraft?.cancel()
        hangUp()
        leaveUnused()
        save()
    }
}
