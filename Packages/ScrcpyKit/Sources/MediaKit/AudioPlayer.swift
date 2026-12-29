import AVFoundation
import CoreAudio

#if os(iOS)
    import UIKit
#endif

public final class AudioPlayer: @unchecked Sendable {
    /// A delay of 80 ms, with a maximum of 200 ms.
    private let buffer = JitterBuffer(target: 3840, limit: 9600)
    /// Start and stop can be slow. All players use this queue, so a stop cannot occur after the
    /// next start.
    private static let sharedQueue = DispatchQueue(label: "ScrcpyPad.audio")
    private let queue = AudioPlayer.sharedQueue
    private let engine = AVAudioEngine()
    private var isRunning = false
    private var observers: [any NSObjectProtocol] = []

    public init() {
        let node = Self.makeNode(buffer)
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: AudioDecoder.format)
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    public func start() {
        queue.async { [self] in
            guard !isRunning else { return }
            isRunning = true
            observe(.AVAudioEngineConfigurationChange, engine)  // For example, the user connects headphones.
            #if os(iOS)
                // After a call or Siri. Also at their start, when this fails without a problem.
                observe(AVAudioSession.interruptionNotification, nil)
                observe(UIApplication.didBecomeActiveNotification, nil)
                let session = AVAudioSession.sharedInstance()
                try? session.setCategory(.playback, options: .mixWithOthers)
                try? session.setPreferredIOBufferDuration(0.005)
            #endif
            startEngine()
        }
    }

    public func stop() {
        queue.async { [self] in
            guard isRunning else { return }
            isRunning = false
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            engine.stop()
            #if os(iOS)
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
    }

    /// Thread-safe.
    public func play(_ sound: AVAudioPCMBuffer) {
        guard let channels = sound.floatChannelData, sound.format.channelCount == 2 else { return }
        buffer.write(channels[0], channels[1], count: Int(sound.frameLength))
    }

    private func startEngine() {
        guard isRunning, !engine.isRunning else { return }
        #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        try? engine.start()
    }

    private func observe(_ name: Notification.Name, _ object: AnyObject?) {
        observers.append(
            NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
                guard let self else { return }
                queue.async { self.startEngine() }
            })
    }

    /// Not on an actor, because the closure runs on the audio thread.
    private static func makeNode(_ buffer: JitterBuffer) -> AVAudioSourceNode {
        AVAudioSourceNode(format: AudioDecoder.format) { _, _, frameCount, list in
            let channels = UnsafeMutableAudioBufferListPointer(list)
            guard channels.count == 2, let left = channels[0].mData, let right = channels[1].mData else { return noErr }
            buffer.read(
                left.assumingMemoryBound(to: Float.self), right.assumingMemoryBound(to: Float.self), count: Int(frameCount))
            return noErr
        }
    }
}
