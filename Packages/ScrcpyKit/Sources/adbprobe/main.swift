import ADBKit
import Foundation
import Network
import ScrcpyProtocol
import ScrcpySession
import Security

// Runs the ADB code from a Mac terminal. Does not use ~/.android.

func usage() -> Never {
    print("""
        usage: adbprobe discover [seconds]
               adbprobe pair <host:port | service-name> <code>
               adbprobe shell <host:port | service-name> <command>
               adbprobe scrcpy <host:port | service-name> [seconds]
        The key is kept in $ADBPROBE_KEY (default: ~/.adbprobe-key).
        """)
    exit(64)
}

func loadKey() throws -> ADBKey {
    let path = ProcessInfo.processInfo.environment["ADBPROBE_KEY"]
        ?? NSString("~/.adbprobe-key").expandingTildeInPath
    let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
    if let data = FileManager.default.contents(atPath: path),
        let key = SecKeyCreateWithData(data as CFData, attributes as CFDictionary, nil)
    {
        return try ADBKey(privateKey: key, comment: "adbprobe")
    }
    let key = try ADBKey.generatePrivateKey()
    let data = SecKeyCopyExternalRepresentation(key, nil)! as Data
    guard FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600]) else {
        throw ADBError.crypto("cannot write \(path)")
    }
    return try ADBKey(privateKey: key, comment: "adbprobe")
}

func endpoint(_ text: String, _ kind: ADBService.Kind) -> NWEndpoint {
    let parts = text.split(separator: ":")
    if parts.count == 2, let port = NWEndpoint.Port(String(parts[1])) {
        return .hostPort(host: NWEndpoint.Host(String(parts[0])), port: port)
    }
    return ADBService(kind: kind, name: text).endpoint
}

let arguments = Array(CommandLine.arguments.dropFirst())
do {
    switch arguments.first {
    case "discover":
        let seconds = arguments.count > 1 ? Double(arguments[1]) ?? 5 : 5
        let task = Task {
            for await snapshot in ADBDiscovery.snapshots() {
                print("-- \(snapshot.services.count) service(s)\(snapshot.isDenied ? ", access denied" : "")")
                snapshot.services.forEach { print("\($0.kind.rawValue)  \($0.name)") }
            }
        }
        try await Task.sleep(for: .seconds(seconds))
        task.cancel()
    case "pair" where arguments.count == 3:
        let guid = try await ADBPairing.pair(
            with: endpoint(arguments[1], .pairing), code: arguments[2], key: loadKey())
        print("paired with \(guid)")
    case "shell" where arguments.count >= 3:
        let connection = try await ADBConnection.connect(
            to: endpoint(arguments[1], .connect), key: loadKey(),
            onAwaitingAuthorization: { FileHandle.standardError.write(Data("accept the prompt on the device\n".utf8)) })
        let device = connection.device
        FileHandle.standardError.write(
            Data("connected: \(device.model) \(device.isEncrypted ? "TLS" : "unencrypted")\n".utf8))
        let code = try await connection.shell(arguments[2...].joined(separator: " ")) { output in
            switch output {
            case .stdout(let data): FileHandle.standardOutput.write(data)
            case .stderr(let data): FileHandle.standardError.write(data)
            }
        }
        await connection.close()
        exit(Int32(code ?? 0))
    case "scrcpy" where arguments.count >= 2:
        let connection = try await ADBConnection.connect(to: endpoint(arguments[1], .connect), key: loadKey())
        let session = try await ScrcpySession.start(on: connection, options: ServerOptions())
        print("device: \(session.deviceName)")
        let readers = [("video", session.video)] + (session.audio.map { [("audio", $0)] } ?? [])
        for (name, stream) in readers {
            Task {
                do {
                    var stream = stream
                    print("\(name): \(try await stream.start())")
                    var (packets, bytes) = (0, 0)
                    while let event = try await stream.next() {
                        switch event {
                        case .size(let width, let height): print("\(name): \(width)x\(height)")
                        case .packet(let packet):
                            packets += 1
                            bytes += packet.data.count
                            if packet.isConfig || packets % 100 == 0 { print("\(name): \(packets) packets, \(bytes) bytes") }
                        }
                    }
                    print("\(name): ended")
                } catch {
                    print("\(name): \(error.localizedDescription)")
                }
            }
        }
        try await Task.sleep(for: .seconds(arguments.count > 2 ? Double(arguments[2]) ?? 5 : 5))
        await session.stop()
        print("server log:\n\(session.log)")
        await connection.close()
    default:
        usage()
    }
} catch {
    FileHandle.standardError.write(Data("error: \(error.localizedDescription) [\(error)]\n".utf8))
    exit(1)
}
