import Foundation

/// Answers small questions on every keystroke, on the phone, without a model.
///
/// Each skill either accounts for every word or stays out of the way, so a prompt meant for an agent
/// ("how far along is the migration") never gets a card.
public struct InstantEngine: Sendable {
    public var now: @Sendable () -> Date
    public var zone: TimeZone
    public var locale: Locale

    public init(now: @escaping @Sendable () -> Date = { Date() }, zone: TimeZone = .current, locale: Locale = .current) {
        self.now = now
        self.zone = zone
        self.locale = locale
    }

    /// Loads the cities, the names of emoji and what the system needs to write numbers and times, so that the first
    /// letter doesn't wait for it.
    public static func warmUp() {
        _ = EmojiIndex.shared
        for question in ["how far is tokyo from paris", "time in tokyo"] { _ = InstantEngine().read(question) }
    }

    /// Longer text is a prompt for an agent, not a question for a card.
    static let longestQuestion = 120

    public func read(_ source: String) -> Reading? {
        guard source.utf16.count <= Self.longestQuestion, !source.contains("\n") else { return nil }
        var tokens = Lexer.tokens(in: source)
        while let last = tokens.last, last.text == "?" || last.text == "!" || (last.text == "." && tokens.count > 1) { tokens.removeLast() }
        guard !tokens.isEmpty else { return nil }
        let reader = Reader(tokens)
        return distance(reader, source) ?? time(reader, source) ?? split(reader, source) ?? plot(reader)
            ?? drawing(reader) ?? days(reader, source) ?? Palette.read(reader, in: source) ?? conversion(reader)
            ?? arithmetic(reader)
    }

    // MARK: Distance

    private func distance(_ start: Reader, _ source: String) -> Reading? {
        var reader = start
        reader.skip(anyOf: ["what", "what's", "whats", "is", "the"])
        guard let trigger = reader.take(anyOf: ["how far", "distance"]) else { return nil }
        let fillers: Set<String> = ["is", "it", "from", "to", "between", "and", "the", "away", "in", "km", "miles", "-", "→"]
        var places: [Place] = []
        while !reader.isAtEnd {
            reader.skip(anyOf: fillers)
            guard let token = reader.current else { break }
            if ["here", "me", "home"].contains(token.text), let home = Atlas.shared.home(in: zone) {
                places.append(home)
                reader.take()
            } else if let match = Atlas.shared.place(startingWith: reader.remaining) {
                places.append(match.place)
                reader.take(match.count)
            } else if reader.isTypingLastWord(in: source) {
                break
            } else {
                return nil
            }
            guard places.count <= 2 else { return nil }
        }
        // "distance" alone is a common word in a prompt. "how far" is not.
        if places.isEmpty, trigger == "distance" { return nil }

        let instant: Instant
        switch places.count {
        case 0:
            instant = Instant(scene: .globe(from: nil, to: nil), isComplete: false)
        case 1:
            let place = places[0]
            if let home = Atlas.shared.home(in: zone), home.distance(to: place) > 1 {
                let away = "\(kilometres(home.distance(to: place))) from \(home.name)"
                instant = Instant(scene: .globe(from: nil, to: place), headline: place.name, detail: "\(place.country), \(away)", isComplete: true)
            } else {
                instant = Instant(scene: .globe(from: nil, to: place), headline: place.name, detail: place.country, isComplete: true)
            }
        default:
            let distance = places[0].distance(to: places[1])
            let miles = "\(whole(distance / 1.609344)) miles"
            instant = Instant(scene: .globe(from: places[1], to: places[0]), headline: kilometres(distance), detail: miles, isComplete: true)
        }
        return Reading(instant: instant, understood: reader.understood)
    }

    // MARK: Time

    private func time(_ start: Reader, _ source: String) -> Reading? {
        var reader = start
        var place: Place?
        if reader.take(anyOf: ["what time", "what's the time", "whats the time", "current time", "time in", "time"]) != nil {
            let fillers: Set<String> = ["is", "it", "in", "now", "right", "the", "at", "currently", "there"]
            while !reader.isAtEnd {
                reader.skip(anyOf: fillers)
                guard reader.current != nil else { break }
                if place == nil, let match = Atlas.shared.place(startingWith: reader.remaining) {
                    place = match.place
                    reader.take(match.count)
                } else if reader.isTypingLastWord(in: source) {
                    break
                } else {
                    return nil
                }
            }
        } else if let match = Atlas.shared.place(startingWith: reader.remaining) {
            // "tokyo time"
            reader.take(match.count)
            guard reader.take(phrase: "time"), reader.isAtEnd else { return nil }
            place = match.place
        } else {
            return nil
        }
        // The bare word "time" could be the start of anything.
        if place == nil, start.tokens.count == 1 { return nil }

        let there = place.flatMap { TimeZone(identifier: $0.zone) } ?? zone
        let date = now()
        var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)
        style.timeZone = there
        let scene = Instant.Scene.clock(zone: there.identifier, isNight: Self.isNight(date, in: there), frozenAt: nil)
        let detail = place.map { "\(relativeDay(date, in: there)), in \($0.name)" } ?? "where you are"
        let asksForLocal = place == nil && reader.isAtEnd
        return Reading(
            instant: Instant(scene: scene, headline: date.formatted(style), detail: detail, isComplete: place != nil && reader.isAtEnd || asksForLocal),
            understood: reader.understood
        )
    }

    public static func isNight(_ date: Date, in zone: TimeZone) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let hour = calendar.component(.hour, from: date)
        return hour < 6 || hour >= 20
    }

    private func relativeDay(_ date: Date, in there: TimeZone) -> String {
        // Compare calendar dates, not moments: put both dates on the same clock before counting days.
        func ordinal(_ zone: TimeZone) -> Int {
            Int(((date.timeIntervalSince1970 + Double(zone.secondsFromGMT(for: date))) / 86_400).rounded(.down))
        }
        switch ordinal(there) - ordinal(zone) {
        case 1...: return "tomorrow"
        case ..<0: return "yesterday"
        default: return "today"
        }
    }

    // MARK: Splitting a bill

    private func split(_ start: Reader, _ source: String) -> Reading? {
        var reader = start
        let currencies: Set<String> = ["$", "€", "£", "¥"]
        let codes = ["dkk": "kr", "sek": "kr", "nok": "kr", "kr": "kr", "eur": "€", "usd": "$", "gbp": "£"]
        let fillers: Set<String> = [
            "dinner", "lunch", "breakfast", "brunch", "drinks", "bill", "check", "taxi", "meal", "split", "between", "among", "with", "for",
            "and", "a", "an", "the", "of", "us", "each", "plus", ",", "ways", "way", "by", "in", "at", "total",
        ]
        let people: Set<String> = ["people", "persons", "person", "friends", "ways", "way", "guests"]
        var amount: Double?
        var currency: String?
        var shares: Int?
        var tip: Double?
        var saysSplit = false

        while let token = reader.current {
            let next = reader.remaining.dropFirst().first
            if currencies.contains(token.text), let value = next?.number, amount == nil {
                currency = token.text
                amount = value
                reader.take(2)
            } else if let value = token.number, next?.text == "%" {
                tip = value / 100
                reader.take(2)
                if reader.current?.text == "tip" { reader.take() }
            } else if let value = token.number, let word = next?.text, people.contains(word) || (word == "of" && reader.remaining.dropFirst(2).first?.text == "us") {
                guard value >= 1, value <= 100, value == value.rounded() else { return nil }
                shares = Int(value)
                reader.take(2)
            } else if let value = token.number, let word = next?.text, let symbol = codes[word], amount == nil {
                currency = symbol
                amount = value
                reader.take(2)
            } else if let value = token.number, saysSplit, amount != nil, shares == nil, value >= 1, value <= 100, value == value.rounded() {
                shares = Int(value)
                reader.take()
            } else if token.text == "tip" {
                reader.take()
            } else if fillers.contains(token.text) {
                if token.text == "split" || token.text == "between" || token.text == "among" { saysSplit = true }
                reader.skip()
            } else if token.number != nil, reader.position == reader.tokens.count - 1, amount != nil {
                reader.skip()  // "4" on its way to "4 people"
            } else if reader.isTypingLastWord(in: source), amount != nil {
                break
            } else {
                return nil
            }
        }
        guard let amount, let currency, amount > 0 else { return nil }

        let total = amount * (1 + (tip ?? 0))
        let isSplit = (shares ?? 1) > 1
        let detail = switch (isSplit, tip != nil) {
        case (true, true): "each, with the tip"
        case (true, false): "each"
        case (false, true): "with the tip"
        case (false, false): ""
        }
        return Reading(
            instant: Instant(
                scene: .split(shares: shares ?? 1, tip: tip ?? 0),
                headline: money(isSplit ? total / Double(shares ?? 1) : total, currency),
                detail: detail,
                isComplete: reader.isAtEnd && (shares != nil || tip != nil)
            ),
            understood: reader.understood
        )
    }

    private func money(_ value: Double, _ currency: String) -> String {
        let isWhole = abs(value - value.rounded()) < 0.005
        let number = value.formatted(.number.precision(.fractionLength(isWhole ? 0 : 2)).locale(locale))
        return currency == "kr" ? "\(number) kr" : currency + number
    }

    // MARK: Plots

    private func plot(_ start: Reader) -> Reading? {
        var reader = start
        guard reader.take(anyOf: ["plot", "graph"]) != nil else { return nil }
        reader.skip(anyOf: ["the", "function", "of"])
        if reader.remaining.count >= 2, ["y", "z", "f"].contains(reader.current?.text) {
            // "y = …", "z = …", "f(x) = …"
            if let equals = reader.remaining.prefix(6).firstIndex(where: { $0.text == "=" }) {
                reader.take(equals - reader.position + 1)
            }
        }
        guard let (expression, count) = Expression.longestPrefix(of: reader.remaining), expression.usesX || expression.usesY else { return nil }
        let used = reader.remaining.prefix(count)
        let formula = used.map(\.text).joined(separator: " ")
        reader.take(count)
        // What follows must be the rest of a formula: "plot x against the revenue table" is for an agent.
        let operators: Set<String> = ["+", "-", "*", "/", "^", "(", "×", "·", "÷", "times", "plus", "minus"]
        if let next = reader.current, !operators.contains(next.text) { return nil }
        return Reading(instant: Instant(scene: .surface(expression: formula), isComplete: reader.isAtEnd), understood: reader.understood)
    }

    // MARK: Drawings

    private func drawing(_ start: Reader) -> Reading? {
        var reader = start
        let asked = reader.take(anyOf: ["draw me", "draw", "show me"]) != nil
        reader.skip(anyOf: ["a", "an", "the", "some"])
        var words = reader.remaining.map(\.text)
        // "fox emoji" says it without a verb. An emoji alone doesn't: "👍" is an answer to whoever asked.
        if words.last == "emoji" { words.removeLast() } else if !asked { return nil }
        guard !words.isEmpty, let emoji = EmojiIndex.shared.emoji(for: words.joined(separator: " ")) else { return nil }
        reader.take(reader.remaining.count)
        return Reading(instant: Instant(scene: .emoji(emoji), isComplete: true), understood: reader.understood)
    }

    // MARK: Days until

    private func days(_ start: Reader, _ source: String) -> Reading? {
        var reader = start
        guard reader.take(anyOf: ["how many days until", "how many days till", "how long until", "how long till", "days until", "days till", "days to"]) != nil
        else { return nil }
        reader.skip(anyOf: ["the", "my"])
        guard !reader.isAtEnd else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = calendar.startOfDay(for: now())
        guard let (month, day, year) = takeDate(&reader) else { return nil }
        guard reader.isAtEnd else { return nil }

        var components = DateComponents(year: year ?? calendar.component(.year, from: today), month: month, day: day)
        guard var date = calendar.date(from: components), calendar.component(.day, from: date) == day else { return nil }
        if year == nil, date < today {
            components.year = (components.year ?? 0) + 1
            guard let next = calendar.date(from: components) else { return nil }
            date = next
        }
        guard let count = calendar.dateComponents([.day], from: today, to: date).day, count >= 0 else { return nil }
        var style = Date.FormatStyle(locale: locale).weekday(.wide).day().month(.wide).year()
        style.timeZone = zone
        let headline = count == 0 ? "Today" : count == 1 ? "1 day" : "\(whole(Double(count))) days"
        return Reading(
            instant: Instant(scene: .days(count), headline: headline, detail: date.formatted(style), isComplete: true),
            understood: reader.understood
        )
    }

    private func takeDate(_ reader: inout Reader) -> (month: Int, day: Int, year: Int?)? {
        let holidays: [(String, Int, Int)] = [
            ("christmas eve", 12, 24), ("christmas", 12, 25), ("xmas", 12, 25), ("new years eve", 12, 31), ("new year's eve", 12, 31),
            ("new years", 1, 1), ("new year's", 1, 1), ("new year", 1, 1), ("halloween", 10, 31), ("valentines day", 2, 14),
            ("valentine's day", 2, 14), ("midsummer", 6, 24),
        ]
        for (name, month, day) in holidays where reader.take(phrase: name) {
            if reader.current?.text == "day" { reader.take() }
            return (month, day, nil)
        }
        let months = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
        func month(_ token: Token?) -> Int? {
            guard let text = token?.text, text.count >= 3 else { return nil }
            return months.firstIndex { $0 == text || ($0.prefix(3) == text) }.map { $0 + 1 }
        }
        func day(_ token: Token?) -> Int? { token?.number.flatMap { $0 == $0.rounded() && (1...31).contains($0) ? Int($0) : nil } }
        let first = reader.current, second = reader.remaining.dropFirst().first
        let found: (Int, Int)?
        if let month = month(first), let day = day(second) { found = (month, day) }
        else if let day = day(first), let month = month(second) { found = (month, day) }
        else { found = nil }
        guard let found else { return nil }
        reader.take(2)
        reader.skip(anyOf: ["st", "nd", "rd", "th", ","])
        var year: Int?
        if let value = reader.current?.number, (1900...9999).contains(value) {
            year = Int(value)
            reader.take()
        }
        return (found.0, found.1, year)
    }

    // MARK: Units

    private func conversion(_ start: Reader) -> Reading? {
        var reader = start
        reader.skip(anyOf: ["convert", "what", "what's", "is"])
        var sign = 1.0
        if reader.current?.text == "-" { sign = -1; reader.take() }
        guard let value = reader.current?.number else { return nil }
        reader.take()
        guard let from = takeUnit(&reader), let link = reader.current?.text, ["in", "to", "as"].contains(link) else { return nil }
        reader.take()
        guard let to = takeUnit(&reader), reader.isAtEnd, type(of: from.unit) == type(of: to.unit) else { return nil }
        let result = from.unit.converter.baseUnitValue(fromValue: value * sign)
        let converted = to.unit.converter.value(fromBaseUnitValue: result)
        let headline = "\(number(converted)) \(to.symbol)"
        return Reading(
            instant: Instant(scene: .number(number(converted)), headline: headline, detail: "\(number(value * sign)) \(from.symbol)", isComplete: true),
            understood: reader.understood
        )
    }

    private struct Measure { let unit: Dimension; let symbol: String }

    private func takeUnit(_ reader: inout Reader) -> Measure? {
        if reader.current?.text == "°" { reader.take() }
        for count in [2, 1] {
            let words = reader.remaining.prefix(count)
            guard words.count == count else { continue }
            if let unit = Self.units[words.map(\.text).joined(separator: " ")] {
                reader.take(count)
                return unit
            }
        }
        return nil
    }

    private static let units: [String: Measure] = {
        var table: [String: Measure] = [:]
        func add(_ unit: Dimension, _ symbol: String, _ names: String...) { for name in names { table[name] = Measure(unit: unit, symbol: symbol) } }
        add(UnitLength.kilometers, "km", "km", "kilometer", "kilometers", "kilometre", "kilometres")
        add(UnitLength.miles, "miles", "mi", "mile", "miles")
        add(UnitLength.meters, "m", "m", "meter", "meters", "metre", "metres")
        add(UnitLength.centimeters, "cm", "cm", "centimeter", "centimeters", "centimetres")
        add(UnitLength.millimeters, "mm", "mm", "millimeters", "millimetres")
        add(UnitLength.feet, "ft", "ft", "foot", "feet")
        add(UnitLength.inches, "in", "inch", "inches")
        add(UnitLength.yards, "yd", "yd", "yard", "yards")
        add(UnitLength.lightyears, "light-years", "light years", "light year", "lightyears")
        add(UnitMass.kilograms, "kg", "kg", "kilo", "kilos", "kilogram", "kilograms")
        add(UnitMass.grams, "g", "g", "gram", "grams")
        add(UnitMass.pounds, "lb", "lb", "lbs", "pound", "pounds")
        add(UnitMass.ounces, "oz", "oz", "ounce", "ounces")
        add(UnitTemperature.celsius, "°C", "c", "celsius")
        add(UnitTemperature.fahrenheit, "°F", "f", "fahrenheit")
        add(UnitTemperature.kelvin, "K", "k", "kelvin")
        add(UnitVolume.liters, "L", "l", "liter", "liters", "litre", "litres")
        add(UnitVolume.milliliters, "ml", "ml", "milliliters", "millilitres")
        add(UnitVolume.gallons, "gal", "gallon", "gallons", "gal")
        add(UnitVolume.cups, "cups", "cup", "cups")
        add(UnitVolume.tablespoons, "tbsp", "tbsp", "tablespoon", "tablespoons")
        add(UnitVolume.teaspoons, "tsp", "tsp", "teaspoon", "teaspoons")
        add(UnitSpeed.kilometersPerHour, "km/h", "kmh", "kph")
        add(UnitSpeed.milesPerHour, "mph", "mph")
        add(UnitSpeed.knots, "knots", "knot", "knots")
        add(UnitDuration.hours, "hours", "hour", "hours", "h")
        add(UnitDuration.minutes, "minutes", "minute", "minutes", "min")
        add(UnitDuration.seconds, "seconds", "second", "seconds", "s", "sec")
        add(UnitInformationStorage.megabytes, "MB", "mb", "megabytes")
        add(UnitInformationStorage.gigabytes, "GB", "gb", "gigabytes")
        add(UnitInformationStorage.terabytes, "TB", "tb", "terabytes")
        add(UnitInformationStorage.gibibytes, "GiB", "gib")
        add(UnitInformationStorage.mebibytes, "MiB", "mib")
        return table
    }()

    // MARK: Arithmetic

    private func arithmetic(_ start: Reader) -> Reading? {
        var reader = start
        reader.skip(anyOf: ["what", "what's", "whats", "is", "calculate"])
        var tokens = reader.remaining
        let endsWithEquals = tokens.last?.text == "="
        if endsWithEquals { tokens = tokens.dropLast() }
        // "2026-12-31" is a date and "555-0100" a phone number, not subtraction.
        let digits = tokens.map(\.text)
        if digits.count >= 3, digits.dropFirst().first == "-", tokens.allSatisfy({ $0.number != nil || $0.text == "-" }),
           zip(tokens, tokens.dropFirst()).allSatisfy({ $0.range.upperBound == $1.range.lowerBound }) { return nil }
        guard let (expression, count) = Expression.longestPrefix(of: tokens), count == tokens.count,
              expression.isCalculation, !expression.usesX, !expression.usesY else { return nil }
        let value = expression()
        guard value.isFinite else { return nil }
        reader.take(count)
        let formula = tokens.map(\.text).joined(separator: " ")
            .replacingOccurrences(of: "( ", with: "(").replacingOccurrences(of: " )", with: ")")
            .replacingOccurrences(of: " (", with: "(").replacingOccurrences(of: " %", with: "%")
            .replacingOccurrences(of: "*", with: "×").replacingOccurrences(of: "/", with: "÷")
        return Reading(
            instant: Instant(scene: .number(number(value)), headline: number(value), detail: formula, isComplete: true),
            understood: reader.understood
        )
    }

    // MARK: Formatting

    private func whole(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0)).locale(locale)) }
    private func kilometres(_ value: Double) -> String { "\(whole(value)) km" }

    private func number(_ value: Double) -> String {
        let magnitude = abs(value)
        if magnitude != 0, magnitude >= 1e15 || magnitude < 1e-6 {
            return value.formatted(.number.notation(.scientific).precision(.significantDigits(1...6)).locale(locale))
        }
        let cleaned = value == 0 ? 0 : value  // no "-0"
        return cleaned.formatted(.number.precision(.fractionLength(0...(magnitude >= 1000 ? 2 : 6))).locale(locale))
    }
}
