import Foundation
import Testing

@testable import ADBKit

/// The device side of a connection in memory.
final class MemoryTransport: ADBTransport, @unchecked Sendable {
    let isEncrypted: Bool
    private let lock = NSLock()
    private var inbound = Data()
    private var waiter: (count: Int, continuation: CheckedContinuation<Data, any Error>)?
    private var isCancelled = false
    private let sent: AsyncStream<ADBPacket>.Continuation
    let sentPackets: AsyncStream<ADBPacket>

    init(isEncrypted: Bool = false) {
        self.isEncrypted = isEncrypted
        (sentPackets, sent) = AsyncStream.makeStream()
    }

    func send(_ data: Data, completion: @escaping @Sendable (ADBError?) -> Void) {
        let header = try! ADBPacket.Header(data.prefix(24))
        sent.yield(ADBPacket(command: header.command, arg0: header.arg0, arg1: header.arg1, payload: Data(data.dropFirst(24))))
        completion(nil)
    }

    func receive(exactly count: Int) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { waiter = (count, continuation) }
                serve()
            }
        } onCancel: {
            cancel()
        }
    }

    func cancel() {
        lock.withLock { isCancelled = true }
        serve()
        sent.finish()
    }

    private func serve() {
        let resume: (() -> Void)? = lock.withLock {
            guard let (count, continuation) = waiter else { return nil }
            if inbound.count >= count {
                let data = Data(inbound.prefix(count))
                inbound = Data(inbound.dropFirst(count))
                waiter = nil
                return { continuation.resume(returning: data) }
            }
            guard isCancelled else { return nil }
            waiter = nil
            return { continuation.resume(throwing: ADBError.connectionClosed) }
        }
        resume?()
    }

    func deliver(_ command: ADBPacket.Command, _ arg0: UInt32, _ arg1: UInt32, _ payload: Data = Data()) {
        lock.withLock { inbound += ADBPacket(command: command, arg0: arg0, arg1: arg1, payload: payload).encoded() }
        serve()
    }
}

@Suite(.timeLimit(.minutes(1))) struct ConnectionTests {
    let transport = MemoryTransport()

    func connect(maxPayload: UInt32 = 1 << 20) async throws -> ADBConnection {
        transport.deliver(.cnxn, 0x0100_0001, maxPayload, Data("device::features=shell_v2".utf8))
        return try await ADBConnection.authenticate(
            transport, key: EncodingTests.key, timeout: .seconds(5), authorizationTimeout: .seconds(5),
            onAwaitingAuthorization: {})
    }

    /// `remoteID` is the ID on the device side.
    func open(
        _ connection: ADBConnection, remoteID: UInt32, _ packets: inout AsyncStream<ADBPacket>.Iterator
    ) async throws -> (stream: ADBStream, id: UInt32) {
        async let stream = connection.open("test:")
        let request = try #require(await packets.next())
        #expect(request.command == .open && request.payload == Data("test:\0".utf8))
        transport.deliver(.okay, remoteID, request.arg0)
        return (try await stream, request.arg0)
    }

    @Test func streamsDoNotMix() async throws {
        let connection = try await connect()
        var packets = transport.sentPackets.makeAsyncIterator()
        let a = try await open(connection, remoteID: 11, &packets)
        let b = try await open(connection, remoteID: 22, &packets)
        transport.deliver(.wrte, 22, b.id, Data("b1".utf8))
        transport.deliver(.wrte, 11, a.id, Data("a1".utf8))
        transport.deliver(.wrte, 22, b.id, Data("b2".utf8))
        #expect(try await a.stream.read() == Data("a1".utf8))
        #expect(try await b.stream.read() == Data("b1".utf8))
        #expect(try await b.stream.read() == Data("b2".utf8))
    }

    @Test func dataBeforeCloseIsStillReadable() async throws {
        let connection = try await connect()
        var packets = transport.sentPackets.makeAsyncIterator()
        let (stream, id) = try await open(connection, remoteID: 5, &packets)
        transport.deliver(.wrte, 5, id, Data("last".utf8))
        transport.deliver(.clse, 5, id)
        #expect(try await stream.read() == Data("last".utf8))
        #expect(try await stream.read() == nil)
        #expect(try await stream.read() == nil)
        await #expect(throws: ADBError.streamClosed) { try await stream.write(Data([1])) }
    }

    @Test func writesAreSplitAndWaitForAcks() async throws {
        let connection = try await connect(maxPayload: 4096)
        var packets = transport.sentPackets.makeAsyncIterator()
        let (stream, id) = try await open(connection, remoteID: 5, &packets)
        let data = Data((0..<10_000).map { UInt8($0 % 251) })
        async let first: Void = stream.write(data)

        var received = Data()
        for expected in [4096, 4096, 1808] {
            let packet = try #require(await packets.next())
            #expect(packet.command == .wrte && packet.payload.count == expected)
            received += packet.payload
            if expected == 1808 { break }
            transport.deliver(.okay, 5, id)
        }
        try await first
        #expect(received == data)

        // The next write must wait for an acknowledgement. If not, its WRTE arrives here first.
        async let second: Void = stream.write(Data("next".utf8))
        async let other = connection.open("other:")
        let next = try #require(await packets.next())
        #expect(next.command == .open)
        transport.deliver(.okay, 6, next.arg0)
        _ = try await other
        transport.deliver(.okay, 5, id)
        try await second
    }

    @Test func slowReaderPausesTheDevice() async throws {
        let connection = try await connect()
        var packets = transport.sentPackets.makeAsyncIterator()
        let (stream, id) = try await open(connection, remoteID: 5, &packets)
        let chunk = Data(count: 1 << 20)
        for _ in 0..<3 {
            transport.deliver(.wrte, 5, id, chunk)
            #expect(await packets.next()?.command == .okay)
        }
        // At the limit, the device gets no OKAY before a read.
        transport.deliver(.wrte, 5, id, chunk)
        async let probe = connection.open("probe:")
        let next = try #require(await packets.next())
        #expect(next.command == .open)
        transport.deliver(.okay, 6, next.arg0)
        let other = try await probe
        #expect(try await stream.read()?.count == 1 << 20)
        #expect(await packets.next()?.command == .okay)
        withExtendedLifetime(other) {}
    }

    @Test func refusedService() async throws {
        let connection = try await connect()
        var packets = transport.sentPackets.makeAsyncIterator()
        let stream = Task { try await connection.open("nope:") }
        let request = try #require(await packets.next())
        transport.deliver(.clse, 0, request.arg0)
        await #expect(throws: ADBError.serviceRefused("nope:")) { _ = try await stream.value }
    }

    @Test func cancelledOpenIsClosedWhenItArrives() async throws {
        let connection = try await connect()
        var packets = transport.sentPackets.makeAsyncIterator()
        let task = Task { try await connection.open("slow:") }
        let request = try #require(await packets.next())
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        transport.deliver(.okay, 9, request.arg0)
        let close = try #require(await packets.next())
        #expect(close == ADBPacket(command: .clse, arg0: request.arg0, arg1: 9))
    }

    @Test func cancelledReadLeavesTheConnectionUsable() async throws {
        let connection = try await connect()
        var packets = transport.sentPackets.makeAsyncIterator()
        let (stream, id) = try await open(connection, remoteID: 5, &packets)
        let task = Task { try await stream.read() }
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        transport.deliver(.wrte, 5, id, Data("ok".utf8))
        #expect(try await stream.read() == Data("ok".utf8))
    }

    @Test func releasedStreamIsClosed() async throws {
        let connection = try await connect()
        var packets = transport.sentPackets.makeAsyncIterator()
        var opened: ADBStream? = try await open(connection, remoteID: 5, &packets).stream
        #expect(opened != nil)
        opened = nil
        #expect(await packets.next()?.command == .clse)
    }

    @Test func lostConnectionWakesEveryone() async throws {
        let connection = try await connect()
        var packets = transport.sentPackets.makeAsyncIterator()
        let (stream, _) = try await open(connection, remoteID: 5, &packets)
        let read = Task { try await stream.read() }
        async let reason = connection.waitUntilClosed()
        try await Task.sleep(for: .milliseconds(20))
        transport.cancel()
        await #expect(throws: ADBError.connectionClosed) { _ = try await read.value }
        #expect(await reason == .connectionClosed)
        await #expect(throws: ADBError.connectionClosed) { _ = try await connection.open("x:") }
    }

    @Test func closedDuringTLSMeansNotPaired() async {
        let transport = MemoryTransport(isEncrypted: true)
        transport.cancel()
        await #expect(throws: ADBError.notPaired) {
            _ = try await ADBConnection.authenticate(
                transport, key: EncodingTests.key, timeout: .seconds(5), authorizationTimeout: .seconds(5),
                onAwaitingAuthorization: {})
        }
    }
}
