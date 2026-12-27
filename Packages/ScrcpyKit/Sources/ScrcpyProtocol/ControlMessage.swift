import Foundation

/// The server ignores a position if the video size is not current.
public struct VideoPosition: Equatable, Sendable {
    public var x, y, width, height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        (self.x, self.y, self.width, self.height) = (x, y, width, height)
    }
}

/// `UIEvent.ButtonMask` uses the same bits.
public struct MouseButtons: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let left = MouseButtons(rawValue: 1)
    public static let right = MouseButtons(rawValue: 2)
    public static let middle = MouseButtons(rawValue: 4)
    public static let fourth = MouseButtons(rawValue: 8)
    public static let fifth = MouseButtons(rawValue: 16)
    static let all: [MouseButtons] = [.left, .right, .middle, .fourth, .fifth]
}

public enum ControlMessage: Equatable, Sendable {
    public enum KeyAction: UInt8, Sendable { case down = 0, up = 1 }
    /// No "cancel", because the server continues to count the finger as down.
    public enum TouchAction: UInt8, Sendable { case down = 0, up = 1, move = 2, hover = 7 }
    public enum Key: UInt32, Sendable { case unknown = 0, home = 3, tab = 61, enter = 66, delete = 67, appSwitch = 187 }

    /// The server uses this pointer ID for a mouse.
    public static let mousePointer = UInt64.max

    case key(KeyAction, Key)
    case text(String)
    case touch(TouchAction, pointer: UInt64, VideoPosition, button: MouseButtons = [], buttons: MouseButtons = [])
    /// In wheel notches. Positive is up and right.
    case scroll(VideoPosition, horizontal: Double, vertical: Double, buttons: MouseButtons = [])
    case backOrScreenOn(KeyAction)
    case expandNotifications
    case setClipboard(String, paste: Bool)
    case createHID(id: UInt16, name: String, descriptor: Data)
    case inputHID(id: UInt16, Data)
    case destroyHID(id: UInt16)
    case resetVideo

    static let textLimit = 300
    static let clipboardLimit = 1 << 18 - 14

    public func encoded() -> Data {
        var data = Data()
        switch self {
        case .key(let action, let key):
            data += [0, action.rawValue]
            data.append(big: key.rawValue)
            data.append(big: UInt32(0))  // Repeat count.
            data.append(big: UInt32(0))  // Modifiers.
        case .text(let text):
            data += [1]
            data.append(text, limit: Self.textLimit)
        case .touch(let action, let pointer, let position, let button, let buttons):
            data += [2, action.rawValue]
            data.append(big: pointer)
            data.append(position)
            data.append(big: action == .up ? 0 : UInt16.max)  // Pressure.
            data.append(big: button.rawValue)
            data.append(big: buttons.rawValue)
        case .scroll(let position, let horizontal, let vertical, let buttons):
            data += [3]
            data.append(position)
            for notches in [horizontal, vertical] {
                data.append(big: Int16(max(-32768, min(32767, notches / 16 * 32768))))
            }
            data.append(big: buttons.rawValue)
        case .backOrScreenOn(let action): data += [4, action.rawValue]
        case .expandNotifications: data += [5]
        case .setClipboard(let text, let paste):
            data += [9]
            data.append(big: UInt64(0))  // No acknowledgement.
            data += [paste ? 1 : 0]
            data.append(text, limit: Self.clipboardLimit)
        case .createHID(let id, let name, let descriptor):
            data += [12]
            data.append(big: id)
            data.append(big: UInt32(0))  // Vendor and product.
            let name = Data(name.utf8.prefix(127))
            data += [UInt8(name.count)] + name
            data.append(big: UInt16(descriptor.count))
            data += descriptor
        case .inputHID(let id, let report):
            data += [13]
            data.append(big: id)
            data.append(big: UInt16(report.count))
            data += report
        case .destroyHID(let id):
            data += [14]
            data.append(big: id)
        case .resetVideo: data += [17]
        }
        return data
    }

    /// Android can type only the characters on its virtual keyboard. Other text is pasted, which
    /// replaces the clipboard of the device.
    public static func typing(_ text: String) -> [ControlMessage] {
        guard text.unicodeScalars.allSatisfy(isTypeable) else { return [.setClipboard(text, paste: true)] }
        var messages: [ControlMessage] = []
        var run = ""
        func flush() {
            if !run.isEmpty { messages.append(.text(run)) }
            run = ""
        }
        for character in text {
            let key: Key? = character.isNewline ? .enter : character == "\t" ? .tab : nil
            if let key {
                flush()
                messages += [.key(.down, key), .key(.up, key)]
            } else {
                if run.utf8.count + character.utf8.count > textLimit { flush() }
                run.append(character)
            }
        }
        flush()
        return messages
    }

    private static func isTypeable(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return scalar.value >= 0x20 && scalar.value != 0x7f || "\n\r\t".unicodeScalars.contains(scalar) }
        // Accents that have a dead key on Android.
        let parts = Array(String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars)
        return parts.count == 2 && parts[0].properties.isAlphabetic && parts[0].isASCII
            && [0x300, 0x301, 0x302, 0x303, 0x308].contains(parts[1].value)
    }
}

extension Data {
    fileprivate mutating func append<T: FixedWidthInteger>(big value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    fileprivate mutating func append(_ position: VideoPosition) {
        append(big: Int32(position.x))
        append(big: Int32(position.y))
        append(big: UInt16(clamping: position.width))
        append(big: UInt16(clamping: position.height))
    }

    /// Cuts between code points.
    fileprivate mutating func append(_ text: String, limit: Int) {
        var text = text[...]
        if text.utf8.count > limit {
            var end = text.utf8.index(text.startIndex, offsetBy: limit)
            while text.utf8[end] & 0xC0 == 0x80 { end = text.utf8.index(before: end) }
            text = text[..<end]
        }
        append(big: UInt32(text.utf8.count))
        append(contentsOf: text.utf8)
    }
}
