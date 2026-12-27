import CryptoKit
import Foundation
import Security
import Testing

@testable import ADBKit

@Suite struct EncodingTests {
    static let key = try! ADBKey(privateKey: ADBKey.generatePrivateKey(), comment: "Test iPad\n@home")

    @Test func packetLayout() throws {
        let packet = ADBPacket(command: .open, arg0: 1, arg1: 0x0203, payload: Data("ab".utf8))
        let bytes = packet.encoded()
        #expect([UInt8](bytes) == Array("OPEN".utf8) + [
            1, 0, 0, 0, 3, 2, 0, 0, 2, 0, 0, 0, 0xc3, 0, 0, 0, 0xb0, 0xaf, 0xba, 0xb1, 0x61, 0x62,
        ])
        let header = try ADBPacket.Header(bytes.prefix(24))
        #expect(header.command == .open && header.arg1 == 0x0203 && header.length == 2)
    }

    @Test func rejectsBadHeaders() {
        var wrongMagic = ADBPacket(command: .okay, arg0: 1, arg1: 1).encoded()
        wrongMagic[20] ^= 1
        #expect(throws: ADBError.self) { try ADBPacket.Header(wrongMagic) }

        var oversized = ADBPacket(command: .wrte, arg0: 1, arg1: 1).encoded()
        oversized[15] = 0x7f
        #expect(throws: ADBError.self) { try ADBPacket.Header(oversized) }
    }

    @Test func banner() {
        let info = ADBDeviceInfo(banner: "device::ro.product.name=a;ro.product.model=Test Phone;features=shell_v2,cmd\0")
        #expect(info.state == "device" && info.model == "Test Phone" && info.features == ["shell_v2", "cmd"])
        #expect(ADBDeviceInfo(banner: "").features.isEmpty)
    }

    @Test func certificateHoldsTheKey() throws {
        var certificate: SecCertificate?
        #expect(SecIdentityCopyCertificate(Self.key.identity, &certificate) == errSecSuccess)
        let found = try #require(certificate)
        let certificateKey = try #require(SecCertificateCopyKey(found))
        let ours = try #require(SecKeyCopyPublicKey(Self.key.privateKey))
        #expect(SecKeyCopyExternalRepresentation(certificateKey, nil) == SecKeyCopyExternalRepresentation(ours, nil))
    }

    /// fakeadbd examines the calculated numbers.
    @Test func publicKeyLine() throws {
        let parts = Self.key.publicKeyLine.split(separator: " ", omittingEmptySubsequences: false)
        #expect(parts.count == 2 && parts[1] == "TestiPad@home")
        #expect(Data(base64Encoded: String(parts[0]))?.count == 524)
    }

    @Test func shellPacketsSplitAnywhere() throws {
        let bytes = ShellPacket(id: .stdout, data: Data("hello".utf8)).encoded()
            + ShellPacket(id: .stderr, data: Data()).encoded() + ShellPacket(id: .exit, data: Data([3])).encoded()
        for step in 1...bytes.count {
            var parser = ShellPacketParser()
            var packets: [ShellPacket] = []
            var rest = bytes
            while !rest.isEmpty {
                parser.append(Data(rest.prefix(step)))
                rest = rest.dropFirst(step)
                while let packet = try parser.next() { packets.append(packet) }
            }
            #expect(packets.map(\.id) == [.stdout, .stderr, .exit])
            #expect(packets.first?.data == Data("hello".utf8) && packets.last?.data == Data([3]))
        }
    }

    @Test func pairingKeyAgreement() throws {
        for _ in 0..<20 {
            var client = try PairingAuth(role: .client, password: Data("123456".utf8))
            var server = try PairingAuth(role: .server, password: Data("123456".utf8))
            try client.receive(server.message)
            try server.receive(client.message)
            for text in ["one", "two"] {
                #expect(try server.decrypt(client.encrypt(Data(text.utf8))) == Data(text.utf8))
            }
            #expect(try client.decrypt(server.encrypt(Data("back".utf8))) == Data("back".utf8))
        }
    }

    @Test func pairingRejectsWrongCode() throws {
        var client = try PairingAuth(role: .client, password: Data("123456".utf8))
        var server = try PairingAuth(role: .server, password: Data("123457".utf8))
        try client.receive(server.message)
        try server.receive(client.message)
        let sealed = try client.encrypt(Data("secret".utf8))
        #expect(throws: ADBError.wrongPairingCode) { try server.decrypt(sealed) }
    }
}
