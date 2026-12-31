import Foundation

/// Arithmetic with x and y, compiled once and evaluated thousands of times per plot.
public struct Expression: Sendable {
    private indirect enum Node: Sendable {
        case constant(Double)
        case x, y
        case negate(Node)
        case binary(Operator, Node, Node)
        case call(Function, Node)
    }

    private enum Operator: Sendable { case add, subtract, multiply, divide, power, remainder }

    private enum Function: String, Sendable, CaseIterable {
        case sin, cos, tan, asin, acos, atan, sinh, cosh, tanh, sqrt, cbrt, abs, exp, ln, log, floor, ceil, round, sign

        func apply(_ value: Double) -> Double {
            switch self {
            case .sin: Foundation.sin(value)
            case .cos: Foundation.cos(value)
            case .tan: Foundation.tan(value)
            case .asin: Foundation.asin(value)
            case .acos: Foundation.acos(value)
            case .atan: Foundation.atan(value)
            case .sinh: Foundation.sinh(value)
            case .cosh: Foundation.cosh(value)
            case .tanh: Foundation.tanh(value)
            case .sqrt: value.squareRoot()
            case .cbrt: Foundation.cbrt(value)
            case .abs: Swift.abs(value)
            case .exp: Foundation.exp(value)
            case .ln: Foundation.log(value)
            case .log: Foundation.log10(value)
            case .floor: Foundation.floor(value)
            case .ceil: Foundation.ceil(value)
            case .round: value.rounded()
            case .sign: value > 0 ? 1 : value < 0 ? -1 : 0
            }
        }
    }

    private let root: Node
    public let usesX: Bool
    public let usesY: Bool
    /// True when there is something to work out, rather than a lone number.
    let isCalculation: Bool

    /// Parses the whole text or nothing.
    public init?(_ source: String) {
        let tokens = Lexer.tokens(in: source)
        guard let (expression, count) = Self.longestPrefix(of: tokens[...]), count == tokens.count else { return nil }
        self = expression
    }

    private init(root: Node, usesX: Bool, usesY: Bool, isCalculation: Bool) {
        self.root = root
        self.usesX = usesX
        self.usesY = usesY
        self.isCalculation = isCalculation
    }

    /// The longest expression that starts the tokens, so a plot can appear before the formula is finished.
    static func longestPrefix(of tokens: ArraySlice<Token>) -> (expression: Expression, count: Int)? {
        for end in stride(from: tokens.endIndex, to: tokens.startIndex, by: -1) {
            var parser = Parser(tokens: Array(tokens[tokens.startIndex..<end]))
            if let root = parser.sum(), parser.isAtEnd {
                let expression = Expression(root: root, usesX: parser.usesX, usesY: parser.usesY, isCalculation: parser.operations > 0)
                return (expression, end - tokens.startIndex)
            }
        }
        return nil
    }

    public func callAsFunction(x: Double = 0, y: Double = 0) -> Double { Self.evaluate(root, x, y) }

    private static func evaluate(_ node: Node, _ x: Double, _ y: Double) -> Double {
        switch node {
        case .constant(let value): return value
        case .x: return x
        case .y: return y
        case .negate(let inner): return -evaluate(inner, x, y)
        case .call(let function, let inner): return function.apply(evaluate(inner, x, y))
        case .binary(let operation, let left, let right):
            let a = evaluate(left, x, y), b = evaluate(right, x, y)
            switch operation {
            case .add: return a + b
            case .subtract: return a - b
            case .multiply: return a * b
            case .divide: return a / b
            case .remainder: return a.truncatingRemainder(dividingBy: b)
            case .power: return pow(a, b)
            }
        }
    }

    private struct Parser {
        let tokens: [Token]
        var position = 0
        var depth = 0
        var usesX = false
        var usesY = false
        var operations = 0

        var isAtEnd: Bool { position == tokens.count }
        private var text: String? { position < tokens.count ? tokens[position].text : nil }

        private mutating func accept(_ options: String...) -> String? {
            guard let text, options.contains(text) else { return nil }
            position += 1
            return text
        }

        mutating func sum() -> Node? {
            // Deep nesting is never a real question, and the parser is recursive.
            depth += 1
            defer { depth -= 1 }
            guard depth < 64, var left = product() else { return nil }
            while let symbol = accept("+", "-", "−", "plus", "minus") {
                guard let right = product() else { return nil }
                operations += 1
                left = .binary(symbol == "+" || symbol == "plus" ? .add : .subtract, left, right)
            }
            return left
        }

        private mutating func product() -> Node? {
            guard var left = unary() else { return nil }
            while true {
                if let symbol = accept("*", "×", "·", "/", "÷", "times", "over", "mod") {
                    guard let right = unary() else { return nil }
                    operations += 1
                    let operation: Operator = switch symbol {
                    case "/", "÷", "over": .divide
                    case "mod": .remainder
                    default: .multiply
                    }
                    left = .binary(operation, left, right)
                } else if text == "divided", position + 1 < tokens.count, tokens[position + 1].text == "by" {
                    position += 2
                    guard let right = unary() else { return nil }
                    operations += 1
                    left = .binary(.divide, left, right)
                } else if let next = text, position > 0, startsImplicitFactor(next) {
                    // "2x", "3(4 + 1)", "x sin(x)"
                    guard let right = power() else { return nil }
                    operations += 1
                    left = .binary(.multiply, left, right)
                } else {
                    return left
                }
            }
        }

        private func startsImplicitFactor(_ next: String) -> Bool {
            next == "(" || next == "x" || next == "y" || next == "pi" || next == "π" || Function(rawValue: next) != nil
        }

        private mutating func unary() -> Node? {
            if accept("-", "−") != nil { return unary().map(Node.negate) }
            if accept("+") != nil { return unary() }
            return power()
        }

        private mutating func power() -> Node? {
            guard var base = postfix() else { return nil }
            if accept("^") != nil {
                guard let exponent = unary() else { return nil }
                operations += 1
                base = .binary(.power, base, exponent)
            }
            return base
        }

        private mutating func postfix() -> Node? {
            guard var node = primary() else { return nil }
            while true {
                if accept("%") != nil {
                    operations += 1
                    // "18% of 240"
                    if accept("of") != nil {
                        guard let whole = unary() else { return nil }
                        node = .binary(.multiply, .binary(.divide, node, .constant(100)), whole)
                    } else {
                        node = .binary(.divide, node, .constant(100))
                    }
                } else if accept("²", "squared") != nil {
                    operations += 1
                    node = .binary(.power, node, .constant(2))
                } else if accept("³", "cubed") != nil {
                    operations += 1
                    node = .binary(.power, node, .constant(3))
                } else {
                    return node
                }
            }
        }

        private mutating func primary() -> Node? {
            guard position < tokens.count else { return nil }
            let token = tokens[position]
            if let number = token.number {
                position += 1
                return .constant(number)
            }
            switch token.text {
            case "(":
                position += 1
                guard let inner = sum(), accept(")") != nil else { return nil }
                return inner
            case "|":
                position += 1
                guard let inner = sum(), accept("|") != nil else { return nil }
                return .call(.abs, inner)
            case "√":
                position += 1
                operations += 1
                return postfix().map { .call(.sqrt, $0) }
            case "x": position += 1; usesX = true; return .x
            case "y": position += 1; usesY = true; return .y
            case "pi", "π": position += 1; return .constant(.pi)
            case "e": position += 1; return .constant(M_E)
            default:
                guard let function = Function(rawValue: token.text) else { return nil }
                position += 1
                operations += 1
                if accept("(") != nil {
                    guard let inner = sum(), accept(")") != nil else { return nil }
                    return .call(function, inner)
                }
                return unary().map { .call(function, $0) }
            }
        }
    }
}
