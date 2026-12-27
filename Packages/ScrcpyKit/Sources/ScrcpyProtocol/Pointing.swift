import CoreGraphics

public struct VideoGeometry: Equatable, Sendable {
    let width, height: Int
    let frame: CGRect

    public init?(width: Int, height: Int, in bounds: CGRect) {
        guard width > 0, height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        (self.width, self.height) = (width, height)
        let scale = min(bounds.width / CGFloat(width), bounds.height / CGFloat(height))
        let size = CGSize(width: CGFloat(width) * scale, height: CGFloat(height) * scale)
        frame = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    public func contains(_ point: CGPoint) -> Bool { frame.contains(point) }

    /// Returns the nearest position on the video.
    public func position(of point: CGPoint) -> VideoPosition {
        func map(_ value: CGFloat, _ start: CGFloat, _ length: CGFloat, _ pixels: Int) -> Int {
            max(0, min(pixels - 1, Int(((value - start) / length * CGFloat(pixels)).rounded(.down))))
        }
        return VideoPosition(
            x: map(point.x, frame.minX, frame.width, width), y: map(point.y, frame.minY, frame.height, height),
            width: width, height: height)
    }
}

/// As `--mouse-bind=++++:bhsn` in scrcpy. With Shift, the buttons are Back, Home, recent apps and
/// notifications.
public struct MouseState: Sendable {
    private var pressed: MouseButtons = []
    /// Must not click if the user releases Shift first.
    private var bound: MouseButtons = []

    public init() {}

    public mutating func update(_ buttons: MouseButtons, isShiftDown: Bool, at position: VideoPosition) -> [ControlMessage] {
        var messages: [ControlMessage] = []
        for button in MouseButtons.all {
            let isDown = buttons.contains(button)
            if isDown, !pressed.contains(button), !bound.contains(button) {
                if isShiftDown, button != .left {
                    bound.insert(button)
                    messages += Self.action(button, .down)
                } else {
                    pressed.insert(button)
                    messages.append(.touch(.down, pointer: ControlMessage.mousePointer, position, button: button, buttons: pressed))
                }
            } else if !isDown, bound.contains(button) {
                bound.remove(button)
                messages += Self.action(button, .up)
            } else if !isDown, pressed.contains(button) {
                pressed.remove(button)
                messages.append(.touch(.up, pointer: ControlMessage.mousePointer, position, button: button, buttons: pressed))
            }
        }
        if messages.isEmpty, !pressed.isEmpty {
            messages.append(.touch(.move, pointer: ControlMessage.mousePointer, position, buttons: pressed))
        }
        return messages
    }

    private static func action(_ button: MouseButtons, _ action: ControlMessage.KeyAction) -> [ControlMessage] {
        switch button {
        case .right: [.backOrScreenOn(action)]
        case .middle: [.key(action, .home)]
        case .fourth: [.key(action, .appSwitch)]
        default: action == .down ? [.expandNotifications] : []
        }
    }
}
