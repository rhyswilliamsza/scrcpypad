import ADBKit
import Foundation
import Network
import Observation
import ScrcpyProtocol

@MainActor @Observable
final class DeviceSession {
    enum Phase: Equatable {
        case disconnected(ADBError?)
        case connecting
        case awaitingApproval
        case reconnecting
        case connected(ADBDeviceInfo)
    }

    struct Entry: Identifiable {
        let id = UUID()
        var command: String
        var output = ""
        var exitCode: Int?
        var error: String?
        var isRunning = true
    }

    private(set) var phase = Phase.disconnected(nil)
    private(set) var entries: [Entry] = []
    private(set) var mirror: Mirror?

    private let endpoint: NWEndpoint
    private let key: () throws -> ADBKey
    private let onConnect: (ADBDeviceInfo) -> Void
    private var connection: ADBConnection?
    /// Its cleanup can still be in progress.
    private var lastMirror: Mirror?
    private let clipboard = ClipboardSync()
    private var connectTask: Task<Void, Never>?
    private var commandTask: Task<Void, Never>?
    private var isActive = false
    private var wantsConnection = false
    /// False after the user closes the mirror.
    private var opensMirror = false

    private static let retryDelays: [Duration] = [.zero, .seconds(1), .seconds(2), .seconds(4), .seconds(8)]
    private static let outputLimit = 100_000

    init(endpoint: NWEndpoint, key: @escaping () throws -> ADBKey, onConnect: @escaping (ADBDeviceInfo) -> Void) {
        self.endpoint = endpoint
        self.key = key
        self.onConnect = onConnect
    }

    var isInUse: Bool {
        if case .disconnected = phase { mirror != nil } else { true }
    }

    var isRunningCommand: Bool { commandTask != nil }

    // MARK: Connection

    func connect() {
        guard connectTask == nil, connection == nil else { return }
        wantsConnection = true
        opensMirror = true
        start(isReconnect: false)
    }

    func disconnect() {
        wantsConnection = false
        connectTask?.cancel()
        connectTask = nil
        commandTask?.cancel()
        stopMirroring()
        let connection = connection
        self.connection = nil
        phase = .disconnected(nil)
        Task { await connection?.close() }
    }

    /// iPadOS closes the sockets of a suspended app.
    func setActive(_ active: Bool) {
        isActive = active
        if active, wantsConnection, connection == nil, connectTask == nil { start(isReconnect: true) }
    }

    private func start(isReconnect: Bool) {
        phase = isReconnect ? .reconnecting : .connecting
        connectTask = Task {
            let delays = isReconnect ? Self.retryDelays : [.zero]
            var failure = ADBError.connectionClosed
            var retriedPairing = false
            for delay in delays {
                do {
                    try await Task.sleep(for: delay)
                    let connection = try await ADBConnection.connect(
                        to: endpoint, key: key(),
                        onAwaitingAuthorization: { Task { @MainActor in self.showApproval() } })
                    guard !Task.isCancelled else {
                        await connection.close()
                        return
                    }
                    connectTask = nil
                    didConnect(connection)
                    return
                } catch {
                    if Task.isCancelled { return }
                    failure = error as? ADBError ?? .connectionFailed(error.localizedDescription)
                    // A lost network can look the same as a missing pairing. Try one more time.
                    if isReconnect, failure == .notPaired, !retriedPairing {
                        retriedPairing = true
                        continue
                    }
                    // A retry cannot correct these errors.
                    if [.notPaired, .notAuthorized, .localNetworkDenied].contains(failure) { break }
                }
            }
            connectTask = nil
            wantsConnection = false
            phase = .disconnected(failure)
        }
    }

    private func showApproval() {
        if connectTask != nil { phase = .awaitingApproval }
    }

    private func didConnect(_ connection: ADBConnection) {
        self.connection = connection
        phase = .connected(connection.device)
        onConnect(connection.device)
        if let mirror {
            startMirroring(mirror.displaySize, mirror.options)
        } else if opensMirror {
            startMirroring()
        }
        opensMirror = false
        Task { [weak self] in
            _ = await connection.waitUntilClosed()
            self?.didClose(connection)
        }
    }

    private func didClose(_ closed: ADBConnection) {
        guard connection === closed else { return }
        connection = nil
        phase = .reconnecting
        if isActive { start(isReconnect: true) }
    }

    // MARK: Mirror

    func startMirroring() {
        let settings = MirrorSettings.load()
        if let size = DisplaySize.fitting(settings) { startMirroring(size, settings.serverOptions) }
    }

    func startMirroring(_ size: DisplaySize, _ options: ServerOptions) {
        guard let connection else { return }
        mirror = Mirror(
            connection: connection, options: options, displaySize: size, clipboard: clipboard, after: mirror ?? lastMirror)
    }

    func stopMirroring() {
        guard let mirror else { return }
        mirror.stop()
        lastMirror = mirror
        self.mirror = nil
    }

    // MARK: Commands

    func run(_ command: String) {
        guard let connection, commandTask == nil else { return }
        let entry = Entry(command: command)
        entries.append(entry)
        commandTask = Task {
            let (output, continuation) = AsyncStream<ShellOutput>.makeStream()
            // One task writes all output, to keep the sequence.
            let printer = Task {
                var data = Data()
                for await piece in output {
                    switch piece {
                    case .stdout(let bytes), .stderr(let bytes): data += bytes
                    }
                    data = data.suffix(Self.outputLimit)
                    update(entry.id) { $0.output = String(decoding: data, as: UTF8.self) }
                }
            }
            var exitCode: Int?
            var failure: String?
            do {
                exitCode = try await connection.shell(command) { continuation.yield($0) }
            } catch is CancellationError {
                failure = "Stopped"
            } catch {
                failure = error.localizedDescription
            }
            continuation.finish()
            await printer.value
            update(entry.id) {
                $0.exitCode = exitCode
                $0.error = failure
                $0.isRunning = false
            }
            commandTask = nil
        }
    }

    func stopCommand() { commandTask?.cancel() }

    private func update(_ id: Entry.ID, _ change: (inout Entry) -> Void) {
        guard let index = entries.lastIndex(where: { $0.id == id }) else { return }
        change(&entries[index])
    }
}
