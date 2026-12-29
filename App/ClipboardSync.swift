import ScrcpyProtocol
import UIKit

/// Reads each copy only once, because iPadOS can ask the user each time.
@MainActor
final class ClipboardSync {
    private weak var input: MirrorInput?
    private var seenChange = -1
    /// Prevents the return of a text to its source.
    private var lastText: String?

    init() {
        for name in [UIApplication.didBecomeActiveNotification, UIPasteboard.changedNotification, .macAppDidBecomeActive] {
            NotificationCenter.default.addObserver(self, selector: #selector(sendIfChanged), name: name, object: nil)
        }
    }

    func start(_ input: MirrorInput) {
        self.input = input
        sendIfChanged()
    }

    @objc private func sendIfChanged() {
        let clipboard = UIPasteboard.general
        guard let input, UIApplication.shared.applicationState == .active, clipboard.changeCount != seenChange else { return }
        // Set this first - the prompt makes the app inactive, then active.
        seenChange = clipboard.changeCount
        guard clipboard.hasStrings, let text = clipboard.string, !text.isEmpty, text != lastText else { return }
        lastText = text
        input.send([.setClipboard(text, paste: false)])
    }

    /// The app replaced the clipboard of the phone with this text.
    func didPaste(_ text: String) { lastText = text }

    func receive(_ text: String) {
        guard !text.isEmpty, text != lastText else { return }
        lastText = text
        UIPasteboard.general.string = text
        seenChange = UIPasteboard.general.changeCount
    }
}
