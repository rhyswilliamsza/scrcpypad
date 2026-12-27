import ADBKit
import CryptoKit
import Foundation
import ScrcpyProtocol

public enum ScrcpyError: Error, Equatable, LocalizedError {
    case missingServer
    /// Contains the server output.
    case serverStopped(String)
    case noAnswer
    /// Contains the cause, if known.
    case noDisplay(String)

    public var errorDescription: String? {
        switch self {
        case .missingServer: "The scrcpy server file is damaged. Install the app again."
        case .serverStopped(let log): log.isEmpty ? "The scrcpy server stopped." : "The scrcpy server stopped:\n\(log)"
        case .noAnswer: "The scrcpy server did not start."
        case .noDisplay(let reason): "The phone did not make the virtual display." + (reason.isEmpty ? "" : "\n\(reason)")
        }
    }
}

public final class ScrcpySession: Sendable {
    public let deviceName: String
    public let video: MediaStream
    /// Nil if audio is off.
    public let audio: MediaStream?
    /// Nil if control is off.
    public let control: ADBStream?

    /// Nil if control is off.
    public let input: InputQueue?

    private let sockets: [ADBStream]
    private let server: ServerProcess

    /// Different for each use, because a server deletes its file when it ends, which can be after the
    /// next one starts.
    static func serverPath(_ id: String) -> String { "/data/local/tmp/scrcpypad-server-\(id).jar" }

    public static func start(
        on connection: ADBConnection, options: ServerOptions, timeout: Duration = .seconds(10)
    ) async throws -> ScrcpySession {
        let id = ServerOptions.randomConnectionID()
        let serverPath = serverPath(String(id, radix: 16))
        do {
            try await connection.push(try bundledServer(), to: serverPath)
        } catch {
            removeServer(serverPath, on: connection)
            throw error
        }
        let server = ServerProcess(connection, command: options.command(serverPath: serverPath, connectionID: id))
        do {
            return try await ScrcpySession(
                connection, options: options, server: server,
                service: "localabstract:" + ServerOptions.socketName(connectionID: id), timeout: timeout)
        } catch {
            server.kill()
            removeServer(serverPath, on: connection)
            throw error
        }
    }

    /// Unstructured, because it must run after a cancel. Waits, because the cleanup of the server can
    /// still need the file.
    private static func removeServer(_ path: String, on connection: ADBConnection) {
        Task { _ = try? await connection.shell("sleep 5; rm -f \(path)") }
    }

    private init(
        _ connection: ADBConnection, options: ServerOptions, server: ServerProcess, service: String, timeout: Duration
    ) async throws {
        self.server = server
        // The server accepts video, then audio, then control.
        let first = try await Self.openFirst(connection, service, server: server, timeout: timeout)
        let audioSocket: ADBStream?
        do {
            audioSocket = options.audio ? try await connection.open(service) : nil
            control = options.control ? try await connection.open(service) : nil
        } catch ADBError.serviceRefused {
            throw ScrcpyError.serverStopped(await server.logAfterExit())
        }
        input = control.map(InputQueue.init)
        sockets = [first, audioSocket, control].compactMap { $0 }

        // A dummy byte, then the device name in 64 bytes.
        var reader = ADBStreamReader(first)
        guard let greeting = try await reader.read(65) else {
            throw ScrcpyError.serverStopped(await server.logAfterExit())
        }
        deviceName = String(decoding: greeting.dropFirst().prefix { $0 != 0 }, as: UTF8.self)
        video = MediaStream(reader)
        audio = audioSocket.map { MediaStream(ADBStreamReader($0)) }
    }

    /// The socket opens only after the server listens.
    private static func openFirst(
        _ connection: ADBConnection, _ service: String, server: ServerProcess, timeout: Duration
    ) async throws -> ADBStream {
        let deadline = ContinuousClock.now + timeout
        while true {
            do {
                return try await connection.open(service)
            } catch ADBError.serviceRefused {
                if server.hasExited { throw ScrcpyError.serverStopped(server.log) }
                if ContinuousClock.now > deadline { throw ScrcpyError.noAnswer }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    public var log: String { server.log }

    /// Asks for a key frame. If not, the next one can take 10 seconds.
    public func requestKeyFrame() { input?.send([.resetVideo]) }

    /// Runs until the session ends. Call only one time.
    public func readMessages(_ handle: @Sendable (DeviceMessage) async -> Void) async throws {
        guard let control else { return }
        var reader = ADBStreamReader(control)
        while let message = try await DeviceMessage.read({ try await reader.read($0) }) { await handle(message) }
    }

    /// The server then restores the device settings.
    public func stop() async {
        for socket in sockets { await socket.close() }
        await server.waitForExit(atMost: .seconds(1))
        server.kill()
    }

    static func bundledServer() throws -> Data {
        guard let url = Bundle.module.url(forResource: "scrcpy-server-v\(ScrcpyRelease.version)", withExtension: nil),
            let data = try? Data(contentsOf: url),
            SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == ScrcpyRelease.serverSHA256
        else { throw ScrcpyError.missingServer }
        return data
    }
}

private final class ServerProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var output = Data()
    private var exited = false
    private var task: Task<Void, Never>?

    init(_ connection: ADBConnection, command: String) {
        task = Task { [weak self] in
            _ = try? await connection.shell(command) { [weak self] piece in
                switch piece {
                case .stdout(let data), .stderr(let data): self?.append(data)
                }
            }
            self?.markExited()
        }
    }

    deinit { task?.cancel() }

    var hasExited: Bool { lock.withLock { exited } }
    var log: String {
        lock.withLock { String(decoding: output, as: UTF8.self) }.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func append(_ data: Data) { lock.withLock { output = (output + data).suffix(16 * 1024) } }
    private func markExited() { lock.withLock { exited = true } }

    /// The device stops the process when the stream closes.
    func kill() { task?.cancel() }

    func waitForExit(atMost limit: Duration) async {
        let deadline = ContinuousClock.now + limit
        while !hasExited, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// The server writes the cause when the sockets close.
    func logAfterExit() async -> String {
        await waitForExit(atMost: .seconds(1))
        return log
    }
}
