import MediaKit
import ScrcpyProtocol
import SwiftUI

struct VideoInputView: UIViewRepresentable {
    let mirror: Mirror
    @Binding var showsKeyboard: Bool

    func makeUIView(context: Context) -> VideoInputUIView { VideoInputUIView() }

    func updateUIView(_ view: VideoInputUIView, context: Context) {
        view.video = mirror.renderer.layer
        view.input = mirror.input
        view.videoSize = mirror.videoSize
        view.onKeyboardHidden = { showsKeyboard = false }
        view.showsKeyboard = showsKeyboard
    }
}

final class VideoInputUIView: UIView, UIKeyInput {
    var input: MirrorInput? {
        didSet {
            guard input !== oldValue else { return }
            // The new server does not know the earlier touches.
            mouse = MouseState()
            mouseTouch = nil
            fingers = [:]
        }
    }
    var videoSize: (width: Int, height: Int) = (0, 0)
    var onKeyboardHidden: () -> Void = {}

    var video: CALayer? {
        didSet {
            guard video !== oldValue else { return }
            oldValue?.removeFromSuperlayer()
            if let video { layer.addSublayer(video) }
            setNeedsLayout()
        }
    }

    private var fingers: [UITouch: UInt64] = [:]
    private var nextFinger: UInt64 = 0
    private var mouse = MouseState()
    /// Nil if the press started outside the video.
    private var mouseTouch: UITouch?
    private var glide: Glide?

    /// Wheel notches for each point. Android scrolls 64 dp for each notch, and 1 dp is 1 point.
    private static let notchesPerPoint = 1.0 / 64
    /// One notch of a mouse wheel is approximately 10 points.
    private static let notchesPerWheelPoint = 1.0 / 10

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        // Hides the bar above the keyboard.
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []

        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
        for (mask, action) in [(UIScrollTypeMask.continuous, #selector(trackpadScroll)), (.discrete, #selector(wheelScroll))] {
            let scroll = UIPanGestureRecognizer(target: self, action: action)
            scroll.allowedScrollTypesMask = mask
            scroll.allowedTouchTypes = []  // A finger on the screen is a touch, not a scroll.
            scroll.cancelsTouchesInView = false
            addGestureRecognizer(scroll)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(willResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(didBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(willResignActive), name: .macWindowDidResignKey, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video?.frame = bounds
        CATransaction.commit()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopGliding() } else { becomeFirstResponder() }
    }

    /// The app gets no key release after it becomes inactive.
    @objc private func willResignActive() {
        stopGliding()
        input?.releaseAllKeys()
    }

    @objc private func didBecomeActive() { if window != nil { becomeFirstResponder() } }

    // MARK: Touches

    private var geometry: VideoGeometry? { VideoGeometry(width: videoSize.width, height: videoSize.height, in: bounds) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { handle(touches, event, .down) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { handle(touches, event, .move) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { handle(touches, event, .up) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { handle(touches, event, .up) }

    private func handle(_ touches: Set<UITouch>, _ event: UIEvent?, _ action: ControlMessage.TouchAction) {
        guard let geometry else { return }
        if action == .down { stopGliding() }
        var messages: [ControlMessage] = []
        for touch in touches {
            let point = touch.location(in: self)
            let position = geometry.position(of: point)
            if touch.type == .indirectPointer {
                if action == .down, geometry.contains(point) { mouseTouch = touch }
                guard touch === mouseTouch else { continue }
                if action == .up { mouseTouch = nil }
                let buttons = action == .up ? [] : MouseButtons(rawValue: UInt32(truncatingIfNeeded: event?.buttonMask.rawValue ?? 1))
                messages += mouse.update(buttons, isShiftDown: event?.modifierFlags.contains(.shift) ?? false, at: position)
            } else if action == .down {
                guard geometry.contains(point) else { continue }
                fingers[touch] = nextFinger
                messages.append(.touch(.down, pointer: nextFinger, position))
                nextFinger += 1
            } else if let finger = fingers[touch] {
                if action == .up { fingers[touch] = nil }
                messages.append(.touch(action, pointer: finger, position))
            }
        }
        input?.send(messages)
    }

    @objc private func hover(_ recognizer: UIHoverGestureRecognizer) {
        let point = recognizer.location(in: self)
        guard recognizer.state == .began || recognizer.state == .changed, let geometry, geometry.contains(point) else { return }
        input?.send([.touch(.hover, pointer: ControlMessage.mousePointer, geometry.position(of: point))])
    }

    // MARK: Scroll

    @objc private func trackpadScroll(_ recognizer: UIPanGestureRecognizer) {
        let point = recognizer.location(in: self)
        if recognizer.state == .began { stopGliding() }
        scroll(by: recognizer.translation(in: self), at: point, scale: Self.notchesPerPoint)
        recognizer.setTranslation(.zero, in: self)
        // Android does not continue a scroll, so the app does.
        if recognizer.state == .ended {
            glide = Glide(velocity: recognizer.velocity(in: self)) { [weak self] in
                self?.scroll(by: $0, at: point, scale: Self.notchesPerPoint)
            }
        }
    }

    @objc private func wheelScroll(_ recognizer: UIPanGestureRecognizer) {
        scroll(by: recognizer.translation(in: self), at: recognizer.location(in: self), scale: Self.notchesPerWheelPoint)
        recognizer.setTranslation(.zero, in: self)
    }

    private func scroll(by distance: CGPoint, at point: CGPoint, scale: Double) {
        guard distance != .zero, let geometry, geometry.contains(point) else { return }
        // UIKit gives the movement of the content. Android needs the opposite.
        input?.send([.scroll(geometry.position(of: point), horizontal: -distance.x * scale, vertical: distance.y * scale)])
    }

    private func stopGliding() {
        glide?.stop()
        glide = nil
    }

    // MARK: Hardware keyboard

    override var canBecomeFirstResponder: Bool { true }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = presses.filter { press in
            guard let key = press.key, let input, input.usesHardwareKeyboard else { return true }
            input.press(key.keyCode.rawValue, capsLock: key.modifierFlags.contains(.alphaShift))
            return false
        }
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) { release(presses) }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { release(presses) }

    private func release(_ presses: Set<UIPress>) {
        for press in presses { if let key = press.key { input?.release(key.keyCode.rawValue) } }
    }

    // MARK: Software keyboard

    var showsKeyboard = false {
        didSet {
            guard showsKeyboard != oldValue else { return }
            if !isFirstResponder { becomeFirstResponder() }
            reloadInputViews()
        }
    }

    /// Hardware keys need a first responder, but this shows the keyboard. An empty view hides it.
    private let noKeyboard = UIView()
    override var inputView: UIView? { showsKeyboard ? nil : noKeyboard }

    /// The "hide" key calls this.
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned, showsKeyboard {
            showsKeyboard = false
            // Not during a SwiftUI update, which can be the cause of this call.
            Task { onKeyboardHidden() }
        }
        return resigned
    }

    var hasText: Bool { true }
    func insertText(_ text: String) { input?.type(text) }
    func deleteBackward() { input?.tap(.delete) }

    // Android corrects the text, and can type only straight quotation marks.
    var autocorrectionType: UITextAutocorrectionType = .no
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
}

/// Continues a scroll after the fingers lift.
@MainActor
private final class Glide: NSObject {
    private var velocity: CGPoint
    private let onMove: (CGPoint) -> Void
    private var link: CADisplayLink?

    init(velocity: CGPoint, onMove: @escaping (CGPoint) -> Void) {
        self.velocity = velocity
        self.onMove = onMove
        super.init()
        link = CADisplayLink(target: self, selector: #selector(step))
        link?.add(to: .main, forMode: .common)
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        guard hypot(velocity.x, velocity.y) > 20 else { return stop() }
        let seconds = link.targetTimestamp - link.timestamp
        onMove(CGPoint(x: velocity.x * seconds, y: velocity.y * seconds))
        let slowdown = pow(UIScrollView.DecelerationRate.normal.rawValue, seconds * 1000)
        velocity = CGPoint(x: velocity.x * slowdown, y: velocity.y * slowdown)
    }
}
