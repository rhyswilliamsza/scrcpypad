import Foundation
import Network

public actor ADBConnection {
    public nonisolated let device: ADBDeviceInfo

    /// Above this quantity of unread data, the device waits for our acknowledgement.
    static let readBufferLimit = 4 * 1024 * 1024

    private final class StreamState {
        var remoteID: UInt32 = 0
        var openWaiter: CheckedContinuation<Void, any Error>?

        var received: [Data] = []
        var receivedBytes = 0
        var owesOkay = false
        var readWaiter: CheckedContinuation<Data?, any Error>?

        var canWrite = false
        var writes: [(data: Data, done: CheckedContinuation<Void, any Error>)] = []

        /// The received data stays available.
        var isClosed = false
        var closeError: ADBError?
    }

    private let transport: any ADBTransport
    private let maxPayload: Int
    private let sendsChecksum: Bool
    private var streams: [UInt32: StreamState] = [:]
    /// Cancelled before the device answered. We close them if they open.
    private var abandoned: Set<UInt32> = []
    private var nextID: UInt32 = 1
    private var closedWith: ADBError?
    private var closeWaiters: [CheckedContinuation<ADBError, Never>] = []

    // MARK: Connect

    /// The device selects TLS (Wireless Debugging) or legacy RSA.
    /// - Parameter onAwaitingAuthorization: Called if the user must accept a prompt on the device.
    public static func connect(
        to endpoint: NWEndpoint, key: ADBKey, timeout: Duration = .seconds(10),
        authorizationTimeout: Duration = .seconds(60),
        onAwaitingAuthorization: @escaping @Sendable () -> Void = {}
    ) async throws -> ADBConnection {
        let transport = NetworkTransport(to: endpoint, key: key, directTLS: false)
        do {
            try await withTimeout(timeout) { try await transport.connect() }
            return try await authenticate(
                transport, key: key, timeout: timeout, authorizationTimeout: authorizationTimeout,
                onAwaitingAuthorization: onAwaitingAuthorization)
        } catch {
            transport.cancel()
            throw error
        }
    }

    static func authenticate(
        _ transport: any ADBTransport, key: ADBKey, timeout: Duration, authorizationTimeout: Duration,
        onAwaitingAuthorization: @Sendable () -> Void
    ) async throws -> ADBConnection {
        var triedSignature = false
        var askedUser = false
        while true {
            let packet: ADBPacket
            do {
                packet = try await withTimeout(askedUser ? authorizationTimeout : timeout) {
                    try await ADBPacket.read(from: transport)
                }
            } catch ADBError.connectionClosed where transport.isEncrypted {
                // In TLS 1.3, a rejected client certificate shows only after the handshake.
                throw ADBError.notPaired
            } catch ADBError.connectionClosed where askedUser {
                throw ADBError.notAuthorized
            } catch ADBError.timedOut where askedUser {
                throw ADBError.notAuthorized
            }

            switch packet.command {
            case .cnxn:
                let info = ADBDeviceInfo(
                    banner: String(decoding: packet.payload, as: UTF8.self), isEncrypted: transport.isEncrypted)
                let connection = ADBConnection(
                    transport: transport, device: info, version: packet.arg0, maxPayload: Int(packet.arg1))
                await connection.startReading()
                return connection
            case .auth where packet.arg0 == 1 && !triedSignature:
                triedSignature = true
                let signature = try key.sign(token: packet.payload)
                transport.send(ADBPacket(command: .auth, arg0: 2, arg1: 0, payload: signature).encoded()) { _ in }
            case .auth where packet.arg0 == 1 && !askedUser:
                // The device does not know this key. This shows the prompt.
                askedUser = true
                let line = Data(key.publicKeyLine.utf8) + [0]
                transport.send(ADBPacket(command: .auth, arg0: 3, arg1: 0, payload: line).encoded()) { _ in }
                onAwaitingAuthorization()
            case .auth where askedUser:
                throw ADBError.notAuthorized
            default:
                // The protocol tells us to ignore other packets before CNXN.
                continue
            }
        }
    }

    init(transport: any ADBTransport, device: ADBDeviceInfo, version: UInt32, maxPayload: Int) {
        self.transport = transport
        self.device = device
        self.maxPayload = min(max(maxPayload, ADBPacket.maxPayloadBeforeConnect), ADBPacket.maxPayload)
        sendsChecksum = version < ADBPacket.versionSkipChecksum
    }

    deinit { transport.cancel() }

    private func startReading() {
        let transport = transport
        Task { [weak self] in
            do {
                while true {
                    let packet = try await ADBPacket.read(from: transport)
                    guard let self else { return }
                    await self.handle(packet)
                }
            } catch {
                await self?.shutDown(error as? ADBError ?? .connectionClosed)
            }
        }
    }

    // MARK: Close

    public func close() { shutDown(.connectionClosed) }

    /// Returns the cause of the end.
    public func waitUntilClosed() async -> ADBError {
        if let closedWith { return closedWith }
        return await withCheckedContinuation { closeWaiters.append($0) }
    }

    private func shutDown(_ error: ADBError) {
        guard closedWith == nil else { return }
        closedWith = error
        transport.cancel()
        for state in streams.values { finish(state, error: error) }
        closeWaiters.forEach { $0.resume(returning: error) }
        closeWaiters = []
    }

    /// A nil error is a usual end of data.
    private func finish(_ state: StreamState, error: ADBError?) {
        guard !state.isClosed else { return }
        state.isClosed = true
        state.closeError = error
        state.openWaiter?.resume(throwing: error ?? ADBError.streamClosed)
        state.openWaiter = nil
        if let reader = state.readWaiter {
            state.readWaiter = nil
            if let error { reader.resume(throwing: error) } else { reader.resume(returning: nil) }
        }
        let writes = state.writes
        state.writes = []
        writes.forEach { $0.done.resume(throwing: error ?? ADBError.streamClosed) }
    }

    // MARK: Packets

    private func send(_ command: ADBPacket.Command, _ arg0: UInt32, _ arg1: UInt32, _ payload: Data = Data()) {
        let packet = ADBPacket(command: command, arg0: arg0, arg1: arg1, payload: payload)
        transport.send(packet.encoded(checksum: sendsChecksum)) { [weak self] error in
            guard let error else { return }
            Task { await self?.shutDown(error) }
        }
    }

    private func handle(_ packet: ADBPacket) {
        // arg0 is the stream ID of the sender. arg1 is ours.
        let (remoteID, id) = (packet.arg0, packet.arg1)
        switch packet.command {
        case .okay:
            if abandoned.remove(id) != nil {
                send(.clse, id, remoteID)
                return
            }
            guard let state = streams[id], !state.isClosed else { return }
            if let waiter = state.openWaiter {
                state.openWaiter = nil
                state.remoteID = remoteID
                waiter.resume()
            }
            state.canWrite = true
            pumpWrites(id, state)

        case .wrte:
            guard let state = streams[id], !state.isClosed, state.remoteID == remoteID else { return }
            if let reader = state.readWaiter {
                state.readWaiter = nil
                reader.resume(returning: packet.payload)
            } else {
                state.received.append(packet.payload)
                state.receivedBytes += packet.payload.count
            }
            if state.receivedBytes < Self.readBufferLimit {
                send(.okay, id, remoteID)
            } else {
                state.owesOkay = true
            }

        case .clse:
            if abandoned.remove(id) != nil { return }
            guard let state = streams[id] else { return }
            finish(state, error: nil)

        case .open:
            // Only reverse forwarding uses this. We do not.
            send(.clse, 0, remoteID)

        case .cnxn, .auth, .stls:
            shutDown(.protocolViolation("unexpected handshake packet"))
        }
    }

    // MARK: Streams

    /// For example `shell:ls` or `localabstract:name`.
    public func open(_ service: String) async throws -> ADBStream {
        if let closedWith { throw closedWith }
        let payload = Data(service.utf8) + [0]
        guard payload.count <= maxPayload else { throw ADBError.serviceRefused("command is too long") }

        let id = nextID
        nextID = nextID == .max ? 1 : nextID + 1
        let state = StreamState()
        streams[id] = state
        send(.open, id, 0, payload)

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled {
                        abandon(id)
                        continuation.resume(throwing: CancellationError())
                    } else {
                        state.openWaiter = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelOpen(id) }
            }
        } catch {
            streams[id] = nil
            throw error as? ADBError == .streamClosed ? ADBError.serviceRefused(service) : error
        }
        return ADBStream(connection: self, id: id)
    }

    private func cancelOpen(_ id: UInt32) {
        guard let state = streams[id], let waiter = state.openWaiter else { return }
        state.openWaiter = nil
        abandon(id)
        waiter.resume(throwing: CancellationError())
    }

    /// Do this before `open` continues, because the device can answer first.
    private func abandon(_ id: UInt32) {
        streams[id] = nil
        abandoned.insert(id)
    }

    func read(_ id: UInt32) async throws -> Data? {
        guard let state = streams[id] else { throw ADBError.streamClosed }
        if !state.received.isEmpty {
            let data = state.received.removeFirst()
            state.receivedBytes -= data.count
            if state.owesOkay, !state.isClosed, state.receivedBytes < Self.readBufferLimit {
                state.owesOkay = false
                send(.okay, id, state.remoteID)
            }
            return data
        }
        if state.isClosed {
            if let error = state.closeError { throw error }
            return nil
        }
        precondition(state.readWaiter == nil, "an ADBStream supports one reader at a time")
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    state.readWaiter = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelRead(id) }
        }
    }

    private func cancelRead(_ id: UInt32) {
        guard let state = streams[id], let waiter = state.readWaiter else { return }
        state.readWaiter = nil
        waiter.resume(throwing: CancellationError())
    }

    func write(_ data: Data, to id: UInt32) async throws {
        guard !data.isEmpty else { return }
        guard let state = streams[id], !state.isClosed else { throw ADBError.streamClosed }
        try await withCheckedThrowingContinuation { continuation in
            state.writes.append((data, continuation))
            pumpWrites(id, state)
        }
    }

    private func pumpWrites(_ id: UInt32, _ state: StreamState) {
        guard state.canWrite, let next = state.writes.first else { return }
        state.canWrite = false
        send(.wrte, id, state.remoteID, next.data.prefix(maxPayload))
        let rest = next.data.dropFirst(maxPayload)
        if rest.isEmpty {
            state.writes.removeFirst()
            next.done.resume()
        } else {
            state.writes[0].data = rest
        }
    }

    func closeStream(_ id: UInt32) {
        guard let state = streams.removeValue(forKey: id) else { return }
        if !state.isClosed {
            send(.clse, id, state.remoteID)
            finish(state, error: .streamClosed)
        }
    }
}

/// Closes automatically when it has no owner.
public final class ADBStream: Sendable {
    private let connection: ADBConnection
    private let id: UInt32

    init(connection: ADBConnection, id: UInt32) {
        self.connection = connection
        self.id = id
    }

    deinit {
        Task { [connection, id] in await connection.closeStream(id) }
    }

    /// Returns nil at the end. Use only one reader.
    public func read() async throws -> Data? { try await connection.read(id) }

    /// Returns after the network accepts the data. Writes stay in sequence.
    public func write(_ data: Data) async throws { try await connection.write(data, to: id) }

    public func close() async { await connection.closeStream(id) }
}
