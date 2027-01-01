import DoomCore
import SwiftUI
import UIKit

/// What is on the screen besides the thread.
@MainActor @Observable
final class AppModel {
    enum Sheet: Identifiable, Hashable {
        case threads, route, settings, run(String), pair(address: URL, key: String)
        var id: Self { self }
    }

    let workspace: Workspace
    let lock = Lock()
    var sheet: Sheet?

    init() {
        // While the first picture is on its way to the screen, another core gets ready for the first letter and its answer.
        Task.detached(priority: .userInitiated) {
            InstantEngine.warmUp()
            _ = ParticleRenderer.shared
        }
        let folder = URL.applicationSupportDirectory.appending(path: "doomspeed")
        let store: ThreadStore
        do { store = try ThreadStore(at: folder.appending(path: "threads.db")) } catch {
            // Without a disk there is still a chat, only no history.
            store = try! ThreadStore(at: .temporaryDirectory.appending(path: "\(UUID().uuidString).db"))
        }
        workspace = Workspace(store: store, connections: Connections(phone: UIDevice.current.name), stayAwake: Self.stayAwake)
    }

    var connections: Connections { workspace.connections }

    /// Goes on where the person was stopped: whoever had nobody to ask can ask now. Everybody else stays where they are.
    func connected(_ provider: Provider) -> Bool {
        guard workspace.isMissing(workspace.current.route) else { return false }
        workspace.choose(.model(provider: provider.id, model: connections.model(nil, of: provider)?.id))
        sheet = nil
        return true
    }

    /// Lets a host in at a connector's own page.
    func signIn(to connector: Connector, on host: Host) async throws {
        let answer = try await BrowserSignIn.run(page: connections.signInPage(for: connector, on: host))
        guard answer.name == connector.name else { throw Problem("That was the sign-in of another connector.") }
        try await connections.finishSignIn(answer, on: host)
    }

    func open(_ link: URL) {
        guard let pairing = Pairing(link: link) else { return }
        // A link can come from anywhere, so it only fills in the page.
        sheet = .pair(address: pairing.address, key: pairing.key)
    }

    /// Keeps the app running for as long as the system allows. Returns what to call when that isn't needed anymore.
    private static func stayAwake(onEnd: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        var task = UIBackgroundTaskIdentifier.invalid
        let release: @MainActor @Sendable () -> Void = {
            guard task != .invalid else { return }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask { onEnd(); release() }
        return release
    }
}

/// Measures up to the frame in which a change is on the screen.
@MainActor
final class NextFrame: NSObject {
    private let start: ContinuousClock.Instant, done: (Duration) -> Void
    private var link: CADisplayLink?

    static func after(_ done: @escaping (Duration) -> Void) { NextFrame(done).begin() }

    private init(_ done: @escaping (Duration) -> Void) { (start, self.done) = (.now, done) }

    private func begin() {
        link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link?.add(to: .main, forMode: .common)
    }

    @objc private func tick(_ link: CADisplayLink) {
        // What was changed before this moment is shown at the target time.
        done(.now - start + .seconds(max(0, link.targetTimestamp - CACurrentMediaTime())))
        link.invalidate()
    }
}

/// How long ago the system started this app, before any of its code ran.
enum Launch {
    @MainActor private static var isMeasured = false

    @MainActor static func isReady(_ measurements: Measurements) {
        guard !isMeasured else { return }
        isMeasured = true
        // iOS may start an app long before somebody taps it, and then this would count the wait.
        guard ProcessInfo.processInfo.environment["ActivePrewarm"] != "1" else { return }
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, path = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&path, 4, &info, &size, nil, 0) == 0 else { return }
        let start = info.kp_proc.p_starttime, now = Date().timeIntervalSince1970
        let seconds = now - Double(start.tv_sec) - Double(start.tv_usec) / 1e6
        NextFrame.after { measurements.record(.launch, .seconds(seconds) + $0) }
    }
}
