/// A part of a turn that the thread lays out on its own.
public struct Row: Sendable, Identifiable {
    /// Unique in the whole thread. A list leaves out what has an id that it has seen already.
    public struct ID: Sendable, Hashable {
        public let turn: String
        let part: Int
        var block = 0
    }

    public enum Content: Sendable {
        /// The question, and its answer if the phone had that itself.
        case prompt
        case plan([PlanStep])
        /// A passage of a few blocks. Finished ones are compared as a whole. `above` is the block in front of it.
        case words(ArraySlice<MarkdownBlock>, above: MarkdownBlock.Content?)
        case thought(String)
        /// Tools that ran right after each other.
        case tools([ToolCall])
        case notice(String)
        case decision(title: String, subject: String, choice: String)
        /// What is waited for.
        case waiting
        /// How it ended, who answered, and what can be done with it.
        case ending
    }

    public let id: ID
    public let content: Content
    /// How high it is, roughly. It only decides how many rows are worth building.
    let height: Double
}

extension Turn {
    private static let passage = 6

    /// From top to bottom. Only the last ones change while an answer arrives.
    public func rows(isLast: Bool) -> [Row] {
        var rows: [Row] = []
        func add(_ part: Int, _ height: Double, _ content: Row.Content, block: Int = 0) { rows.append(Row(id: Row.ID(turn: id, part: part, block: block), content: content, height: height)) }
        add(-2, 40 + Self.height(prompt, line: 34, letters: 24) + (instant == nil ? 0 : 300), .prompt)
        guard instant == nil else { return rows }
        // After the end, nobody works on a step anymore.
        let plan = status.isOver ? plan.map { $0.status == .active ? PlanStep($0.text, .pending) : $0 } : plan
        if !plan.isEmpty { add(-1, Double(plan.count) * 28 + 40, .plan(plan)) }
        var tools: (part: Int, calls: [ToolCall])?
        func addTools() {
            guard let group = tools else { return }
            add(group.part, 14 + (group.calls.count > 3 ? 46 : Double(group.calls.count) * 38), .tools(group.calls))
            tools = nil
        }
        for (index, part) in parts.enumerated() {
            if case .tool(let call) = part { tools = (tools?.part ?? index, (tools?.calls ?? []) + [call]); continue }
            // What was approved once is in the line of the step itself.
            if case .decision(_, _, _, role: .allow) = part { continue }
            addTools()
            switch part {
            case .text(let text):
                let blocks = text.blocks
                for start in stride(from: 0, to: blocks.count, by: Self.passage) {
                    let some = blocks[start..<min(start + Self.passage, blocks.count)]
                    add(index, some.reduce(0) { $0 + Self.height($1.content) }, .words(some, above: start == 0 ? nil : blocks[start - 1].content), block: start)
                }
            case .thought(let text): add(index, 46, .thought(text))
            case .notice(let text): add(index, 14 + Self.height(text, line: 20, letters: 48), .notice(text))
            case .decision(let title, let subject, let choice, _): add(index, 60, .decision(title: title, subject: subject, choice: choice))
            case .tool: break
            }
        }
        addTools()
        if isLast { add(.max - 1, 36, .waiting) }
        if status.isOver { add(.max, 58, .ending) }
        return rows
    }

    private static func height(_ text: String, line: Double, letters: Int) -> Double { Double(text.utf8.count / letters + 1) * line }

    private static func height(_ block: MarkdownBlock.Content) -> Double {
        switch block {
        case .paragraph(let text), .quote(let text), .item(_, _, let text), .task(_, _, let text): 12 + height(text, line: 23, letters: 42)
        case .heading(_, let text): 20 + height(text, line: 26, letters: 32)
        case .code(let code): 72 + Double(code.pieces.count * CodeText.lines) * 19
        case .table(_, let rows): 24 + Double(rows.count + 1) * 38
        case .rule: 26
        }
    }
}

extension ThreadModel {
    /// The row to start with so that there are about this many points of thread from it to the end, or to `row`.
    public func start(reaching height: Double, above row: Row.ID? = nil) -> Row.ID? {
        var height = height, first = row
        var turns = turns[...]
        if let row, let index = turns.lastIndex(where: { $0.id == row.turn }) { turns = turns[...index] }
        for (index, model) in zip(turns.indices, turns).reversed() {
            var rows = model.turn.rows(isLast: index == self.turns.count - 1)[...]
            if let row, model.id == row.turn { rows = rows.prefix { $0.id != row } }
            for row in rows.reversed() {
                (first, height) = (row.id, height - row.height)
                if height <= 0 { return first }
            }
        }
        return first
    }

    /// The row to start with when somebody looks further up. The first one of all stays itself.
    public func start(above row: Row.ID) -> Row.ID {
        if hasEarlier, start(reaching: 1, above: row) == row { loadEarlier(12) }
        return start(reaching: 300, above: row) ?? row
    }
}
