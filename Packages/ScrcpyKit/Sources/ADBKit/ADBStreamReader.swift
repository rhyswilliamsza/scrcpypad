import Foundation

public struct ADBStreamReader: Sendable {
    private let stream: ADBStream
    private var chunk = Data()

    public init(_ stream: ADBStream) { self.stream = stream }

    /// Returns nil at the end. Throws `.connectionClosed` if the data is not complete.
    public mutating func read(_ count: Int) async throws -> Data? {
        if chunk.count >= count, count > 0 { return take(count) }
        var result = Data(capacity: count)
        while result.count < count {
            if chunk.isEmpty {
                guard let next = try await stream.read() else {
                    if result.isEmpty { return nil }
                    throw ADBError.connectionClosed
                }
                chunk = next
            }
            result.append(take(min(count - result.count, chunk.count)))
        }
        return result
    }

    private mutating func take(_ count: Int) -> Data {
        let piece = chunk.prefix(count)
        chunk = chunk.dropFirst(count)
        // A copy, so the indices start at 0 and the large chunk is released.
        return Data(piece)
    }
}
