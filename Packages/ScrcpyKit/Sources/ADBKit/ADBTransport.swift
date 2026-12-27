import Foundation
import Network
import Security

protocol ADBTransport: AnyObject, Sendable {
    var isEncrypted: Bool { get }
    /// Synchronous, so the bytes stay in the sequence of the calls.
    func send(_ data: Data, completion: @escaping @Sendable (ADBError?) -> Void)
    func receive(exactly count: Int) async throws -> Data
    func cancel()
}

final class NetworkTransport: ADBTransport {
    private let connection: NWConnection
    private let handshake: HandshakeContext?

    /// - Parameter directTLS: True for pairing. If false, `ADBHandshakeFramer` makes the decision.
    init(to endpoint: NWEndpoint, key: ADBKey, directTLS: Bool) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        // Finds a lost connection in approximately 15 seconds.
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 5

        let tls = Self.tlsOptions(key: key)
        if directTLS {
            handshake = nil
            connection = NWConnection(to: endpoint, using: NWParameters(tls: tls, tcp: tcp))
        } else {
            let context = HandshakeContext(tls: tls)
            let framer = NWProtocolFramer.Options(definition: ADBHandshakeFramer.definition)
            framer[HandshakeContext.key] = context
            let parameters = NWParameters(tls: nil, tcp: tcp)
            parameters.defaultProtocolStack.applicationProtocols.insert(framer, at: 0)
            handshake = context
            connection = NWConnection(to: endpoint, using: parameters)
        }
    }

    private static func tlsOptions(key: ADBKey) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_local_identity(options, sec_identity_create(key.identity)!)
        // Devices use self-signed certificates, so there is nothing to examine. SPAKE2 protects the
        // pairing.
        sec_protocol_options_set_verify_block(options, { _, _, complete in complete(true) }, .global())
        return tls
    }

    var isEncrypted: Bool { handshake?.didStartTLS ?? true }

    func connect() async throws {
        let once = OnceContinuation<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                once.set(continuation)
                connection.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        once.resume(.success(()))
                    case .waiting(let error):
                        // A refused connection does not recover. The timeout controls all other
                        // errors, because the user can accept the network prompt.
                        if case .posix(let code) = error, [.ECONNREFUSED, .EHOSTUNREACH, .EHOSTDOWN].contains(code) {
                            once.resume(.failure(Self.map(error)))
                            self?.cancel()
                        } else if self?.connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                            once.resume(.failure(ADBError.localNetworkDenied))
                            self?.cancel()
                        }
                    case .failed(let error):
                        once.resume(.failure(Self.map(error)))
                        self?.cancel()
                    case .cancelled:
                        once.resume(.failure(ADBError.connectionClosed))
                    default:
                        break
                    }
                }
                connection.start(queue: DispatchQueue(label: "adb.transport", qos: .userInteractive))
            }
        } onCancel: {
            cancel()
        }
    }

    func send(_ data: Data, completion: @escaping @Sendable (ADBError?) -> Void) {
        connection.send(content: data, completion: .contentProcessed { completion($0.map(Self.map)) })
    }

    func receive(exactly count: Int) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                    if let data, data.count == count {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(throwing: error.map(Self.map) ?? ADBError.connectionClosed)
                    }
                }
            }
        } onCancel: {
            cancel()
        }
    }

    func cancel() { connection.cancel() }

    /// The exporter of RFC 8446.
    func exportKeyingMaterial(label: [UInt8], length: Int) throws -> Data {
        guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
            let secret = label.withUnsafeBytes({
                sec_protocol_metadata_create_secret(
                    metadata.securityProtocolMetadata, label.count,
                    $0.baseAddress!.assumingMemoryBound(to: CChar.self), length)
            })
        else { throw ADBError.crypto("no key material") }
        let data = Data(copying: secret as DispatchData)
        guard data.count == length else { throw ADBError.crypto("short key material") }
        return data
    }

    private static func map(_ error: NWError) -> ADBError {
        switch error {
        case .tls(errSSLPeerBadCert), .tls(errSSLPeerUnsupportedCert), .tls(errSSLPeerCertRevoked),
            .tls(errSSLPeerCertExpired), .tls(errSSLPeerCertUnknown), .tls(errSSLPeerUnknownCA),
            .tls(errSSLPeerAccessDenied):
            .notPaired
        case .tls:
            .connectionClosed
        case .posix(.ECONNRESET), .posix(.ENOTCONN), .posix(.EPIPE), .posix(.ECANCELED), .posix(.ENODATA):
            .connectionClosed
        case .posix(.ETIMEDOUT):
            .timedOut
        case .posix(let code):
            .connectionFailed(String(cString: strerror(code.rawValue)))
        default:
            .connectionFailed(error.localizedDescription)
        }
    }
}

/// Resumes a maximum of one time. Thread-safe.
final class OnceContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?

    func set(_ continuation: CheckedContinuation<T, any Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func resume(_ result: Result<T, any Error>) {
        lock.withLock {
            defer { continuation = nil }
            return continuation
        }?.resume(with: result)
    }
}

final class HandshakeContext: @unchecked Sendable {
    static let key = "ADBHandshakeContext"
    let tls: NWProtocolTLS.Options
    private let lock = NSLock()
    private var startedTLS = false

    init(tls: NWProtocolTLS.Options) { self.tls = tls }

    var didStartTLS: Bool {
        get { lock.withLock { startedTLS } }
        set { lock.withLock { startedTLS = newValue } }
    }
}

/// Sends our CNXN. If the device asks for TLS, answers and puts TLS above itself. Then all bytes go
/// through.
final class ADBHandshakeFramer: NWProtocolFramerImplementation {
    static let label = "ADB handshake"
    static let definition = NWProtocolFramer.Definition(implementation: ADBHandshakeFramer.self)

    init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        framer.writeOutput(data: ADBPacket.connect.encoded())
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        let size = ADBPacket.headerSize
        var wantsTLS = false
        var length = size
        let parsed = framer.parseInput(minimumIncompleteLength: size, maximumLength: size) { buffer, _ in
            guard let buffer, buffer.count >= size else { return 0 }
            // `ADBConnection` rejects this header.
            let header = try? ADBPacket.Header(Data(buffer))
            wantsTLS = header?.command == .stls
            length = size + (header?.length ?? 0)
            return wantsTLS ? size : 0
        }
        guard parsed else { return size }

        if wantsTLS {
            guard let context = framer.options[HandshakeContext.key] as? HandshakeContext else {
                framer.markFailed(error: .posix(.EINVAL))
                return 0
            }
            framer.writeOutput(data: ADBPacket.startTLS.encoded())
            do {
                try framer.prependApplicationProtocol(options: context.tls)
            } catch {
                framer.markFailed(error: .posix(.EPROTO))
                return 0
            }
            context.didStartTLS = true
        }
        framer.markReady()
        if !wantsTLS {
            // The pass-through mode does not include this packet.
            _ = framer.deliverInputNoCopy(
                length: length, message: NWProtocolFramer.Message(instance: framer), isComplete: false)
        }
        framer.passThroughInput()
        framer.passThroughOutput()
        return 0
    }

    func handleOutput(
        framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool
    ) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}
}

extension Data {
    init(copying dispatchData: DispatchData) {
        self.init()
        dispatchData.enumerateBytes { buffer, _, _ in append(contentsOf: buffer) }
    }
}
