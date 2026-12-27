import Foundation

struct ADBPacket: Equatable, Sendable {
    enum Command: UInt32, Sendable {
        case cnxn = 0x4e58_4e43
        case auth = 0x4854_5541
        case open = 0x4e45_504f
        case okay = 0x5941_4b4f
        case clse = 0x4553_4c43
        case wrte = 0x4554_5257
        case stls = 0x534c_5453
    }

    static let headerSize = 24
    static let versionSkipChecksum: UInt32 = 0x0100_0001
    static let tlsVersion: UInt32 = 0x0100_0000
    /// MAX_PAYLOAD in adb.
    static let maxPayload = 1024 * 1024
    /// Used until the other side sends its limit.
    static let maxPayloadBeforeConnect = 4096

    var command: Command
    var arg0: UInt32
    var arg1: UInt32
    var payload = Data()

    /// Old devices need the checksum. New devices ignore it.
    func encoded(checksum: Bool = true) -> Data {
        var data = Data(capacity: Self.headerSize + payload.count)
        data.append(le: command.rawValue)
        data.append(le: arg0)
        data.append(le: arg1)
        data.append(le: UInt32(payload.count))
        data.append(le: checksum ? Self.checksum(payload) : 0)
        data.append(le: command.rawValue ^ 0xffff_ffff)
        data.append(payload)
        return data
    }

    static func checksum(_ payload: Data) -> UInt32 {
        payload.reduce(0) { $0 &+ UInt32($1) }
    }

    struct Header {
        var command: Command
        var arg0: UInt32
        var arg1: UInt32
        var length: Int
        var checksum: UInt32

        init(_ data: Data) throws {
            guard data.count == ADBPacket.headerSize else {
                throw ADBError.protocolViolation("short header")
            }
            let raw = data.le32(at: 0)
            guard let command = Command(rawValue: raw), data.le32(at: 20) == raw ^ 0xffff_ffff else {
                throw ADBError.protocolViolation("bad header")
            }
            let length = data.le32(at: 12)
            guard length <= ADBPacket.maxPayload else {
                throw ADBError.protocolViolation("oversized packet")
            }
            self.command = command
            arg0 = data.le32(at: 4)
            arg1 = data.le32(at: 8)
            self.length = Int(length)
            checksum = data.le32(at: 16)
        }
    }

    static func read(from transport: any ADBTransport) async throws -> ADBPacket {
        let header = try Header(try await transport.receive(exactly: headerSize))
        let payload = header.length == 0 ? Data() : try await transport.receive(exactly: header.length)
        return ADBPacket(command: header.command, arg0: header.arg0, arg1: header.arg1, payload: payload)
    }

    /// Contains only the features that this client has.
    static let connect = ADBPacket(
        command: .cnxn, arg0: versionSkipChecksum, arg1: UInt32(maxPayload),
        payload: Data("host::features=shell_v2,cmd".utf8))

    static let startTLS = ADBPacket(command: .stls, arg0: tlsVersion, arg1: 0)
}

public struct ADBDeviceInfo: Equatable, Sendable {
    public var state = ""
    public var name = ""
    public var model = ""
    public var features: Set<String> = []
    public var isEncrypted = false

    init(banner: String, isEncrypted: Bool = false) {
        self.isEncrypted = isEncrypted
        // "device::ro.product.name=x;ro.product.model=y;features=a,b"
        let parts = banner.trimmingCharacters(in: ["\0"])
            .split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        state = String(parts[0])
        guard parts.count == 3 else { return }
        for property in parts[2].split(separator: ";") {
            let pair = property.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            switch pair[0] {
            case "ro.product.name": name = String(pair[1])
            case "ro.product.model": model = String(pair[1])
            case "features": features = Set(pair[1].split(separator: ",").map(String.init))
            default: break
            }
        }
    }
}

extension Data {
    mutating func append(le value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    func le32(at offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(self[startIndex + offset + $1]) << (8 * UInt32($1)) }
    }
}
