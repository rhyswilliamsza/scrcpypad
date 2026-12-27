import Foundation

public enum DeviceMessage: Equatable, Sendable {
    case clipboard(String)
    case clipboardAcknowledged(UInt64)
    case outputHID(id: UInt16, Data)

    static let clipboardLimit = 1 << 18 - 5

    /// Returns nil at the end.
    /// - Parameter read: Returns exactly this number of bytes, or nil at the end.
    public static func read(_ read: (Int) async throws -> Data?) async throws -> DeviceMessage? {
        func number(_ size: Int) async throws -> UInt64 {
            guard let data = try await read(size) else { throw Malformed() }
            return data.reduce(0) { $0 << 8 | UInt64($1) }
        }
        func bytes(_ count: Int) async throws -> Data {
            if count == 0 { return Data() }
            guard let data = try await read(count) else { throw Malformed() }
            return data
        }
        guard let type = try await read(1)?.first else { return nil }
        switch type {
        case 0:
            let size = Int(try await number(4))
            guard size <= clipboardLimit else { throw Malformed() }
            return .clipboard(String(decoding: try await bytes(size), as: UTF8.self))
        case 1:
            return .clipboardAcknowledged(try await number(8))
        case 2:
            let id = UInt16(try await number(2))
            return .outputHID(id: id, try await bytes(Int(try await number(2))))
        default:
            throw Malformed()
        }
    }

    public struct Malformed: Error {}
}
