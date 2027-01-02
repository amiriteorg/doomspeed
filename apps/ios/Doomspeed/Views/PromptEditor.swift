import DoomCore
import SwiftUI
import UIKit

/// A text view that grows with its text and marks the words that were understood. What is typed goes straight to the thread: SwiftUI
/// only has something to do when the field gets another line, or when a draft comes from somewhere else.
struct PromptEditor: UIViewRepresentable {
    let thread: ThreadModel
    /// When this changes, the thread has a draft that isn't in the field yet.
    let given: Int
    @Binding var isFocused: Bool
    /// The first words of a thread stand on the empty screen as large as they will in the thread.
    var isLarge = false
    /// Return on a keyboard with real keys. The one on the screen starts a new line.
    var onReturn: () -> Void

    private var limit: CGFloat { isLarge ? 280 : 168 }
    private var style: UIFont.TextStyle { isLarge ? Theme.command : .body }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PromptTextView {
        let view = PromptTextView()
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: style)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.tintColor = UIColor(Theme.light)
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.showsVerticalScrollIndicator = false
        view.accessibilityLabel = "Message"
        view.accessibilityIdentifier = "prompt"
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: PromptTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        view.onReturn = onReturn
        if coordinator.style != style {
            coordinator.style = style
            view.font = .preferredFont(forTextStyle: style)
            view.invalidateIntrinsicContentSize()
        }
        // The thread has everything that was typed, so this is never what somebody is writing right now.
        if view.text != thread.draft {
            view.text = thread.draft
            view.selectedRange = NSRange(location: view.text.utf16.count, length: 0)
            coordinator.colour(view)
        }
        guard isFocused != view.isFirstResponder else { return }
        DispatchQueue.main.async {
            // A tap can have changed it since. Then the keyboard would leave right after it came.
            switch (coordinator.parent.isFocused, view.isFirstResponder) {
            case (true, false): view.becomeFirstResponder()
            case (false, true): view.resignFirstResponder()
            default: break
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: PromptTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        return CGSize(width: width, height: height(of: view, width: width))
    }

    private func height(of view: PromptTextView, width: CGFloat) -> CGFloat {
        min(ceil(view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height), limit)
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: PromptEditor
        private var coloured: [Range<Int>]?

        var style: UIFont.TextStyle

        init(_ parent: PromptEditor) {
            self.parent = parent
            style = parent.style
        }

        func textViewDidChange(_ view: UITextView) {
            parent.thread.type(view.text)
            colour(view)
            guard let view = view as? PromptTextView, parent.height(of: view, width: view.bounds.width) != view.bounds.height else { return }
            view.invalidateIntrinsicContentSize()
        }

        /// When a sheet closes, iOS gives the keyboard back to whoever had it before. Only the app says who gets it.
        func textViewShouldBeginEditing(_ view: UITextView) -> Bool { parent.isFocused || view.window?.rootViewController?.presentedViewController == nil }
        func textViewDidBeginEditing(_ view: UITextView) { if !parent.isFocused { parent.isFocused = true } }
        func textViewDidEndEditing(_ view: UITextView) { if parent.isFocused { parent.isFocused = false } }

        /// The words that were understood stay dark.
        func colour(_ view: UITextView) {
            let understood = parent.thread.reading?.understood
            guard understood != nil || coloured != nil, view.markedTextRange == nil else { return }
            coloured = understood
            let storage = view.textStorage
            storage.beginEditing()
            storage.addAttribute(.foregroundColor, value: understood == nil ? UIColor.label : UIColor.tertiaryLabel, range: NSRange(location: 0, length: storage.length))
            for range in understood ?? [] where range.upperBound <= storage.length {
                storage.addAttribute(.foregroundColor, value: UIColor.label, range: NSRange(location: range.lowerBound, length: range.count))
            }
            storage.endEditing()
            view.typingAttributes = [.font: UIFont.preferredFont(forTextStyle: style), .foregroundColor: UIColor.label]
        }
    }
}

final class PromptTextView: UITextView {
    var onReturn: () -> Void = {}

    override func caretRect(for position: UITextPosition) -> CGRect {
        var rect = super.caretRect(for: position)
        rect.size.width = Theme.caret
        return rect
    }

    override var keyCommands: [UIKeyCommand]? {
        let send = UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(send))
        send.wantsPriorityOverSystemBehavior = true
        return [send]
    }

    @objc private func send() { onReturn() }
}
