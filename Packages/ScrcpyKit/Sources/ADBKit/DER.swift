import Foundation

enum DER {
    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        if content.count < 0x80 {
            out.append(UInt8(content.count))
        } else {
            var bytes: [UInt8] = []
            var n = content.count
            while n > 0 {
                bytes.insert(UInt8(n & 0xff), at: 0)
                n >>= 8
            }
            out.append(0x80 | UInt8(bytes.count))
            out.append(contentsOf: bytes)
        }
        out.append(content)
        return out
    }

    static func sequence(_ items: Data...) -> Data { tlv(0x30, items.reduce(Data(), +)) }
    static func set(_ item: Data) -> Data { tlv(0x31, item) }
    static func oid(_ encoded: [UInt8]) -> Data { tlv(0x06, Data(encoded)) }
    static func bitString(_ content: Data, unusedBits: UInt8 = 0) -> Data { tlv(0x03, Data([unusedBits]) + content) }
    static func octetString(_ content: Data) -> Data { tlv(0x04, content) }
    static let null = Data([0x05, 0x00])
    static let yes = Data([0x01, 0x01, 0xff])

    static func time(_ date: Date) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        // X.509 uses UTCTime before 2050, then GeneralizedTime.
        let utc = date < Date(timeIntervalSince1970: 2_524_608_000)
        formatter.dateFormat = utc ? "yyMMddHHmmss'Z'" : "yyyyMMddHHmmss'Z'"
        return tlv(utc ? 0x17 : 0x18, Data(formatter.string(from: date).utf8))
    }

    /// Reads a PKCS#1 `RSAPublicKey`. The results are big-endian without padding.
    static func parseRSAPublicKey(_ data: Data) throws -> (modulus: [UInt8], exponent: [UInt8]) {
        var outer = Reader(bytes: [UInt8](data))
        var inner = Reader(bytes: try outer.read(0x30))
        let modulus = try inner.read(0x02).drop { $0 == 0 }
        let exponent = try inner.read(0x02).drop { $0 == 0 }
        return (Array(modulus), Array(exponent))
    }

    private struct Reader {
        var bytes: [UInt8]
        var position = 0

        mutating func byte() throws -> UInt8 {
            guard position < bytes.count else { throw ADBError.crypto("malformed key") }
            defer { position += 1 }
            return bytes[position]
        }

        mutating func read(_ tag: UInt8) throws -> [UInt8] {
            guard try byte() == tag else { throw ADBError.crypto("malformed key") }
            var length = Int(try byte())
            if length >= 0x80 {
                let count = length & 0x7f
                guard count <= 4 else { throw ADBError.crypto("malformed key") }
                length = 0
                for _ in 0..<count { length = length << 8 | Int(try byte()) }
            }
            guard position + length <= bytes.count else { throw ADBError.crypto("malformed key") }
            defer { position += length }
            return Array(bytes[position..<position + length])
        }
    }
}
