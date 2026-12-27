import ADBKit
import Foundation
import ScrcpyProtocol

public struct MediaPacket: Equatable, Sendable {
    public var data: Data
    /// In microseconds. Nil for codec configuration.
    public var timestamp: UInt64?
    public var isKeyFrame: Bool

    public var isConfig: Bool { timestamp == nil }
}

public enum MediaEvent: Equatable, Sendable {
    case size(width: Int, height: Int)
    case packet(MediaPacket)
}

/// Use only one reader.
public struct MediaStream: Sendable {
    private var reader: ADBStreamReader

    init(_ reader: ADBStreamReader) { self.reader = reader }

    /// Call one time, before `next()`.
    public mutating func start() async throws -> StreamStart {
        guard let data = try await reader.read(StreamStart.size) else { throw ADBError.connectionClosed }
        return StreamStart(data)
    }

    /// Returns nil at the end.
    public mutating func next() async throws -> MediaEvent? {
        guard let data = try await reader.read(StreamHeader.size) else { return nil }
        switch StreamHeader(data) {
        case .session(let width, let height):
            return .size(width: width, height: height)
        case .packet(let size, let timestamp, let isKeyFrame):
            guard let payload = try await reader.read(size) else { throw ADBError.connectionClosed }
            return .packet(MediaPacket(data: payload, timestamp: timestamp, isKeyFrame: isKeyFrame))
        case nil:
            throw ADBError.protocolViolation("bad scrcpy packet header")
        }
    }
}
