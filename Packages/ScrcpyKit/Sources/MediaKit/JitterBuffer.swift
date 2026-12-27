import Foundation

/// Wi-Fi audio arrives irregularly. Waits for `target` frames before it plays, and when it becomes
/// empty. Above `limit`, removes the oldest frames until `target` frames stay.
final class JitterBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let target: Int
    private let limit: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let capacity: Int
    private var start = 0
    private var count = 0
    private var isPlaying = false

    init(target: Int, limit: Int) {
        (self.target, self.limit) = (target, limit)
        capacity = limit * 2
        left = .allocate(capacity: capacity)
        right = .allocate(capacity: capacity)
        left.initialize(repeating: 0, count: capacity)
        right.initialize(repeating: 0, count: capacity)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    func write(_ newLeft: UnsafePointer<Float>, _ newRight: UnsafePointer<Float>, count newCount: Int) {
        guard newCount <= capacity - limit else { return }
        lock.lock()
        defer { lock.unlock() }
        for index in 0..<newCount {
            let place = (start + count + index) % capacity
            left[place] = newLeft[index]
            right[place] = newRight[index]
        }
        count += newCount
        if count > limit { drop(count - target) }
    }

    /// Writes silence if there is no sound.
    func read(_ outLeft: UnsafeMutablePointer<Float>, _ outRight: UnsafeMutablePointer<Float>, count wanted: Int) {
        lock.lock()
        defer { lock.unlock() }
        if count >= target { isPlaying = true }
        let available = isPlaying ? min(wanted, count) : 0
        for index in 0..<available {
            let place = (start + index) % capacity
            outLeft[index] = left[place]
            outRight[index] = right[place]
        }
        for index in available..<wanted { (outLeft[index], outRight[index]) = (0, 0) }
        drop(available)
        if available < wanted { isPlaying = false }
    }

    private func drop(_ frames: Int) {
        start = (start + frames) % capacity
        count -= frames
    }
}
