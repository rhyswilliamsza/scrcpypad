import ADBKit
import Foundation
import Network

#if os(macOS)
public final class FakeDevice {
    public static let path = ProcessInfo.processInfo.environment["FAKEADBD"]
    private let process = Process()
    private var ports: [String: NWEndpoint] = [:]

    public var legacy: NWEndpoint { ports["legacy"]! }
    public var tls: NWEndpoint { ports["tls"]! }
    public var pairing: NWEndpoint { ports["pair"]! }

    public init(_ arguments: String...) throws {
        let pipe = Pipe()
        process.executableURL = URL(filePath: Self.path!)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        var output = ""
        while !output.contains("ready\n") {
            let data = pipe.fileHandleForReading.availableData
            guard !data.isEmpty else { throw ADBError.connectionClosed }
            output += String(decoding: data, as: UTF8.self)
        }
        for line in output.split(separator: "\n") {
            let parts = line.split(whereSeparator: { " :".contains($0) })
            guard parts.count == 3, let port = NWEndpoint.Port(String(parts[2])) else { continue }
            ports[String(parts[0])] = .hostPort(host: "127.0.0.1", port: port)
        }
    }

    public func stop() { process.terminate() }
    deinit { process.terminate() }
}
#endif
