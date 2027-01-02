import DoomCore
import SwiftUI
import UIKit

/// Does what a person does in the app and measures it. `scripts/speed` builds it into an app of its own, with made-up threads.
enum Speed {
    private static var app: AppModel!
    private static let model = try! FakeModel()
    private static let scene = ProcessInfo.processInfo.environment["SCENE"] ?? ""

    static func start() -> AppModel {
        // What comes next deletes threads. doomspeed itself is never asked to.
        precondition(Bundle.main.bundleIdentifier?.hasSuffix(".speed") == true)
        if scene == "prepare" { try! MadeUp.write(to: .applicationSupportDirectory.appending(path: "doomspeed")) }
        UserDefaults.standard.removeObject(forKey: "thread")
        app = AppModel()
        Task {
            UIApplication.shared.isIdleTimerDisabled = true
            await wait(1.5)
            switch scene {
            case "start": begun()
            case "type": await type()
            case "open": await open()
            case "scroll": await scroll()
            case "sheets": await sheets()
            case "words": await words()
            default: break
            }
            let heat = ProcessInfo.processInfo.thermalState
            if heat != .nominal || ProcessInfo.processInfo.isLowPowerModeEnabled { say("The iPhone is warm or saves power, so these numbers are too high.") }
            exit(0)
        }
        return app
    }

    // MARK: Measuring

    private static func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private static func say(_ text: String) {
        print("SPEED " + text)
        fflush(stdout)
    }

    private static func say(_ name: String, _ all: [Double]) {
        let sorted = all.sorted()
        guard !sorted.isEmpty else { return say("\(name): nothing was measured") }
        func at(_ share: Int) -> String { sorted[min(sorted.count - 1, sorted.count * share / 100)].formatted(.number.precision(.fractionLength(1)).grouping(.never)) }
        say("\(name.padding(toLength: 52, withPad: " ", startingAt: 0)) p50 \(at(50))  p95 \(at(95))  most \(at(100))  of \(sorted.count)")
    }

    private static var window: UIWindow { UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first { $0.rootViewController != nil }! }
    private static func find<T: UIView>(_ type: T.Type, in view: UIView) -> [T] { ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { find(type, in: $0) } }
    private static var worked = 0.0
    private static var prompt: PromptTextView { find(PromptTextView.self, in: window).first! }

    /// Milliseconds until the first picture after something was done. What keeps the main thread busy keeps this picture away.
    /// The next picture is up to 17 ms away whatever the work, so `worked` says how long the main thread had to do for it.
    private static func shown(_ work: () -> Void) async -> Double {
        let pictures = Pictures()
        await wait(0.03)
        let start = CACurrentMediaTime()
        // The last thing that the main thread does before it rests.
        CFRunLoopAddObserver(CFRunLoopGetMain(), CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, .max) { _, _ in worked = (CACurrentMediaTime() - start) * 1000 }, .commonModes)
        work()
        await wait(0.2)
        pictures.stop()
        return ((pictures.all.first { $0.at >= start }?.shown ?? .infinity) - start) * 1000
    }

    // MARK: Scenes

    private static func begun() {
        guard let start = app.workspace.measurements.summaries.first(where: { $0.kind == .launch })?.most else { return }
        say("start, until the composer works", [Double(start.components.seconds) * 1000 + Double(start.components.attoseconds) / 1e15])
    }

    private static func type() async {
        for (name, thread, text) in [
            ("a key, new thread", nil, "please look at the tests and tell me why the second one fails"), ("a key, long thread", "long", "please look at the tests and tell me why the second one fails"),
            ("a key and its answer, sum", nil, "17% of 3400"), ("a key and its answer, clock", nil, "time in lisbon"), ("a key and its answer, plot", nil, "plot sin(x)*2"),
            ("a key and its answer, map", nil, "distance from lisbon to tokyo"),
        ] {
            if let thread { app.workspace.select(thread) } else { app.workspace.startNew() }
            await wait(1)
            let view = prompt
            view.becomeFirstResponder()
            await wait(1)
            var all: [Double] = [], work: [Double] = []
            for letter in text {
                await all.append(shown { view.insertText(String(letter)) })
                work.append(worked)
            }
            say(name, all)
            say("\(name), work", work)
            app.workspace.current.draft = ""
        }
    }

    private static func open() async {
        for id in ["short", "long", "agent", "table"] {
            var all: [Double] = []
            for _ in 0..<12 {
                app.workspace.select("plain-3")
                await wait(0.5)
                await all.append(shown { app.workspace.select(id) })
                await wait(0.3)
            }
            say("open a thread, \(id)", all)
        }
    }

    private static func scroll() async {
        for id in ["long", "agent", "table"] {
            app.workspace.select("plain-3")
            await wait(0.5)
            app.workspace.select(id)
            await wait(1)
            let view = find(UIScrollView.self, in: window).filter { !($0 is UITextView) }.max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }!
            let pictures = Pictures()
            for way in [-1400.0, 1400] { for _ in 0..<12 {
                let most = view.contentSize.height + view.adjustedContentInset.bottom - view.bounds.height
                view.setContentOffset(CGPoint(x: 0, y: min(most, max(-view.adjustedContentInset.top, view.contentOffset.y + way))), animated: true)
                await wait(0.38)
            } }
            pictures.stop()
            say("scroll, \(id), between two pictures", pictures.gaps)
        }
    }

    /// Over a new thread, where the keyboard has to go and to come back, and over an old one.
    private static func sheets() async {
        for place in ["new", "long"] {
            if place == "new" { app.workspace.startNew() } else { app.workspace.select(place) }
            await wait(1.2)
            var opens: [String: [Double]] = [:], filled = opens, closes = opens, keys = opens
            let all: KeyValuePairs = ["threads": AppModel.Sheet.threads, "models": .route, "settings": .settings]
            for _ in 0..<8 { for (name, sheet) in all {
                let open = await moved { app.sheet = sheet }
                // One that doesn't open at all would otherwise count as a very fast one.
                opens[name, default: []].append(open.filled.isFinite ? open.halfway : .infinity)
                filled[name, default: []].append(open.filled)
                await wait(0.1)
                var back = 0.0, began = CACurrentMediaTime()
                let watch = NotificationCenter.default.addObserver(forName: UIResponder.keyboardDidShowNotification, object: nil, queue: nil) { _ in back = CACurrentMediaTime() }
                await closes[name, default: []].append(moved { began = CACurrentMediaTime(); app.sheet = nil }.halfway)
                NotificationCenter.default.removeObserver(watch)
                if back > 0 { keys[name, default: []].append((back - began) * 1000) }
                await wait(0.3)
            } }
            for (name, _) in all {
                say("\(name) over \(place) thread, halfway open", opens[name]!)
                say("\(name) over \(place) thread, rows are there", filled[name]!)
                say("\(name) over \(place) thread, halfway closed", closes[name]!)
                if let back = keys[name] { say("\(name) over \(place) thread, keyboard is back", back) }
            }
        }
    }

    /// When a sheet is halfway to where it goes. iOS moves it while the main thread is busy, so when it begins can't always be
    /// seen from here, but halfway can.
    private static func moved(_ work: () -> Void) async -> (halfway: Double, filled: Double) {
        let pictures = Pictures(), height = window.bounds.height, from = top ?? height
        var tops: [(shown: Double, top: Double)] = [], filled = Double.infinity
        pictures.each = { link in
            tops.append((link.targetTimestamp, top ?? height))
            if filled == .infinity, let sheet = window.rootViewController?.presentedViewController?.view, find(UICollectionView.self, in: sheet).contains(where: { !$0.visibleCells.isEmpty }) { filled = link.targetTimestamp }
        }
        await wait(0.03)
        tops = []
        let start = CACurrentMediaTime()
        work()
        await wait(0.9)
        pictures.stop()
        // Before its movement begins, a layer already says where it will end.
        let to = tops.last?.top ?? from, begins = tops.firstIndex { min(from, to) + 1 < $0.top && $0.top < max(from, to) - 1 } ?? 0
        let halfway = tops[begins...].first { abs($0.top - from) >= abs(to - from) / 2 }?.shown ?? .infinity
        return ((halfway - start) * 1000, (filled - start) * 1000)
    }

    /// Where the open sheet is in this picture.
    private static var top: Double? {
        guard let sheet = window.rootViewController?.presentedViewController?.view else { return nil }
        var layer: CALayer? = sheet.layer, y = 0.0
        while let some = layer, some !== window.layer {
            let now = some.presentation() ?? some, above = some.superlayer
            y += now.position.y - now.anchorPoint.y * now.bounds.height + now.affineTransform().ty - ((above?.presentation() ?? above)?.bounds.origin.y ?? 0)
            layer = above
        }
        return y
    }

    /// Words from a model on this phone, at the pace of most models and at the pace of the fastest.
    private static func words() async {
        let text = (0..<3).map(MadeUp.answer).joined(separator: "\n\n")
        for (name, piece, pause) in [("usual", 14, 0.03), ("fast", 24, 0.006)] {
            model.set(String(text.prefix(5000)), piece, pause)
            app.workspace.startNew(MadeUp.model)
            await wait(1)
            let view = prompt, thread = app.workspace.current!
            view.becomeFirstResponder()
            view.insertText("tell me all about it")
            await wait(1)
            let pictures = Pictures()
            var seen: [(bytes: Int, shown: Double)] = []
            pictures.each = { link in
                guard case .text(let text)? = thread.turns.last?.turn.parts.last else { return }
                if text.source.utf8.count != seen.last?.bytes { seen.append((text.source.utf8.count, link.targetTimestamp)) }
            }
            await wait(0.03)
            let start = CACurrentMediaTime()
            view.onReturn()
            await wait(0.1)
            say("send, until it is on the screen, \(name)", [((pictures.all.first { $0.at >= start }?.shown ?? .infinity) - start) * 1000])
            while thread.isRunning, CACurrentMediaTime() - start < 60 { await wait(0.1) }
            pictures.stop()
            say("a received word, until it is painted, \(name)", model.sent.withLock { $0 }.compactMap { sent in seen.first { $0.bytes >= sent.bytes }.map { ($0.shown - sent.at) * 1000 } })
            say("between two pictures, \(name)", pictures.gaps)
        }
    }
}

/// Every picture the phone draws, and when it is on the screen.
private final class Pictures: NSObject {
    private(set) var all: [(at: Double, shown: Double)] = []
    var each: ((CADisplayLink) -> Void)?
    private var link: CADisplayLink!

    override init() {
        super.init()
        link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ link: CADisplayLink) {
        all.append((link.timestamp, link.targetTimestamp))
        each?(link)
    }

    func stop() { link.invalidate() }
    var gaps: [Double] { zip(all, all.dropFirst()).map { ($1.at - $0.at) * 1000 } }
}
