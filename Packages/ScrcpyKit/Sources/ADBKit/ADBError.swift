import Foundation

public enum ADBError: Error, Equatable, Sendable {
    case connectionFailed(String)
    case connectionClosed
    case timedOut
    /// The device rejected our TLS certificate.
    case notPaired
    /// The user did not accept the legacy prompt.
    case notAuthorized
    case wrongPairingCode
    case invalidPairingCode
    case localNetworkDenied
    case serviceRefused(String)
    case streamClosed
    case pushFailed(String)
    case protocolViolation(String)
    case crypto(String)
}

extension ADBError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let reason): "Connection failed: \(reason)"
        case .connectionClosed: "The phone closed the connection."
        case .timedOut: "The phone did not answer."
        case .notPaired: "The phone is not paired."
        case .notAuthorized: "The phone did not allow debugging."
        case .wrongPairingCode: "Incorrect code. The phone shows a new code each time."
        case .invalidPairingCode: "The code must have 6 digits."
        case .localNetworkDenied: "Turn on Local Network for ScrcpyPad in Settings."
        case .serviceRefused(let service): "The phone did not start “\(service)”."
        case .streamClosed: "The stream is closed."
        case .pushFailed(let reason): "File copy failed: \(reason)"
        case .protocolViolation(let detail): "Incorrect data from the phone: \(detail)"
        case .crypto(let detail): "Encryption error: \(detail)"
        }
    }
}

func withTimeout<T: Sendable>(
    _ duration: Duration, _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: operation)
        group.addTask {
            try await Task.sleep(for: duration)
            throw ADBError.timedOut
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
