import Foundation
import Testing
@testable import DoomCore

/// 31 December 2026, 20:12 in Copenhagen, which is 04:12 the next day in Tokyo.
private let engine = InstantEngine(
    now: { Date(timeIntervalSince1970: 1_798_744_320) },
    zone: TimeZone(identifier: "Europe/Copenhagen")!,
    locale: Locale(identifier: "en_US")
)

private func answer(_ text: String) -> Instant? { engine.read(text)?.instant }
private func normal(_ text: String?) -> String? { text?.replacingOccurrences(of: "\u{202F}", with: " ") }

@Suite struct ReferenceVideo {
    @Test func distance() throws {
        let instant = try #require(answer("how far is tokyo from paris"))
        // The video says 9,712 km. City centres differ by a street or two between datasets.
        #expect(instant.headline == "9,714 km")
        #expect(instant.detail == "6,036 miles")
        #expect(instant.isComplete)
        guard case .globe(let from, let to) = instant.scene else { Issue.record("not a globe"); return }
        #expect(from?.name == "Paris" && to?.name == "Tokyo")
    }

    @Test func timeElsewhere() throws {
        let instant = try #require(answer("what time is it in tokyo"))
        #expect(normal(instant.headline) == "4:12 AM")
        #expect(instant.detail == "tomorrow, in Tokyo")
        #expect(instant.scene == .clock(zone: "Asia/Tokyo", isNight: true, frozenAt: nil))
    }

    @Test func timeHere() throws {
        let instant = try #require(answer("what time is it"))
        #expect(normal(instant.headline) == "8:12 PM")
        #expect(instant.detail == "where you are")
    }

    @Test func dinner() throws {
        let instant = try #require(answer("$184 dinner, 4 people, 20% tip"))
        #expect(instant.headline == "$55.20")
        #expect(instant.detail == "each, with the tip")
        #expect(instant.scene == .split(shares: 4, tip: 0.2))
        let partial = try #require(answer("$184 dinner,"))
        #expect(partial.headline == "$184" && !partial.isComplete)
    }

    @Test func plot() throws {
        #expect(answer("plot sin(x) * cos(y)") == Instant(scene: .surface(expression: "sin ( x ) * cos ( y )"), isComplete: true))
        #expect(answer("plot sin(x) *") == Instant(scene: .surface(expression: "sin ( x )"), isComplete: false))
    }

    @Test(arguments: ["draw a fox", "fox emoji", "Draw me the fox emoji", "a fox emoji"]) func fox(question: String) {
        #expect(answer(question)?.scene == .emoji("🦊"))
    }

    @Test(arguments: ["👍", "fox", "a fox", "emoji", "use a fox emoji in the title"]) func notADrawing(question: String) {
        #expect(answer(question) == nil)
    }

    @Test func sunset() throws {
        #expect(answer("sunset orange,")?.headline == "#FF6430")
        let darker = try #require(answer("sunset orange, but darker"))
        guard case .color(let color, let sunset) = darker.scene else { Issue.record("not a colour"); return }
        #expect(color.luminance < RGB(hex: 0xFF6430).luminance)
        #expect(try #require(sunset) > 0.3)
    }
}

@Suite struct InstantAnswers {
    @Test func cardAppearsWhileTyping() throws {
        #expect(answer("how") == nil)
        #expect(answer("how far")?.scene == .globe(from: nil, to: nil))
        #expect(answer("how far is t")?.scene == .globe(from: nil, to: nil))
        let one = try #require(answer("how far is tokyo fr"))
        #expect(one.headline == "Tokyo")
        #expect(one.detail.hasPrefix("Japan, ") && one.detail.hasSuffix("from Copenhagen"))
    }

    @Test func understoodWordsAreMarked() throws {
        let text = "how far is tokyo from paris"
        let ranges = try #require(engine.read(text)).understood
        let words = ranges.map { String(Array(text.utf16)[$0], radix: 0) }
        #expect(words == ["how", "far", "tokyo", "paris"])
    }

    @Test(arguments: [
        ("2+2", "4"), ("18% of 240", "43.2"), ("sqrt(2) * 3", "4.242641"), ("2^10", "1,024"), ("(3 + 4) * 2 =", "14"),
        ("what is 12 times 12?", "144"), ("-3 + 1", "-2"), ("1,250 / 4", "312.5"), ("2^3^2", "512"),
    ])
    func arithmetic(question: String, expected: String) { #expect(answer(question)?.headline == expected) }

    @Test(arguments: [
        ("5 miles in km", "8.04672 km"), ("72f in c", "22.222222 °C"), ("-40 c to f", "-40 °F"), ("2 gb in mb", "2,000 MB"), ("90 min in hours", "1.5 hours"),
    ])
    func units(question: String, expected: String) { #expect(answer(question)?.headline == expected) }

    @Test(arguments: [
        ("days until christmas", "359 days"), ("how many days until march 3", "62 days"), ("days until new year", "1 day"),
        ("days until new year's eve", "Today"), ("days until 1 jan 2028", "366 days"),
    ])
    func countdowns(question: String, expected: String) { #expect(answer(question)?.headline == expected) }

    @Test func otherColours() {
        #expect(answer("#0af")?.headline == "#00AAFF")
        #expect(answer("teal")?.headline == "#0D9488")
        #expect(answer("royal blue, a bit lighter")?.isComplete == true)
    }

    @Test func splitsInWords() {
        #expect(answer("split $90 between 3 people")?.headline == "$30")
        #expect(answer("€120 bill 3 ways")?.headline == "€40")
        #expect(answer("900 dkk dinner, 4 people")?.headline == "225 kr")
    }

    /// Prompts for an agent must never be captured, because Return would then keep a card instead of asking.
    @Test(arguments: [
        "how far along is the migration", "distance function in geometry.swift is wrong", "time complexity of quicksort",
        "what time does the cron job run", "plot the revenue table", "plot x against the revenue table", "draw a flowchart of the auth module",
        "red team this design", "orange button should be blue", "2026-12-31", "555-0100", "version 2.0", "42", "split the parser into two files",
        "fix the $184 rounding bug in dinner.ts", "graph the imports", "days until the token expires", "show me the diff", "make it darker",
        "5 files in src", "e", "time", "distance", "what is x", "run the tests", "white-label the app", "black", "green the build",
    ])
    func agentPromptsPassThrough(prompt: String) {
        let instant = answer(prompt)
        // A lone colour name is a fair question. Everything else here is work.
        if prompt == "black" { #expect(instant?.headline == "#0B0B0C") } else { #expect(instant?.isComplete != true, "\(String(describing: instant))") }
    }

    @Test func keptClocksStop() throws {
        let date = Date(timeIntervalSince1970: 5)
        let kept = try #require(answer("what time is it in tokyo")).kept(at: date)
        #expect(kept.scene == .clock(zone: "Asia/Tokyo", isNight: true, frozenAt: date))
        #expect(try JSONDecoder().decode(Instant.self, from: JSONEncoder().encode(kept)) == kept)
    }

    @Test func hostileInput() {
        #expect(answer(String(repeating: "(", count: 119)) == nil)
        #expect(answer("plot " + String(repeating: "-", count: 110) + "x") != nil)
        #expect(answer("1/0") == nil)
        #expect(answer("🦊🦊🦊") == nil)
        #expect(answer("how far is 🦊 from paris") == nil)
        #expect(answer(String(repeating: "a", count: 100_000)) == nil)
    }

    @Test func everyCityHasARealTimeZone() {
        for name in ["reykjavik", "são paulo", "Sao Paulo", "copenhagen", "nyc", "la", "ho chi minh city", "port-au-prince"] {
            let place = Atlas.shared.place(named: name)
            #expect(place != nil, "\(name)")
            #expect(place.flatMap { TimeZone(identifier: $0.zone) } != nil, "\(name)")
        }
        #expect(Atlas.shared.place(named: "copenhagen")?.name == "Copenhagen")
        #expect(Atlas.shared.isLand(latitude: 48.8, longitude: 2.3))
        #expect(!Atlas.shared.isLand(latitude: 0, longitude: -30))
    }

    /// One frame at 120 Hz is 8.3 ms, and the answer has to leave room for drawing it.
    @Test func answersWithinAFrame() {
        InstantEngine.warmUp()
        let questions = ["how far is tokyo from paris", "what time is it in tokyo", "$184 dinner, 4 people, 20% tip", "plot sin(x) * cos(y)", "refactor the parser"]
        let clock = ContinuousClock()
        let elapsed = clock.measure { for _ in 0..<200 { for question in questions { _ = engine.read(question) } } }
        let each = elapsed / 1000
        print("instant answer: \(each) per keystroke")
        #expect(each < .milliseconds(4))
    }
}

private extension String {
    init(_ units: ArraySlice<UInt16>, radix: Int) { self = String(decoding: units, as: UTF16.self) }
}
