import ADBKit
import Foundation
import ScrcpyProtocol

/// ADB permits one write at a time. Messages collect here during a write, then go out together.
/// Only an old movement can be removed.
public final class InputQueue: @unchecked Sendable {
    private let stream: ADBStream
    private let lock = NSLock()
    private var pending: [ControlMessage] = []
    private var isWriting = false
    private var isClosed = false

    init(_ stream: ADBStream) { self.stream = stream }

    public func send(_ messages: [ControlMessage]) {
        let shouldStart = lock.withLock {
            guard !isClosed, !messages.isEmpty else { return false }
            for message in messages { Self.add(message, to: &pending) }
            defer { isWriting = true }
            return !isWriting
        }
        if shouldStart { Task.detached(priority: .high) { await self.write() } }
    }

    private func write() async {
        while let batch = next() {
            do {
                try await stream.write(batch)
            } catch {
                lock.withLock { (isClosed, pending) = (true, []) }
                return
            }
        }
    }

    private func next() -> Data? {
        lock.withLock {
            guard !pending.isEmpty else {
                isWriting = false
                return nil
            }
            defer { pending = [] }
            return pending.reduce(into: Data()) { $0 += $1.encoded() }
        }
    }

    static func add(_ message: ControlMessage, to pending: inout [ControlMessage]) {
        if let moving = message.movingPointer {
            // Look back past movements of other fingers only.
            for index in pending.indices.reversed() {
                guard let other = pending[index].movingPointer else { break }
                if other == moving {
                    pending[index] = message
                    return
                }
            }
        }
        pending.append(message)
    }
}

extension ControlMessage {
    fileprivate struct MovingPointer: Equatable {
        var id: UInt64
        var action: TouchAction
        var buttons: MouseButtons
    }

    fileprivate var movingPointer: MovingPointer? {
        guard case .touch(let action, let pointer, _, _, let buttons) = self, action == .move || action == .hover else { return nil }
        return MovingPointer(id: pointer, action: action, buttons: buttons)
    }
}
