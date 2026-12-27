import Foundation
import Network
import TestSupport
import Testing

@testable import ADBKit

#if os(macOS)
/// Run with Tools/test.sh, which builds fakeadbd.
@Suite(.enabled(if: FakeDevice.path != nil), .timeLimit(.minutes(1)))
struct FakeDeviceTests {
    @Test func pairThenConnectOverTLS() async throws {
        let device = try FakeDevice()
        let key = EncodingTests.key
        await #expect(throws: ADBError.notPaired) { _ = try await ADBConnection.connect(to: device.tls, key: key) }
        await #expect(throws: ADBError.wrongPairingCode) {
            try await ADBPairing.pair(with: device.pairing, code: "654321", key: key)
        }
        #expect(try await ADBPairing.pair(with: device.pairing, code: "123456", key: key) == "adb-FAKE0001-abcdef")

        let connection = try await ADBConnection.connect(to: device.tls, key: key)
        #expect(connection.device.isEncrypted && connection.device.model == "Fake Phone")
        try await exercise(connection)
    }

    @Test func legacyPromptThenSignature() async throws {
        let device = try FakeDevice()
        let key = EncodingTests.key
        for expectsPrompt in [true, false] {
            let prompted = Flag()
            let connection = try await ADBConnection.connect(
                to: device.legacy, key: key, onAwaitingAuthorization: { prompted.set() })
            #expect(prompted.value == expectsPrompt && !connection.device.isEncrypted)
            try await exercise(connection)
        }
    }

    @Test func legacyDenied() async throws {
        let device = try FakeDevice("-deny")
        await #expect(throws: ADBError.notAuthorized) {
            _ = try await ADBConnection.connect(to: device.legacy, key: EncodingTests.key)
        }
    }

    @Test func oldDevice() async throws {
        let device = try FakeDevice("-old")
        let connection = try await ADBConnection.connect(to: device.legacy, key: EncodingTests.key)
        let result = try await connection.shell("echo old")
        #expect(result.output == "old\n" && result.exitCode == nil)
    }

    @Test func refusedPortFailsFast() async throws {
        let started = ContinuousClock.now
        await #expect(throws: ADBError.self) {
            _ = try await ADBConnection.connect(to: .hostPort(host: "127.0.0.1", port: 1), key: EncodingTests.key)
        }
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func deviceVanishes() async throws {
        let device = try FakeDevice()
        let connection = try await ADBConnection.connect(to: device.legacy, key: EncodingTests.key)
        device.stop()
        _ = await connection.waitUntilClosed()
    }

    private func exercise(_ connection: ADBConnection) async throws {
        #expect(try await connection.shell("echo hello").output == "hello\n")
        let failed = try await connection.shell("fail 7")
        #expect(failed.exitCode == 7 && failed.errorOutput == "failed\n")

        let endless = Task { try await connection.shell("tick") }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for size in [3_000_000, 5_000_001, 7] {
                group.addTask {
                    let output = try await connection.shell("flood \(size)").stdout
                    #expect(output.count == size)
                    // The block size is a multiple of 251.
                    #expect(output.enumerated().allSatisfy { $1 == UInt8($0 % 251) })
                }
            }
            try await group.waitForAll()
        }
        endless.cancel()
        await #expect(throws: CancellationError.self) { _ = try await endless.value }

        let echo = try await connection.open("echo:")
        let sent = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        async let written: Void = echo.write(sent)
        var received = Data()
        while received.count < sent.count, let data = try await echo.read() { received += data }
        try await written
        #expect(received == sent)
        await #expect(throws: ADBError.self) { _ = try await connection.open("bogus:") }
        await connection.close()
    }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false
    var value: Bool { lock.withLock { isSet } }
    func set() { lock.withLock { isSet = true } }
}
#endif
