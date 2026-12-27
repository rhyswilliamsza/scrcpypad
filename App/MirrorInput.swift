import GameController
import Observation
import ScrcpyProtocol
import ScrcpySession

@MainActor
final class MirrorInput {
    private let queue: InputQueue
    private var keyboard = HIDKeyboard()
    private var hasKeyboard = false
    let usesHardwareKeyboard = MirrorSettings.load().usesHardwareKeyboard
    /// Called with the new clipboard text of the phone.
    var onPaste: (String) -> Void = { _ in }
    private var observers: [Task<Void, Never>] = []

    init(_ queue: InputQueue) {
        self.queue = queue
        // Android hides its on-screen keyboard if a physical keyboard is connected. Android also
        // needs time to find a keyboard - connect it early.
        if GCKeyboard.coalesced != nil { connectKeyboard() }
        observers = [
            Task { [weak self] in
                guard MirrorSettings.load().keepsDeviceAwake else { return }
                // Android stays awake after a key press. This key has no other effect. The shortest
                // screen timeout is 15 seconds.
                while (try? await Task.sleep(for: .seconds(10))) != nil { self?.tap(.unknown) }
            },
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: .GCKeyboardDidConnect).map({ _ in }) {
                    self?.connectKeyboard()
                }
            },
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: .GCKeyboardDidDisconnect).map({ _ in }) {
                    if GCKeyboard.coalesced == nil { self?.disconnectKeyboard() }
                }
            },
        ]
    }

    isolated deinit { observers.forEach { $0.cancel() } }

    func send(_ messages: [ControlMessage]) { queue.send(messages) }

    // MARK: Buttons

    func back() { send([.backOrScreenOn(.down), .backOrScreenOn(.up)]) }
    func home() { tap(.home) }
    func appSwitch() { tap(.appSwitch) }
    func tap(_ key: ControlMessage.Key) { send([.key(.down, key), .key(.up, key)]) }

    func type(_ text: String) {
        let messages = ControlMessage.typing(text)
        for case .setClipboard(let text, _) in messages { onPaste(text) }
        send(messages)
    }

    // MARK: Hardware keyboard

    func press(_ usage: Int, capsLock: Bool) {
        connectKeyboard()
        send(keyboard.press(usage, capsLock: capsLock))
    }

    func release(_ usage: Int) { send(keyboard.release(usage)) }
    func releaseAllKeys() { send(keyboard.releaseAll()) }

    private func connectKeyboard() {
        guard usesHardwareKeyboard, !hasKeyboard else { return }
        hasKeyboard = true
        keyboard = HIDKeyboard()
        send([HIDKeyboard.create])
    }

    private func disconnectKeyboard() {
        guard hasKeyboard else { return }
        hasKeyboard = false
        send([HIDKeyboard.destroy])
    }
}
