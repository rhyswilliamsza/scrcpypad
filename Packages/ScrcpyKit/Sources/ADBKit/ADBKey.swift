import CryptoKit
import Foundation
import Security

/// `@unchecked`, because `SecKey` and `SecIdentity` are thread-safe but not `Sendable`.
public struct ADBKey: @unchecked Sendable {
    let privateKey: SecKey
    let identity: SecIdentity
    /// The Android public key in Base64, and a comment.
    let publicKeyLine: String

    public init(privateKey: SecKey, comment: String) throws {
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
            let pkcs1 = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
        else { throw ADBError.crypto("unreadable key") }

        let (modulus, exponent) = try DER.parseRSAPublicKey(pkcs1)
        let encoded = try AndroidPublicKey.encode(modulus: modulus, exponent: exponent)
        // A space or a newline ends the comment too early.
        let safeComment = comment.filter { !$0.isWhitespace && $0.isASCII }

        let certificateData = try Self.selfSignedCertificate(privateKey: privateKey, pkcs1PublicKey: pkcs1)
        guard let certificate = SecCertificateCreateWithData(nil, certificateData as CFData),
            let identity = SecIdentityCreate(nil, certificate, privateKey)
        else { throw ADBError.crypto("no certificate") }

        self.privateKey = privateKey
        self.identity = identity
        publicKeyLine = encoded.base64EncodedString() + " " + safeComment
    }

    public static func generatePrivateKey(attributes: [CFString: Any] = [:]) throws -> SecKey {
        var parameters: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        parameters.merge(attributes) { $1 }
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(parameters as CFDictionary, &error) else {
            throw ADBError.crypto(error?.takeRetainedValue().localizedDescription ?? "key generation failed")
        }
        return key
    }

    /// The token replaces a SHA-1 digest. Do not hash it.
    func sign(token: Data) throws -> Data {
        guard token.count == 20 else { throw ADBError.protocolViolation("bad auth token") }
        return try Self.sign(token, with: privateKey, .rsaSignatureDigestPKCS1v15SHA1)
    }

    private static func sign(_ data: Data, with key: SecKey, _ algorithm: SecKeyAlgorithm) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, algorithm, data as CFData, &error) as Data? else {
            throw ADBError.crypto(error?.takeRetainedValue().localizedDescription ?? "signing failed")
        }
        return signature
    }

    /// As x509_generator.cpp in adb. Devices compare only the public key.
    private static func selfSignedCertificate(privateKey: SecKey, pkcs1PublicKey: Data) throws -> Data {
        let sha256WithRSA = DER.sequence(DER.oid([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b]), DER.null)
        let rsaEncryption = DER.sequence(DER.oid([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]), DER.null)

        func attribute(_ type: UInt8, _ stringTag: UInt8, _ value: String) -> Data {
            DER.set(DER.sequence(DER.oid([0x55, 0x04, type]), DER.tlv(stringTag, Data(value.utf8))))
        }
        let name = DER.sequence(
            attribute(0x06, 0x13, "US"), attribute(0x0a, 0x0c, "Android"), attribute(0x03, 0x0c, "Adb"))

        let keyID = Data(Insecure.SHA1.hash(data: pkcs1PublicKey))
        let extensions = DER.sequence(
            // Basic constraints: CA.
            DER.sequence(DER.oid([0x55, 0x1d, 0x13]), DER.yes, DER.octetString(DER.sequence(DER.yes))),
            // Key usage: digitalSignature, keyCertSign, cRLSign.
            DER.sequence(
                DER.oid([0x55, 0x1d, 0x0f]), DER.yes,
                DER.octetString(DER.bitString(Data([0x86]), unusedBits: 1))),
            DER.sequence(DER.oid([0x55, 0x1d, 0x0e]), DER.octetString(DER.octetString(keyID))))

        // One day before now, for a device with a slow clock.
        let now = Date()
        let toBeSigned = DER.sequence(
            DER.tlv(0xa0, Data([0x02, 0x01, 0x02])),
            Data([0x02, 0x01, 0x01]),
            sha256WithRSA,
            name,
            DER.sequence(DER.time(now - 86400), DER.time(now + 10 * 365 * 86400)),
            name,
            DER.sequence(rsaEncryption, DER.bitString(pkcs1PublicKey)),
            DER.tlv(0xa3, extensions))
        let signature = try sign(toBeSigned, with: privateKey, .rsaSignatureMessagePKCS1v15SHA256)
        return DER.sequence(toBeSigned, sha256WithRSA, DER.bitString(signature))
    }
}

public struct KeychainKeyStore: Sendable {
    private let tag: String

    public init(tag: String) { self.tag = tag }

    public func loadOrCreate(comment: String) throws -> ADBKey {
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrApplicationTag: Data(tag.utf8),
            kSecUseDataProtectionKeychain: true,
            kSecReturnRef: true,
        ]
        var item: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &item) {
        case errSecSuccess:
            return try ADBKey(privateKey: item as! SecKey, comment: comment)
        case errSecItemNotFound:
            // The key gives shell access. Keep it out of backups and sync.
            let key = try ADBKey.generatePrivateKey(attributes: [
                kSecUseDataProtectionKeychain: true,
                kSecPrivateKeyAttrs: [
                    kSecAttrIsPermanent: true,
                    kSecAttrApplicationTag: Data(tag.utf8),
                    kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                ] as [CFString: Any],
            ])
            return try ADBKey(privateKey: key, comment: comment)
        case let status:
            // Do not replace the key after other errors. A new key removes all pairings.
            throw ADBError.crypto("Keychain error \(status)")
        }
    }
}
