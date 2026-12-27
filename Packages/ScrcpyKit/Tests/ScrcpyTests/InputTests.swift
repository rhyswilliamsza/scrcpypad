import CoreGraphics
import Foundation
import Testing

@testable import ScrcpyProtocol
@testable import ScrcpySession

@Suite struct InputTests {
    let position = VideoPosition(x: 100, y: 200, width: 1080, height: 1920)

    /// Expected bytes are from test_control_msg_serialize.c in scrcpy.
    @Test func encoding() {
        func bytes(_ message: ControlMessage) -> [UInt8] { Array(message.encoded()) }
        let place: [UInt8] = [0, 0, 0, 0x64, 0, 0, 0, 0xc8, 0x04, 0x38, 0x07, 0x80]

        #expect(bytes(.key(.up, .enter)) == [0, 1, 0, 0, 0, 0x42, 0, 0, 0, 0, 0, 0, 0, 0])  // No repeat count or modifiers.
        #expect(bytes(.text("hello, world!")) == [1, 0, 0, 0, 0x0d] + Array("hello, world!".utf8))
        #expect(bytes(.touch(.down, pointer: 0x1234_5678_8765_4321, position, button: .left, buttons: .left))
            == [2, 0, 0x12, 0x34, 0x56, 0x78, 0x87, 0x65, 0x43, 0x21] + place + [0xff, 0xff, 0, 0, 0, 1, 0, 0, 0, 1])
        #expect(bytes(.scroll(position, horizontal: 16, vertical: -16, buttons: .left))
            == [3] + place + [0x7f, 0xff, 0x80, 0, 0, 0, 0, 1])
        #expect(bytes(.backOrScreenOn(.up)) == [4, 1] && bytes(.expandNotifications) == [5] && bytes(.resetVideo) == [17])
        #expect(bytes(.setClipboard("hello, world!", paste: true))
            == [9, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0x0d] + Array("hello, world!".utf8))
        #expect(bytes(.createHID(id: 42, name: "ABC", descriptor: Data(1...11)))
            == [12, 0, 42, 0, 0, 0, 0, 3, 65, 66, 67, 0, 11] + Array(1...11))
        #expect(bytes(.inputHID(id: 42, Data(1...5))) == [13, 0, 42, 0, 5, 1, 2, 3, 4, 5])
        #expect(bytes(.destroyHID(id: 42)) == [14, 0, 42])
        // Limits - not from scrcpy.
        #expect(bytes(.setClipboard(String(repeating: "é", count: 200_000), paste: false)).count == 1 << 18)
        #expect(bytes(.scroll(position, horizontal: 99, vertical: -99)).dropFirst(13).prefix(4) == [0x7f, 0xff, 0x80, 0])
    }

    @Test func typing() {
        #expect(ControlMessage.typing("Hi é") == [.text("Hi é")])
        #expect(ControlMessage.typing("a\nb") == [.text("a"), .key(.down, .enter), .key(.up, .enter), .text("b")])
        #expect(ControlMessage.typing("ok 👍") == [.setClipboard("ok 👍", paste: true)])
        #expect(ControlMessage.typing("£5") == [.setClipboard("£5", paste: true)])
        #expect(ControlMessage.typing(String(repeating: "a", count: 700)).count == 3)
        #expect(ControlMessage.typing("") == [])
    }

    private func report(_ modifiers: UInt8, _ keys: UInt8...) -> ControlMessage {
        .inputHID(id: 1, Data([modifiers, 0] + keys + Array(repeating: 0, count: 6 - keys.count)))
    }

    @Test func keyboard() {
        #expect(HIDKeyboard.descriptor.count == 63)
        var keyboard = HIDKeyboard()
        #expect(keyboard.press(0xE1) == [report(2)])
        #expect(keyboard.press(0x04) == [report(2, 4)])
        #expect(keyboard.press(0x04) == [] && keyboard.release(0x05) == [])
        #expect(keyboard.press(0x1A) == [report(2, 4, 26)])
        #expect(keyboard.release(0xE1) == [report(0, 4, 26)])
        #expect(keyboard.releaseAll() == [report(0)] && keyboard.releaseAll() == [])
        #expect(keyboard.press(0x100) == [])
        for key in 4..<10 { _ = keyboard.press(key) }
        #expect(keyboard.press(10) == [report(0, 1, 1, 1, 1, 1, 1)])
        #expect(keyboard.release(10) == [report(0, 4, 5, 6, 7, 8, 9)])
    }

    @Test func commandActsAsControl() {
        var keyboard = HIDKeyboard()
        #expect(keyboard.press(0xE3) == [report(1)])
        #expect(keyboard.press(0x06) == [report(1, 6)])
        // There is no release of C.
        #expect(keyboard.release(0xE3) == [report(0)])
        #expect(keyboard.press(0xE7) == [report(0x10)])
    }

    @Test func capsLock() {
        var keyboard = HIDKeyboard()
        #expect(keyboard.press(0x04, capsLock: true) == [report(0, 0x39), report(0), report(0, 4)])
        #expect(keyboard.release(0x04) == [report(0)])
        #expect(keyboard.press(0x05, capsLock: true) == [report(0, 5)])
        #expect(keyboard.release(0x05) == [report(0)])
        #expect(keyboard.press(0x39, capsLock: false) == [report(0, 0x39), report(0)])
        #expect(keyboard.release(0x39) == [])
    }

    @Test func geometry() throws {
        #expect(VideoGeometry(width: 0, height: 5, in: CGRect(x: 0, y: 0, width: 5, height: 5)) == nil)
        // 100-point black bars, left and right.
        let geometry = try #require(VideoGeometry(width: 1000, height: 2000, in: CGRect(x: 0, y: 0, width: 700, height: 1000)))
        func at(_ x: Double, _ y: Double) -> [Int] {
            let position = geometry.position(of: CGPoint(x: x, y: y))
            return [position.x, position.y]
        }
        #expect(at(100, 0) == [0, 0] && at(350, 500) == [500, 1000] && at(599.9, 999.9) == [999, 1999])
        #expect(at(0, 2000) == [0, 1999])
        #expect(!geometry.contains(CGPoint(x: 99, y: 5)) && geometry.contains(CGPoint(x: 101, y: 5)))
    }

    @Test func mouseButtons() {
        let mouse = ControlMessage.mousePointer
        var state = MouseState()
        #expect(state.update(.left, isShiftDown: true, at: position) == [.touch(.down, pointer: mouse, position, button: .left, buttons: .left)])
        #expect(state.update(.left, isShiftDown: false, at: position) == [.touch(.move, pointer: mouse, position, buttons: .left)])
        #expect(state.update([.left, .right], isShiftDown: false, at: position)
            == [.touch(.down, pointer: mouse, position, button: .right, buttons: [.left, .right])])
        #expect(state.update([], isShiftDown: false, at: position) == [
            .touch(.up, pointer: mouse, position, button: .left, buttons: .right),
            .touch(.up, pointer: mouse, position, button: .right, buttons: []),
        ])
        #expect(state.update(.right, isShiftDown: true, at: position) == [.backOrScreenOn(.down)])
        // If the user releases Shift first, there must be no click.
        #expect(state.update(.right, isShiftDown: false, at: position) == [])
        #expect(state.update([], isShiftDown: false, at: position) == [.backOrScreenOn(.up)])
        #expect(state.update(.middle, isShiftDown: true, at: position) == [.key(.down, .home)])
    }

    @Test func queueMergesOnlyMovement() {
        func touch(_ action: ControlMessage.TouchAction, _ pointer: UInt64, _ x: Int) -> ControlMessage {
            .touch(action, pointer: pointer, VideoPosition(x: x, y: 0, width: 9, height: 9))
        }
        var pending: [ControlMessage] = []
        for message in [
            touch(.down, 1, 0), touch(.down, 2, 0), touch(.move, 1, 1), touch(.move, 2, 1), touch(.move, 1, 2),
            touch(.up, 2, 1), touch(.move, 1, 3), touch(.move, 1, 4),
        ] { InputQueue.add(message, to: &pending) }
        #expect(pending == [
            touch(.down, 1, 0), touch(.down, 2, 0), touch(.move, 1, 2), touch(.move, 2, 1), touch(.up, 2, 1), touch(.move, 1, 4),
        ])
    }
}
