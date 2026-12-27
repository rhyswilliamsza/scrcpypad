import Foundation

/// As `-K` in scrcpy. Android selects the layout and repeats held keys. Keys are USB HID usages, as
/// in `UIKeyboardHIDUsage`.
public struct HIDKeyboard: Sendable {
    public static let id: UInt16 = 1

    /// `SC_HID_KEYBOARD_REPORT_DESC`: 8 modifier bits, a reserved byte, 6 keys, LEDs.
    static let descriptor = Data([
        0x05, 0x01, 0x09, 0x06, 0xA1, 0x01,
        0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
        0x75, 0x08, 0x95, 0x01, 0x81, 0x01,
        0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x75, 0x01, 0x95, 0x05, 0x91, 0x02,
        0x75, 0x03, 0x95, 0x01, 0x91, 0x01,
        0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x15, 0x00, 0x25, 0x65, 0x75, 0x08, 0x95, 0x06, 0x81, 0x00,
        0xC0,
    ])
    public static let create = ControlMessage.createHID(id: id, name: "", descriptor: descriptor)
    public static let destroy = ControlMessage.destroyHID(id: id)

    private static let capsLock = 0x39
    private static let leftCommand = 0xE3
    private static let rightCommand = 0xE7

    private var keys: Set<Int> = []
    private var modifiers: Set<Int> = []
    private var isCapsLockOn = false

    public init() {}

    /// - Parameter capsLock: The state after this key, or nil for no change.
    public mutating func press(_ usage: Int, capsLock: Bool? = nil) -> [ControlMessage] {
        var messages: [ControlMessage] = []
        if let capsLock, capsLock != isCapsLockOn {
            isCapsLockOn = capsLock
            messages += [report(adding: Self.capsLock), report()]
        }
        guard change(usage, isDown: true) else { return messages }
        return messages + [report()]
    }

    public mutating func release(_ usage: Int) -> [ControlMessage] {
        guard change(usage, isDown: false) else { return [] }
        // iPadOS does not always report a key release while Command is down.
        if usage == Self.leftCommand || usage == Self.rightCommand { keys = [] }
        return [report()]
    }

    public mutating func releaseAll() -> [ControlMessage] {
        guard !keys.isEmpty || !modifiers.isEmpty else { return [] }
        (keys, modifiers) = ([], [])
        return [report()]
    }

    /// Returns false if there is no change.
    private mutating func change(_ usage: Int, isDown: Bool) -> Bool {
        switch usage {
        case Self.capsLock: false
        case 0xE0...0xE7: isDown ? modifiers.insert(usage).inserted : modifiers.remove(usage) != nil
        case 0x04...0x65: isDown ? keys.insert(usage).inserted : keys.remove(usage) != nil
        default: false
        }
    }

    private func report(adding extra: Int? = nil) -> ControlMessage {
        var bits: UInt8 = 0
        for modifier in modifiers {
            // Command operates as Control, so iPad shortcuts operate on Android.
            let isCommand = modifier == Self.leftCommand || modifier == Self.rightCommand
            bits |= 1 << UInt8((isCommand ? modifier - 3 : modifier) - 0xE0)
        }
        let down = (keys.union(extra.map { [$0] } ?? [])).sorted().map(UInt8.init)
        // For more than 6 keys, HID puts an error in all positions.
        let slots = down.count > 6 ? Array(repeating: 1, count: 6) : down + Array(repeating: 0, count: 6 - down.count)
        return .inputHID(id: Self.id, Data([bits, 0] + slots))
    }
}
