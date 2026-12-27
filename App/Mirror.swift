import ADBKit
import Foundation
import MediaKit
import Observation
import ScrcpyProtocol
import ScrcpySession

@MainActor @Observable
final class Mirror {
    enum Phase: Equatable {
        case creatingDisplay
        case starting
        case running
        case ended(String?)
    }

    struct Stats: Equatable {
        var codec = "…"
        var width = 0
        var height = 0
        var packets = 0
        var keyFrames = 0
        var bytes = 0
    }

    private(set) var phase = Phase.creatingDisplay
    private(set) var deviceName = ""
    private(set) var video = Stats()
    private(set) var audio = Stats()
    private(set) var megabitsPerSecond = 0.0
    private(set) var framesPerSecond = 0

    private(set) var input: MirrorInput?
    /// Input positions must always agree with this size.
    private(set) var videoSize = (width: 0, height: 0)

    let renderer = VideoRenderer()
    let displaySize: DisplaySize
    let options: ServerOptions

    private let clipboard: ClipboardSync

    private var task: Task<Void, Never>?

    /// - Parameter previous: Its cleanup must be complete first.
    init(
        connection: ADBConnection, options: ServerOptions, displaySize: DisplaySize, clipboard: ClipboardSync,
        after previous: Mirror? = nil
    ) {
        self.displaySize = displaySize
        self.options = options
        self.clipboard = clipboard
        previous?.stop()
        task = Task {
            await previous?.task?.value
            await run(connection)
        }
    }

    func stop() { task?.cancel() }

    private func run(_ connection: ADBConnection) async {
        do {
            let display = try await VirtualDisplay.create(on: connection, size: displaySize)
            phase = .starting
            var options = options
            options.displayID = display.id
            let result: Result<String, any Error>
            do {
                let session = try await ScrcpySession.start(on: connection, options: options)
                result = .success(await play(session))
            } catch {
                result = .failure(error)
            }
            // Unstructured, because a cancelled task cannot wait for the cleanup.
            await Task { await display.remove() }.value
            phase = .ended(Task.isCancelled ? nil : try result.get())
        } catch {
            phase = .ended(Task.isCancelled ? nil : error.localizedDescription)
        }
    }

    /// Returns the cause of the end.
    private func play(_ session: ScrcpySession) async -> String {
        deviceName = session.deviceName
        input = session.input.map(MirrorInput.init)
        input?.onPaste = { [clipboard] in clipboard.didPaste($0) }
        defer { input = nil }
        phase = .running

        let counter = StreamCounter()
        let publisher = Task { await publish(counter) }
        let messages = Task {
            try? await session.readMessages { [clipboard] message in
                if case .clipboard(let text) = message { await clipboard.receive(text) }
            }
        }
        if options.clipboardSync, let input { clipboard.start(input) }

        // An audio error does not stop the mirror.
        let player = AudioPlayer()
        let audio = Task.detached(priority: .high) {
            guard let stream = session.audio else { return counter.update(false) { $0.codec = "off" } }
            try? await Self.read(stream, counter, isVideo: false) { start in
                guard case .audio(let codec) = start else { return { _ in } }
                let decoder = AudioDecoder(codec: codec)
                player.start()
                return { packet in
                    if !packet.isConfig, let sound = decoder.decode(packet.data) { player.play(sound) }
                }
            }
        }
        let renderer = renderer
        let video = Task.detached(priority: .high) {
            do {
                try await Self.read(session.video, counter, isVideo: true) { start in
                    guard case .video(let codec) = start else { return { _ in } }
                    let decoder = VideoDecoder(codec: codec, onFrame: renderer.show) { session.requestKeyFrame() }
                    return { decoder.decode($0.data, isKeyFrame: $0.isKeyFrame) }
                } onSize: { width, height in
                    await self.setVideoSize(width, height)
                }
                return "The phone stopped the mirror."
            } catch {
                return error.localizedDescription
            }
        }
        let failure = await withTaskCancellationHandler { await video.value } onCancel: { video.cancel() }
        audio.cancel()
        publisher.cancel()
        messages.cancel()
        await Task { await session.stop() }.value
        await audio.value  // The audio task can start the player at this time.
        player.stop()
        return failure
    }

    private func setVideoSize(_ width: Int, _ height: Int) { videoSize = (width, height) }

    private func publish(_ counter: StreamCounter) async {
        var last = Stats()
        var lastTime = ContinuousClock.now
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            (video, audio) = counter.values
            let now = ContinuousClock.now
            let seconds = (now - lastTime) / .seconds(1)
            framesPerSecond = Int((Double(video.packets - last.packets) / seconds).rounded())
            megabitsPerSecond = Double(video.bytes - last.bytes) * 8 / 1_000_000 / seconds
            (last, lastTime) = (video, now)
        }
    }

    private nonisolated static func read(
        _ stream: MediaStream, _ counter: StreamCounter, isVideo: Bool,
        makeConsumer: (StreamStart) -> (MediaPacket) -> Void,
        onSize: (Int, Int) async -> Void = { _, _ in }
    ) async throws {
        var stream = stream
        let start = try await stream.start()
        let codec: String
        switch start {
        case .video(let value): codec = value.rawValue
        case .audio(let value): codec = value.rawValue
        case .disabled: codec = "not available"
        case .failed, .unknown:
            counter.update(isVideo) { $0.codec = "failed" }
            throw ADBError.protocolViolation("the stream did not start")
        }
        counter.update(isVideo) { $0.codec = codec }
        if start == .disabled { return }
        let consume = makeConsumer(start)
        while let event = try await stream.next() {
            if case .packet(let packet) = event { consume(packet) }
            if case .size(let width, let height) = event { await onSize(width, height) }
            counter.update(isVideo) {
                switch event {
                case .size(let width, let height): ($0.width, $0.height) = (width, height)
                case .packet(let packet):
                    $0.bytes += packet.data.count
                    if !packet.isConfig { $0.packets += 1 }
                    if packet.isKeyFrame { $0.keyFrames += 1 }
                }
            }
        }
    }
}

/// Counts on a background thread, so packets do not wait for the UI.
private final class StreamCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var video = Mirror.Stats()
    private var audio = Mirror.Stats()

    var values: (Mirror.Stats, Mirror.Stats) { lock.withLock { (video, audio) } }

    func update(_ isVideo: Bool, _ change: (inout Mirror.Stats) -> Void) {
        lock.withLock { if isVideo { change(&video) } else { change(&audio) } }
    }
}
