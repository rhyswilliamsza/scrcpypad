import CSpake2
import CryptoKit
import Foundation
import Network

/// As pairing_connection.cpp in adb.
///
/// Uses SPAKE2 in a TLS 1.3 session. The password includes TLS key material, which prevents a
/// man-in-the-middle attack.
public enum ADBPairing {
    private static let peerInfoSize = 8192
    /// adb includes the last NUL.
    private static let exporterLabel = Array("adb-label".utf8) + [0]

    enum PacketType: UInt8 { case spake2 = 0, peerInfo = 1 }

    /// - Returns: The device GUID. The `_adb-tls-connect._tcp` service name starts with it.
    @discardableResult
    public static func pair(
        with endpoint: NWEndpoint, code: String, key: ADBKey, timeout: Duration = .seconds(15)
    ) async throws -> String {
        guard code.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw ADBError.invalidPairingCode
        }
        let transport = NetworkTransport(to: endpoint, key: key, directTLS: true)
        defer { transport.cancel() }
        return try await withTimeout(timeout) {
            try await transport.connect()
            let material = try transport.exportKeyingMaterial(label: exporterLabel, length: 64)
            var auth = try PairingAuth(role: .client, password: Data(code.utf8) + material)

            send(.spake2, auth.message, over: transport)
            try auth.receive(try await receive(.spake2, from: transport))

            var info = Data([0]) + Data(key.publicKeyLine.utf8)  // Type 0 is an RSA public key.
            info.append(Data(count: peerInfoSize - info.count))
            send(.peerInfo, try auth.encrypt(info), over: transport)

            // If the code is incorrect, the device closes the connection or our decryption fails.
            let reply: Data
            do {
                reply = try auth.decrypt(try await receive(.peerInfo, from: transport))
            } catch ADBError.connectionClosed, ADBError.notPaired {
                throw ADBError.wrongPairingCode
            }
            guard reply.count == peerInfoSize else { throw ADBError.protocolViolation("bad peer info") }
            return String(decoding: reply.dropFirst().prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// Version 1, type, payload size (big-endian).
    static func frame(_ type: PacketType, _ payload: Data) -> Data {
        let size = withUnsafeBytes(of: UInt32(payload.count).bigEndian) { Data($0) }
        return Data([1, type.rawValue]) + size + payload
    }

    private static func send(_ type: PacketType, _ payload: Data, over transport: NetworkTransport) {
        // If this fails, the next receive also fails.
        transport.send(frame(type, payload)) { _ in }
    }

    private static func receive(_ type: PacketType, from transport: NetworkTransport) async throws -> Data {
        let header = [UInt8](try await transport.receive(exactly: 6))
        let size = header[2...].reduce(0) { $0 << 8 | Int($1) }
        guard header[0] == 1, header[1] == type.rawValue, (1...peerInfoSize * 2).contains(size) else {
            throw ADBError.protocolViolation("bad pairing packet")
        }
        return try await transport.receive(exactly: size)
    }
}

/// SPAKE2, then AES-128-GCM, as pairing_auth.cpp in adb.
struct PairingAuth {
    enum Role { case client, server }

    let message: Data
    private let context: Context
    private var key: SymmetricKey?
    private var sealCount: UInt64 = 0
    private var openCount: UInt64 = 0

    private final class Context: @unchecked Sendable {
        let pointer: OpaquePointer
        init(_ pointer: OpaquePointer) { self.pointer = pointer }
        deinit { cspake2_ctx_free(pointer) }
    }

    init(role: Role, password: Data) throws {
        // The names include their last NUL.
        let client = Array("adb pair client".utf8) + [0]
        let server = Array("adb pair server".utf8) + [0]
        let (mine, theirs) = role == .client ? (client, server) : (server, client)
        guard let pointer = cspake2_ctx_new(
            role == .client ? spake2_role_alice : spake2_role_bob, mine, mine.count, theirs, theirs.count)
        else { throw ADBError.crypto("SPAKE2 setup failed") }
        context = Context(pointer)

        var out = [UInt8](repeating: 0, count: Int(SPAKE2_MAX_MSG_SIZE))
        var length = 0
        guard cspake2_generate_msg(pointer, &out, &length, out.count, Array(password), password.count) == 1 else {
            throw ADBError.crypto("SPAKE2 setup failed")
        }
        message = Data(out.prefix(length))
    }

    mutating func receive(_ theirMessage: Data) throws {
        var out = [UInt8](repeating: 0, count: Int(SPAKE2_MAX_KEY_SIZE))
        var length = 0
        let theirs = Array(theirMessage)
        guard cspake2_process_msg(context.pointer, &out, &length, out.count, theirs, theirs.count) == 1 else {
            throw ADBError.protocolViolation("bad SPAKE2 message")
        }
        key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: out.prefix(length)),
            info: Data("adb pairing_auth aes-128-gcm key".utf8), outputByteCount: 16)
    }

    mutating func encrypt(_ data: Data) throws -> Data {
        guard let key else { throw ADBError.crypto("no pairing key") }
        let box = try AES.GCM.seal(data, using: key, nonce: Self.nonce(sealCount))
        sealCount += 1
        return box.ciphertext + box.tag
    }

    mutating func decrypt(_ data: Data) throws -> Data {
        guard let key, data.count > 16 else { throw ADBError.crypto("no pairing key") }
        do {
            let box = try AES.GCM.SealedBox(
                nonce: Self.nonce(openCount), ciphertext: data.dropLast(16), tag: data.suffix(16))
            let opened = try AES.GCM.open(box, using: key)
            openCount += 1
            return opened
        } catch {
            throw ADBError.wrongPairingCode
        }
    }

    /// A 12-byte nonce: a little-endian counter, then zeros.
    private static func nonce(_ count: UInt64) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: withUnsafeBytes(of: count.littleEndian) { Data($0) } + Data(count: 4))
    }
}
