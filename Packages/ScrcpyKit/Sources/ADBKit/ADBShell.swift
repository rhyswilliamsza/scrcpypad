import Foundation

public enum ShellOutput: Equatable, Sendable {
    case stdout(Data)
    case stderr(Data)
}

public struct ShellResult: Equatable, Sendable {
    public var stdout = Data()
    public var stderr = Data()
    /// Nil before Android 7.
    public var exitCode: Int?

    public var output: String { String(decoding: stdout, as: UTF8.self) }
    public var errorOutput: String { String(decoding: stderr, as: UTF8.self) }
}

extension ADBConnection {
    /// To stop the command, cancel the task.
    public func shell(_ command: String) async throws -> ShellResult {
        let collected = Collected()
        let exitCode = try await shell(command) { collected.append($0) }
        var result = collected.result
        result.exitCode = exitCode
        return result
    }

    @discardableResult
    public func shell(_ command: String, onOutput: @escaping @Sendable (ShellOutput) -> Void) async throws -> Int? {
        guard device.features.contains("shell_v2") else {
            // Old devices mix stderr into stdout.
            let stream = try await open("shell:" + command)
            while let data = try await stream.read() { onOutput(.stdout(data)) }
            return nil
        }

        let stream = try await open("shell,v2,raw:" + command)
        // Close stdin, or a command that reads it does not stop. Ignore the error if the command
        // ended.
        try? await stream.write(ShellPacket(id: .closeStdin, data: Data()).encoded())

        var parser = ShellPacketParser()
        while let data = try await stream.read() {
            parser.append(data)
            while let packet = try parser.next() {
                switch packet.id {
                case .stdout: onOutput(.stdout(packet.data))
                case .stderr: onOutput(.stderr(packet.data))
                case .exit: return packet.data.first.map(Int.init)
                default: break
                }
            }
        }
        throw ADBError.connectionClosed
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ShellResult()

        var result: ShellResult { lock.withLock { value } }

        func append(_ output: ShellOutput) {
            lock.withLock {
                switch output {
                case .stdout(let data): value.stdout.append(data)
                case .stderr(let data): value.stderr.append(data)
                }
            }
        }
    }
}

/// `shell,v2`: a type byte, a little-endian length, the data.
struct ShellPacket: Equatable {
    enum ID: UInt8 {
        case stdin = 0, stdout, stderr, exit, closeStdin, windowSize
    }

    var id: ID
    var data: Data

    func encoded() -> Data {
        var out = Data([id.rawValue])
        out.append(le: UInt32(data.count))
        out.append(data)
        return out
    }
}

/// Shell packets do not align with ADB packets.
struct ShellPacketParser {
    private var buffer = Data()

    mutating func append(_ data: Data) { buffer.append(data) }

    mutating func next() throws -> ShellPacket? {
        guard buffer.count >= 5 else { return nil }
        guard let id = ShellPacket.ID(rawValue: buffer[buffer.startIndex]) else {
            throw ADBError.protocolViolation("bad shell packet")
        }
        let length = Int(buffer.le32(at: 1))
        guard length <= 16 * 1024 * 1024 else { throw ADBError.protocolViolation("oversized shell packet") }
        guard buffer.count >= 5 + length else { return nil }
        let packet = ShellPacket(id: id, data: Data(buffer.dropFirst(5).prefix(length)))
        buffer = buffer.dropFirst(5 + length)
        // Release used data from memory.
        if buffer.isEmpty { buffer = Data() }
        return packet
    }
}

extension ADBConnection {
    /// Runs until its input ends. Needs Android 7.
    public func startShell(_ command: String) async throws -> ADBShellProcess {
        guard device.features.contains("shell_v2") else { throw ADBError.serviceRefused("shell_v2") }
        return ADBShellProcess(try await open("shell,v2,raw:" + command))
    }
}

public final class ADBShellProcess: Sendable {
    private let stream: ADBStream

    init(_ stream: ADBStream) { self.stream = stream }

    public func finish(atMost limit: Duration) async {
        try? await stream.write(ShellPacket(id: .closeStdin, data: Data()).encoded())
        try? await withTimeout(limit) { [stream] in while try await stream.read() != nil {} }
        await stream.close()
    }
}
