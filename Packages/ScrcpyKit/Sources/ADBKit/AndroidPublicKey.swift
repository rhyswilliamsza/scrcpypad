import Foundation

/// `RSAPublicKey` in libcrypto_utils: word count, -1/n mod 2^32, modulus, 2^4096 mod n, exponent.
/// All little-endian.
enum AndroidPublicKey {
    static let modulusBytes = 256
    private static let words = modulusBytes / 4

    static func encode(modulus: [UInt8], exponent: [UInt8]) throws -> Data {
        guard modulus.count == modulusBytes, exponent.count <= 4 else {
            throw ADBError.crypto("expected an RSA-2048 key")
        }
        let n: [UInt32] = (0..<words).map { word in
            (0..<4).reduce(0) { $0 | UInt32(modulus[modulusBytes - 1 - word * 4 - $1]) << (8 * UInt32($1)) }
        }

        var data = Data()
        data.append(le: UInt32(words))
        data.append(le: 0 &- inverse(n[0]))
        n.forEach { data.append(le: $0) }
        montgomeryRR(n).forEach { data.append(le: $0) }
        data.append(le: exponent.reduce(0) { $0 << 8 | UInt32($1) })
        return data
    }

    /// Inverse modulo 2^32, by the method of Newton.
    private static func inverse(_ n: UInt32) -> UInt32 {
        var x = n
        for _ in 0..<5 { x = x &* (2 &- n &* x) }
        return x
    }

    /// 2^4096 mod n. The data is public, so timing is not a risk.
    private static func montgomeryRR(_ n: [UInt32]) -> [UInt32] {
        // The top bit of n is set, so 2^2048 mod n = 2^2048 - n.
        var r = subtract([UInt32](repeating: 0, count: words), n)
        for _ in 0..<(modulusBytes * 8) {
            let overflow = r[words - 1] >> 31 == 1
            for i in stride(from: words - 1, to: 0, by: -1) { r[i] = r[i] << 1 | r[i - 1] >> 31 }
            r[0] <<= 1
            if overflow || !less(r, n) { r = subtract(r, n) }
        }
        return r
    }

    private static func less(_ a: [UInt32], _ b: [UInt32]) -> Bool {
        for i in stride(from: words - 1, through: 0, by: -1) where a[i] != b[i] { return a[i] < b[i] }
        return false
    }

    private static func subtract(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
        var out = a
        var borrow: Int64 = 0
        for i in 0..<words {
            let difference = Int64(a[i]) - Int64(b[i]) - borrow
            out[i] = UInt32(truncatingIfNeeded: difference)
            borrow = difference < 0 ? 1 : 0
        }
        return out
    }
}
