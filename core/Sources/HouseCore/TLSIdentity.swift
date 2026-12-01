import Foundation
import Security

/// A client certificate of our own, for the devices that know their remotes by the certificate
/// they present (Android TV): an RSA key made here and a self-signed certificate for it, built
/// with just enough DER to be a valid X.509 v3 certificate.
public struct TLSIdentity {
    /// PKCS#1 RSAPrivateKey, as `SecKeyCopyExternalRepresentation` gives it.
    public let keyDER: Data
    /// The X.509 certificate.
    public let certificateDER: Data

    public init(keyDER: Data, certificateDER: Data) {
        self.keyDER = keyDER
        self.certificateDER = certificateDER
    }

    /// A new 2048-bit RSA key and a certificate for it, valid for 30 years.
    public static func generate(commonName: String) throws -> TLSIdentity {
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(key),
              let publicDER = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
              let privateDER = SecKeyCopyExternalRepresentation(key, &error) as Data? else {
            throw ServiceFailure("Could not make a key: \(error?.takeRetainedValue().localizedDescription ?? "unknown")")
        }
        let now = Date()
        let name = DER.sequence([DER.set([DER.sequence([DER.oid([2, 5, 4, 3]), DER.utf8(commonName)])])])
        let algorithm = DER.sequence([DER.oid([1, 2, 840, 113549, 1, 1, 11]), DER.null]) // sha256WithRSAEncryption
        var serial = Data((0..<8).map { _ in UInt8.random(in: 0...255) })
        serial[0] &= 0x7F
        let tbs = DER.sequence([
            DER.explicit(0, DER.integer(Data([2]))), // v3
            DER.integer(serial),
            algorithm,
            name,
            DER.sequence([DER.time(now.addingTimeInterval(-86_400)), DER.time(now.addingTimeInterval(30 * 365 * 86_400))]),
            name,
            DER.sequence([DER.sequence([DER.oid([1, 2, 840, 113549, 1, 1, 1]), DER.null]), DER.bitString(publicDER)]),
        ])
        guard let signature = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, tbs as CFData, &error) as Data? else {
            throw ServiceFailure("Could not sign the certificate")
        }
        let certificate = DER.sequence([tbs, algorithm, DER.bitString(signature)])
        guard SecCertificateCreateWithData(nil, certificate as CFData) != nil else { throw ServiceFailure("Could not make a certificate") }
        return TLSIdentity(keyDER: privateDER, certificateDER: certificate)
    }

    public var certificate: SecCertificate? { SecCertificateCreateWithData(nil, certificateDER as CFData) }

    public var privateKey: SecKey? {
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]
        return SecKeyCreateWithData(keyDER as CFData, attributes as CFDictionary, nil)
    }

    /// The certificate's RSA modulus and exponent, as big-endian bytes without leading zeros.
    public var publicNumbers: (modulus: Data, exponent: Data)? {
        guard let certificate, let key = SecCertificateCopyKey(certificate) else { return nil }
        return Self.rsaNumbers(key)
    }

    /// Modulus and exponent of an RSA public key.
    public static func rsaNumbers(_ key: SecKey) -> (modulus: Data, exponent: Data)? {
        guard let der = SecKeyCopyExternalRepresentation(key, nil) as Data?,
              let outer = DER.read(der), outer.tag == 0x30, let parts = DER.readAll(outer.body), parts.count >= 2,
              parts[0].tag == 0x02, parts[1].tag == 0x02 else { return nil }
        func trimmed(_ d: Data) -> Data { Data(d.drop { $0 == 0 }) }
        return (trimmed(parts[0].body), trimmed(parts[1].body))
    }

    /// The `SecIdentity` TLS wants. On the Mac it is made in memory; on iOS, where that needs a
    /// private call, the key and certificate go into this app's Keychain and come back joined.
    public func secIdentity() throws -> SecIdentity {
        guard let certificate, let key = privateKey else { throw ServiceFailure("The TV pairing is damaged: pair the TV again") }
        #if os(macOS)
        typealias Create = @convention(c) (CFAllocator?, SecCertificate, SecKey) -> Unmanaged<SecIdentity>?
        if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SecIdentityCreate") {
            let create = unsafeBitCast(symbol, to: Create.self)
            if let identity = create(nil, certificate, key)?.takeRetainedValue() { return identity }
        }
        #endif
        return try keychainIdentity(certificate: certificate, key: key)
    }

    private func keychainIdentity(certificate: SecCertificate, key: SecKey) throws -> SecIdentity {
        let label = "House Control TV " + certificateDER.prefix(64).base64EncodedString().suffix(16)
        let addKey: [String: Any] = [
            kSecClass as String: kSecClassKey, kSecValueRef as String: key, kSecAttrLabel as String: label,
            kSecAttrIsPermanent as String: true, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let keyStatus = SecItemAdd(addKey as CFDictionary, nil)
        let addCert: [String: Any] = [kSecClass as String: kSecClassCertificate, kSecValueRef as String: certificate, kSecAttrLabel as String: label]
        let certStatus = SecItemAdd(addCert as CFDictionary, nil)
        guard [errSecSuccess, errSecDuplicateItem].contains(keyStatus), [errSecSuccess, errSecDuplicateItem].contains(certStatus) else {
            throw ServiceFailure("Could not keep the TV's certificate (Keychain error \(keyStatus)/\(certStatus))")
        }
        let query: [String: Any] = [kSecClass as String: kSecClassIdentity, kSecReturnRef as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitAll]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let all = out as? [SecIdentity] else {
            throw ServiceFailure("Could not find the TV's certificate in the Keychain")
        }
        for identity in all {
            var cert: SecCertificate?
            if SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert,
               SecCertificateCopyData(cert) as Data == certificateDER { return identity }
        }
        throw ServiceFailure("Could not find the TV's certificate in the Keychain")
    }
}

/// The few DER (ASN.1) shapes a certificate needs, and a reader for TLV structures.
enum DER {
    static func tlv(_ tag: UInt8, _ body: Data) -> Data {
        var out = Data([tag])
        let n = body.count
        if n < 0x80 {
            out.append(UInt8(n))
        } else {
            var bytes: [UInt8] = []
            var v = n
            while v > 0 { bytes.insert(UInt8(v & 0xFF), at: 0); v >>= 8 }
            out.append(0x80 | UInt8(bytes.count))
            out.append(contentsOf: bytes)
        }
        out.append(body)
        return out
    }

    static func sequence(_ items: [Data]) -> Data { tlv(0x30, items.reduce(Data(), +)) }
    static func set(_ items: [Data]) -> Data { tlv(0x31, items.reduce(Data(), +)) }
    static let null = Data([0x05, 0x00])
    static func explicit(_ n: UInt8, _ inner: Data) -> Data { tlv(0xA0 | n, inner) }
    static func utf8(_ s: String) -> Data { tlv(0x0C, Data(s.utf8)) }
    static func bitString(_ d: Data) -> Data { tlv(0x03, Data([0]) + d) }

    /// A non-negative INTEGER from big-endian bytes.
    static func integer(_ bytes: Data) -> Data {
        var b = Data(bytes.drop { $0 == 0 })
        if b.isEmpty { b = Data([0]) }
        if b[b.startIndex] & 0x80 != 0 { b.insert(0, at: b.startIndex) }
        return tlv(0x02, b)
    }

    static func oid(_ parts: [UInt]) -> Data {
        var body = Data([UInt8(parts[0] * 40 + parts[1])])
        for var v in parts.dropFirst(2) {
            var chunk: [UInt8] = [UInt8(v & 0x7F)]
            v >>= 7
            while v > 0 { chunk.insert(UInt8(v & 0x7F) | 0x80, at: 0); v >>= 7 }
            body.append(contentsOf: chunk)
        }
        return tlv(0x06, body)
    }

    /// UTCTime before 2050, GeneralizedTime after, as RFC 5280 wants.
    static func time(_ date: Date) -> Data {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        let year = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: date).year ?? 2000
        if year < 2050 {
            f.dateFormat = "yyMMddHHmmss'Z'"
            return tlv(0x17, Data(f.string(from: date).utf8))
        }
        f.dateFormat = "yyyyMMddHHmmss'Z'"
        return tlv(0x18, Data(f.string(from: date).utf8))
    }

    struct Element {
        var tag: UInt8
        var body: Data
        var size: Int
    }

    /// The first element of `data`, or nil when it is cut short.
    static func read(_ data: Data) -> Element? {
        let d = [UInt8](data)
        guard d.count >= 2 else { return nil }
        var length = Int(d[1])
        var header = 2
        if length & 0x80 != 0 {
            let n = length & 0x7F
            guard n > 0, n <= 4, d.count >= 2 + n else { return nil }
            length = d[2..<(2 + n)].reduce(0) { $0 << 8 | Int($1) }
            header = 2 + n
        }
        guard d.count >= header + length else { return nil }
        return Element(tag: d[0], body: Data(d[header..<(header + length)]), size: header + length)
    }

    static func readAll(_ data: Data) -> [Element]? {
        var out: [Element] = []
        var rest = data
        while !rest.isEmpty {
            guard let e = read(rest) else { return nil }
            out.append(e)
            rest = rest.dropFirst(e.size)
            rest = Data(rest)
        }
        return out
    }
}
