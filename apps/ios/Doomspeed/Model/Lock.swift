import LocalAuthentication
import SwiftUI
import UIKit

/// Keeps what is in the app from whoever else holds the phone. While it is on, the app asks for the owner when it opens and
/// after a minute away, and the picture that the system takes of it for the app switcher is empty.
@MainActor @Observable
final class Lock: NSObject {
    private(set) var isOn = UserDefaults.standard.bool(forKey: key)
    private(set) var isLocked: Bool

    private static let key = "lock", patience = Duration.seconds(60)
    /// Counts on while the phone sleeps, and nobody can set it.
    @ObservationIgnored private var left: ContinuousClock.Instant?
    /// Asks without a tap, once each time that the app opens. Asking again after a "no" would never end.
    @ObservationIgnored private var asksByItself = true
    @ObservationIgnored private var isAsking = false
    @ObservationIgnored private var cover: UIWindow?

    override init() {
        isLocked = UserDefaults.standard.bool(forKey: Self.key)
        super.init()
        for (name, action) in [
            (UIScene.willConnectNotification, #selector(connects)), (UIScene.didEnterBackgroundNotification, #selector(leaves)),
            (UIScene.willEnterForegroundNotification, #selector(returns)), (UIScene.didActivateNotification, #selector(isActive)),
        ] { NotificationCenter.default.addObserver(self, selector: action, name: name, object: nil) }
    }

    // MARK: The owner

    /// What the phone asks for, or nothing if it has no passcode.
    static var way: String? {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return nil }
        return switch context.biometryType { case .faceID: "Face ID"; case .touchID: "Touch ID"; default: "passcode" }
    }

    /// Whoever finds the phone open can neither end this nor lock the owner out.
    func turn(on: Bool) async {
        guard on != isOn, await ask(on ? "Lock doomspeed" : "Stop locking doomspeed") else { return }
        isOn = on
        UserDefaults.standard.set(on, forKey: Self.key)
    }

    func unlock() async {
        guard isLocked, await ask("Unlock doomspeed") else { return }
        isLocked = false
        uncover()
    }

    private func ask(_ reason: String) async -> Bool {
        guard !isAsking else { return false }
        isAsking = true
        defer { isAsking = false }
        let context = LAContext()
        var problem: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) else {
            // Who could take the passcode away knew it.
            return problem?.code == LAError.passcodeNotSet.rawValue
        }
        let isOwner = (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
        return isOwner && UIApplication.shared.applicationState != .background
    }

    // MARK: The cover

    @objc private func connects(_ note: Notification) {
        if isLocked { hide(note.object as? UIWindowScene) }
    }

    /// The system takes its picture when this is over.
    @objc private func leaves(_ note: Notification) {
        guard isOn else { return }
        if !isLocked { left = .now }
        hide(note.object as? UIWindowScene)
    }

    @objc private func returns(_ note: Notification) {
        guard isOn else { return }
        if !isLocked, let left, .now - left < Self.patience { return uncover() }
        (isLocked, asksByItself) = (true, true)
        // Otherwise the keyboard would stand over the cover.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    @objc private func isActive(_ note: Notification) {
        guard isLocked else { return }
        // The app's own window came after the cover if the app was just started.
        seal(note.object as? UIWindowScene)
        guard asksByItself else { return }
        asksByItself = false
        Task { await unlock() }
    }

    /// A window of its own, because sheets and alerts would be over anything in the app's.
    private func hide(_ scene: UIWindowScene?) {
        guard cover == nil, let scene else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: LockView(lock: self))
        window.isHidden = false
        cover = window
        seal(scene)
    }

    /// What can't be seen can't be heard from VoiceOver either, and no keyboard reaches it.
    private func seal(_ scene: UIWindowScene?) {
        for window in scene?.windows ?? [] where window != cover { window.accessibilityElementsHidden = true }
        cover?.makeKey()
    }

    private func uncover() {
        let windows = cover?.windowScene?.windows.filter { $0 != cover } ?? []
        cover?.isHidden = true
        cover = nil
        for window in windows { window.accessibilityElementsHidden = false }
        windows.first?.makeKey()
    }
}

private struct LockView: View {
    let lock: Lock

    var body: some View {
        Theme.paper.ignoresSafeArea().overlay(alignment: .bottom) {
            if lock.isLocked {
                Button { Task { await lock.unlock() } } label: { Text("Unlock").fontWeight(.bold).frame(maxWidth: .infinity, minHeight: 52).contentShape(.rect) }
                    .buttonStyle(Slab())
                    .padding(20)
            }
        }
    }
}
