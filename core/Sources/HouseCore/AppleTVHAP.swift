import Foundation
import CryptoKit
import Security

// Pure-Swift cryptographic primitives and binary encodings used to talk to Apple TVs:
// - arbitrary-precision arithmetic for RFC 5054 3072-bit SRP-6a (`BigUInt`, `HAPSRP`)
// - HomeKit Accessory Protocol TLV8 & ChaCha20-Poly1305 session framing (`HAPTLV8`, `HAPChaChaCipher`, `HAPSession`)
// - OPACK binary serialization for Apple's Companion Link (`OPACK`)
// - Minimal `bplist00` writer and `RTIKeyedArchiver` payloads for remote text input (`BinaryPlistWriter`)

// MARK: - Arbitrary-precision unsigned integers (for 3072-bit SRP-6a)

/// Minimal unsigned big integer backed by little-endian 32-bit limbs so intermediate
/// products fit cleanly in `UInt64` without overflow.
struct BigUInt: Equatable, Comparable {
    /// Least-significant limb first, with no trailing zero limbs.
    private(set) var limbs: [UInt32]

    static let zero = BigUInt(limbs: [])
    static let one = BigUInt(1)

    init(limbs: [UInt32]) {
        var trimmed = limbs
        while trimmed.last == 0 { trimmed.removeLast() }
        self.limbs = trimmed
    }

    init(_ value: UInt64) {
        if value == 0 {
            limbs = []
        } else if value <= UInt64(UInt32.max) {
            limbs = [UInt32(value)]
        } else {
            limbs = [UInt32(value & 0xFFFF_FFFF), UInt32(value >> 32)]
        }
    }

    /// Big-endian byte representation.
    init(data: Data) {
        let stripped = data.drop { $0 == 0 }
        guard !stripped.isEmpty else {
            self.init(limbs: [])
            return
        }
        let bytes = [UInt8](stripped)
        var out: [UInt32] = []
        out.reserveCapacity((bytes.count + 3) / 4)
        var i = bytes.count
        while i > 0 {
            let start = max(0, i - 4)
            var limb: UInt32 = 0
            for j in start..<i {
                limb = (limb << 8) | UInt32(bytes[j])
            }
            out.append(limb)
            i = start
        }
        self.init(limbs: out)
    }

    init?(hex: String) {
        let clean = hex.filter { !$0.isWhitespace }
        let even = clean.count % 2 == 0 ? clean : "0" + clean
        guard let data = Data(hex: even) else { return nil }
        self.init(data: data)
    }

    var isZero: Bool { limbs.isEmpty }

    /// Minimal big-endian bytes; a single zero byte for `0` (matching `srptools.utils.int_to_bytes`).
    var bytes: Data {
        guard !limbs.isEmpty else { return Data([0]) }
        var out = Data()
        out.reserveCapacity(limbs.count * 4)
        for idx in stride(from: limbs.count - 1, through: 0, by: -1) {
            let v = limbs[idx]
            let b0 = UInt8((v >> 24) & 0xFF)
            let b1 = UInt8((v >> 16) & 0xFF)
            let b2 = UInt8((v >> 8) & 0xFF)
            let b3 = UInt8(v & 0xFF)
            if idx == limbs.count - 1 {
                if b0 != 0 { out.append(contentsOf: [b0, b1, b2, b3]) }
                else if b1 != 0 { out.append(contentsOf: [b1, b2, b3]) }
                else if b2 != 0 { out.append(contentsOf: [b2, b3]) }
                else { out.append(b3) }
            } else {
                out.append(contentsOf: [b0, b1, b2, b3])
            }
        }
        return out
    }

    /// Big-endian bytes left-padded with zeros to `count` bytes.
    func paddedBytes(_ count: Int) -> Data {
        let raw = bytes
        if raw.count >= count { return raw }
        return Data(repeating: 0, count: count - raw.count) + raw
    }

    var bitLength: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    func bit(at index: Int) -> Bool {
        let limbIndex = index / 32
        guard limbIndex < limbs.count else { return false }
        return (limbs[limbIndex] & (UInt32(1) << (index % 32))) != 0
    }

    static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count
        }
        for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
            if lhs.limbs[i] != rhs.limbs[i] {
                return lhs.limbs[i] < rhs.limbs[i]
            }
        }
        return false
    }

    static func + (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        let n = max(lhs.limbs.count, rhs.limbs.count)
        var out = [UInt32]()
        out.reserveCapacity(n + 1)
        var carry: UInt64 = 0
        for i in 0..<n {
            let a = i < lhs.limbs.count ? UInt64(lhs.limbs[i]) : 0
            let b = i < rhs.limbs.count ? UInt64(rhs.limbs[i]) : 0
            let sum = a + b + carry
            out.append(UInt32(sum & 0xFFFF_FFFF))
            carry = sum >> 32
        }
        if carry > 0 { out.append(UInt32(carry)) }
        return BigUInt(limbs: out)
    }

    /// Subtracts `rhs` from `lhs`; requires `lhs >= rhs`.
    static func - (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        precondition(lhs >= rhs, "BigUInt underflow")
        var out = [UInt32]()
        out.reserveCapacity(lhs.limbs.count)
        var borrow: Int64 = 0
        for i in 0..<lhs.limbs.count {
            let a = Int64(lhs.limbs[i])
            let b = i < rhs.limbs.count ? Int64(rhs.limbs[i]) : 0
            var diff = a - b - borrow
            if diff < 0 {
                diff += 1 << 32
                borrow = 1
            } else {
                borrow = 0
            }
            out.append(UInt32(diff))
        }
        return BigUInt(limbs: out)
    }

    static func * (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        if lhs.isZero || rhs.isZero { return .zero }
        var out = [UInt32](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
        for i in 0..<lhs.limbs.count {
            let a = UInt64(lhs.limbs[i])
            var carry: UInt64 = 0
            for j in 0..<rhs.limbs.count {
                let prod = a * UInt64(rhs.limbs[j]) + UInt64(out[i + j]) + carry
                out[i + j] = UInt32(prod & 0xFFFF_FFFF)
                carry = prod >> 32
            }
            out[i + rhs.limbs.count] &+= UInt32(carry)
        }
        return BigUInt(limbs: out)
    }

    func shiftLeft(_ bits: Int) -> BigUInt {
        guard !isZero, bits > 0 else { return self }
        let wordShift = bits / 32
        let bitShift = bits % 32
        var out = [UInt32](repeating: 0, count: wordShift)
        if bitShift == 0 {
            out.append(contentsOf: limbs)
        } else {
            var carry: UInt32 = 0
            for limb in limbs {
                out.append((limb << bitShift) | carry)
                carry = limb >> (32 - bitShift)
            }
            if carry != 0 { out.append(carry) }
        }
        return BigUInt(limbs: out)
    }

    func shiftRight(_ bits: Int) -> BigUInt {
        guard !isZero, bits > 0 else { return self }
        let wordShift = bits / 32
        let bitShift = bits % 32
        guard wordShift < limbs.count else { return .zero }
        if bitShift == 0 {
            return BigUInt(limbs: Array(limbs[wordShift...]))
        }
        var out = [UInt32](repeating: 0, count: limbs.count - wordShift)
        for i in wordShift..<limbs.count {
            let low = limbs[i] >> bitShift
            let high = (i + 1 < limbs.count) ? (limbs[i + 1] << (32 - bitShift)) : 0
            out[i - wordShift] = low | high
        }
        return BigUInt(limbs: out)
    }

    /// Knuth Algorithm D division using 32-bit limbs.
    func divMod(_ divisor: BigUInt) -> (q: BigUInt, r: BigUInt) {
        precondition(!divisor.isZero, "Division by zero")
        if self < divisor { return (.zero, self) }
        if divisor.limbs.count == 1 {
            let d = UInt64(divisor.limbs[0])
            var q = [UInt32](repeating: 0, count: limbs.count)
            var rem: UInt64 = 0
            for i in stride(from: limbs.count - 1, through: 0, by: -1) {
                let cur = (rem << 32) | UInt64(limbs[i])
                q[i] = UInt32(cur / d)
                rem = cur % d
            }
            return (BigUInt(limbs: q), BigUInt(rem))
        }

        let shift = divisor.limbs.last!.leadingZeroBitCount
        var u = shiftLeft(shift).limbs
        let v = divisor.shiftLeft(shift).limbs
        let n = v.count
        let m = u.count - n
        u.append(0) // extra top limb u[m + n]

        var q = [UInt32](repeating: 0, count: m + 1)
        let base: UInt64 = 1 << 32
        let v1 = UInt64(v[n - 1])
        let v0 = UInt64(v[n - 2])

        for j in stride(from: m, through: 0, by: -1) {
            let top2 = (UInt64(u[j + n]) << 32) | UInt64(u[j + n - 1])
            let u0 = UInt64(u[j + n - 2])
            var qhat = top2 / v1
            var rhat = top2 % v1
            while qhat >= base || qhat * v0 > (rhat << 32) | u0 {
                qhat -= 1
                rhat += v1
                if rhat >= base { break }
            }

            var borrow: Int64 = 0
            for i in 0..<n {
                let p = qhat * UInt64(v[i])
                let sub = Int64(u[j + i]) - Int64(p & 0xFFFF_FFFF) - borrow
                u[j + i] = UInt32(truncatingIfNeeded: sub)
                borrow = Int64(p >> 32) - (sub >> 32)
            }
            let lastSub = Int64(u[j + n]) - borrow
            u[j + n] = UInt32(truncatingIfNeeded: lastSub)
            if lastSub < 0 {
                qhat -= 1
                var carry: UInt64 = 0
                for i in 0..<n {
                    let sum = UInt64(u[j + i]) + UInt64(v[i]) + carry
                    u[j + i] = UInt32(sum & 0xFFFF_FFFF)
                    carry = sum >> 32
                }
                u[j + n] &+= UInt32(carry)
            }
            q[j] = UInt32(qhat)
        }
        let rem = BigUInt(limbs: Array(u[0..<n])).shiftRight(shift)
        return (BigUInt(limbs: q), rem)
    }

    func mod(_ m: BigUInt) -> BigUInt {
        divMod(m).r
    }

    func modPow(_ exp: BigUInt, mod m: BigUInt) -> BigUInt {
        precondition(!m.isZero, "Modulus cannot be zero")
        if m == .one { return .zero }
        var result = BigUInt.one
        var base = self.mod(m)
        let bits = exp.bitLength
        for i in 0..<bits {
            if exp.bit(at: i) {
                result = (result * base).mod(m)
            }
            if i + 1 < bits {
                base = (base * base).mod(m)
            }
        }
        return result
    }
}

// MARK: - HAP TLV8

enum HAPTLV8 {
    static let method: UInt8 = 0x00
    static let identifier: UInt8 = 0x01
    static let salt: UInt8 = 0x02
    static let publicKey: UInt8 = 0x03
    static let proof: UInt8 = 0x04
    static let encryptedData: UInt8 = 0x05
    static let seqNo: UInt8 = 0x06
    static let error: UInt8 = 0x07
    static let backOff: UInt8 = 0x08
    static let signature: UInt8 = 0x0A
    static let name: UInt8 = 0x11
    static let flags: UInt8 = 0x13

    static let errAuthentication: UInt8 = 0x02
    static let errBackOff: UInt8 = 0x03
    static let errMaxPeers: UInt8 = 0x04
    static let errMaxTries: UInt8 = 0x05
    static let errUnavailable: UInt8 = 0x06
    static let errBusy: UInt8 = 0x07

    static func encode(_ items: [(UInt8, Data)]) -> Data {
        var out = Data()
        for (tag, value) in items {
            if value.isEmpty {
                out.append(tag)
                out.append(0)
                continue
            }
            var offset = 0
            while offset < value.count {
                let chunk = min(255, value.count - offset)
                out.append(tag)
                out.append(UInt8(chunk))
                out.append(value[value.index(value.startIndex, offsetBy: offset)..<value.index(value.startIndex, offsetBy: offset + chunk)])
                offset += chunk
            }
        }
        return out
    }

    static func decode(_ data: Data) -> [UInt8: Data] {
        var out: [UInt8: Data] = [:]
        var i = 0
        let bytes = [UInt8](data)
        while i + 2 <= bytes.count {
            let tag = bytes[i]
            let len = Int(bytes[i + 1])
            i += 2
            guard i + len <= bytes.count else { break }
            let slice = Data(bytes[i..<(i + len)])
            if let existing = out[tag] {
                out[tag] = existing + slice
            } else {
                out[tag] = slice
            }
            i += len
        }
        return out
    }

    static func errorMessage(_ code: UInt8) -> String {
        switch code {
        case errAuthentication:
            return "That is not the code on the TV"
        case errBackOff, errMaxTries:
            return "Too many pairing attempts: wait a moment and try again"
        case errUnavailable:
            return "Apple TV refused pairing. On the Apple TV, open Settings › AirPlay and HomeKit › Allow Access and choose Anyone on the Same Network."
        case errBusy:
            return "Apple TV is busy pairing with another device"
        default:
            return "Apple TV refused to pair (error \(code))"
        }
    }
}

// MARK: - HAP Credentials & ChaCha20-Poly1305

struct HAPCredentials: Equatable {
    var ltpk: Data      // Apple TV Ed25519 public key (32 bytes)
    var ltsk: Data      // Client Ed25519 private key (32 bytes)
    var atvId: Data     // Apple TV pairing identifier
    var clientId: Data  // Client pairing identifier

    init(ltpk: Data, ltsk: Data, atvId: Data, clientId: Data) {
        self.ltpk = ltpk
        self.ltsk = ltsk
        self.atvId = atvId
        self.clientId = clientId
    }

    init?(secrets: [String: String], prefix: String) {
        guard let ltpk = secrets["\(prefix)Ltpk"].flatMap({ Data(base64Encoded: $0) }),
              let ltsk = secrets["\(prefix)Ltsk"].flatMap({ Data(base64Encoded: $0) }),
              let atvId = secrets["\(prefix)AtvId"].flatMap({ Data(base64Encoded: $0) }),
              let clientId = secrets["\(prefix)ClientId"].flatMap({ Data(base64Encoded: $0) }) else {
            return nil
        }
        self.init(ltpk: ltpk, ltsk: ltsk, atvId: atvId, clientId: clientId)
    }

    func write(to secrets: inout [String: String], prefix: String) {
        secrets["\(prefix)Ltpk"] = ltpk.base64EncodedString()
        secrets["\(prefix)Ltsk"] = ltsk.base64EncodedString()
        secrets["\(prefix)AtvId"] = atvId.base64EncodedString()
        secrets["\(prefix)ClientId"] = clientId.base64EncodedString()
    }
}

/// ChaCha20-Poly1305 cipher matching `pyatv.support.chacha20`:
/// - `nonceLength == 8` (AirPlay HAPSession & Pair-Setup/Verify): `00 00 00 00 || counter_le64`
/// - `nonceLength == 12` (Companion frames): `counter_le64 || 00 00 00 00`
final class HAPChaChaCipher {
    private let outKey: SymmetricKey
    private let inKey: SymmetricKey
    private let nonceLength: Int
    private var outCounter: UInt64 = 0
    private var inCounter: UInt64 = 0

    init(outputKey: Data, inputKey: Data, nonceLength: Int = 8) {
        self.outKey = SymmetricKey(data: outputKey)
        self.inKey = SymmetricKey(data: inputKey)
        self.nonceLength = nonceLength
    }

    private func counterNonce(_ counter: UInt64) -> Data {
        var le = counter.littleEndian
        let counterBytes = withUnsafeBytes(of: &le) { Data($0) }
        if nonceLength == 12 {
            return counterBytes + Data(repeating: 0, count: 4)
        }
        return Data(repeating: 0, count: 4) + counterBytes
    }

    static func padNonce(_ nonce: Data) -> Data {
        if nonce.count >= 12 { return Data(nonce.prefix(12)) }
        return Data(repeating: 0, count: 12 - nonce.count) + nonce
    }

    func encrypt(_ plaintext: Data, nonce: Data? = nil, aad: Data? = nil) throws -> Data {
        let rawNonce: Data
        if let nonce {
            rawNonce = Self.padNonce(nonce)
        } else {
            rawNonce = counterNonce(outCounter)
            outCounter &+= 1
        }
        let chachaNonce = try ChaChaPoly.Nonce(data: rawNonce)
        let sealed = try ChaChaPoly.seal(plaintext, using: outKey, nonce: chachaNonce, authenticating: aad ?? Data())
        return sealed.ciphertext + sealed.tag
    }

    func decrypt(_ ciphertextWithTag: Data, nonce: Data? = nil, aad: Data? = nil) throws -> Data {
        guard ciphertextWithTag.count >= 16 else {
            throw ServiceFailure("Apple TV returned an incomplete encrypted frame")
        }
        let rawNonce: Data
        if let nonce {
            rawNonce = Self.padNonce(nonce)
        } else {
            rawNonce = counterNonce(inCounter)
            inCounter &+= 1
        }
        let chachaNonce = try ChaChaPoly.Nonce(data: rawNonce)
        let cipherLen = ciphertextWithTag.count - 16
        let ciphertext = ciphertextWithTag.prefix(cipherLen)
        let tag = ciphertextWithTag.suffix(16)
        let box = try ChaChaPoly.SealedBox(nonce: chachaNonce, ciphertext: ciphertext, tag: tag)
        return try ChaChaPoly.open(box, using: inKey, authenticating: aad ?? Data())
    }
}

/// HAP IP encrypted stream framing (1024-byte blocks with 2-byte LE length AAD + 16-byte tag).
final class HAPSession {
    static let frameLength = 1024
    static let tagLength = 16

    private var cipher: HAPChaChaCipher?
    private var buffer = Data()

    var isEnabled: Bool { cipher != nil }

    func enable(outputKey: Data, inputKey: Data) {
        cipher = HAPChaChaCipher(outputKey: outputKey, inputKey: inputKey, nonceLength: 8)
    }

    func encrypt(_ data: Data) throws -> Data {
        guard let cipher else { return data }
        var out = Data()
        var offset = 0
        while offset < data.count {
            let chunkLen = min(Self.frameLength, data.count - offset)
            let chunk = data[data.index(data.startIndex, offsetBy: offset)..<data.index(data.startIndex, offsetBy: offset + chunkLen)]
            var lenLE = UInt16(chunkLen).littleEndian
            let aad = withUnsafeBytes(of: &lenLE) { Data($0) }
            let sealed = try cipher.encrypt(Data(chunk), aad: aad)
            out.append(aad)
            out.append(sealed)
            offset += chunkLen
        }
        return out
    }

    func decrypt(_ data: Data) throws -> Data {
        guard let cipher else { return data }
        buffer.append(data)
        var out = Data()
        while buffer.count >= 2 {
            let lenBytes = buffer.prefix(2)
            let len = Int(lenBytes[lenBytes.startIndex]) | (Int(lenBytes[lenBytes.index(after: lenBytes.startIndex)]) << 8)
            let total = 2 + len + Self.tagLength
            guard buffer.count >= total else { break }
            let block = buffer[buffer.index(buffer.startIndex, offsetBy: 2)..<buffer.index(buffer.startIndex, offsetBy: total)]
            let plain = try cipher.decrypt(Data(block), aad: Data(lenBytes))
            out.append(plain)
            buffer = Data(buffer.dropFirst(total))
        }
        return out
    }
}

// MARK: - HAP SRP-6a (RFC 5054 3072-bit + SHA-512)

enum HAPSRP {
    static let primeBytes = 384
    static let generator = BigUInt(5)
    static let prime = BigUInt(hex: """
        FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA6\
        3B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245\
        E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F2411\
        7C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F\
        83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08\
        CA18217C32905E462E36CE3BE39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9\
        DE2BCBF6955817183995497CEA956AE515D2261898FA051015728E5A8AAAC42DAD33170D\
        04507A33A85521ABDF1CBA64ECFB850458DBEF0A8AEA71575D060C7DB3970F85A6E1E4C7\
        ABF5AE8CDB0933D71E8C94E04A25619DCEE3D2261AD2EE6BF12FFA06D98A0864D8760273\
        3EC86A64521F2B18177B200CBBE117577A615D6C770988C0BAD946E208E24FA074E5AB31\
        43DB5BFCE0FD108E4B82D120A93AD2CAFFFFFFFFFFFFFFFF
        """)!

    private static let multiplier: BigUInt = {
        let digest = sha512(prime.bytes, generator.paddedBytes(primeBytes))
        return BigUInt(data: digest)
    }()

    static func sha512(_ parts: Data...) -> Data {
        var h = SHA512()
        for part in parts { h.update(data: part) }
        return Data(h.finalize())
    }

    static func hkdf(salt: String, info: String, sharedSecret: Data) -> Data {
        let key = HKDF<SHA512>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: sharedSecret),
            salt: Data(salt.utf8),
            info: Data(info.utf8),
            outputByteCount: 32
        )
        return key.withUnsafeBytes { Data($0) }
    }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    static func clientPublic(privateKey a: BigUInt) -> BigUInt {
        generator.modPow(a, mod: prime)
    }

    /// Computes SRP-6a client public `A`, proof `M1`, expected server proof `M2`, and session key `K`.
    static func process(pin: String, salt: Data, serverPublic BData: Data, clientPrivate a: BigUInt) throws -> (A: Data, M1: Data, M2: Data, K: Data) {
        let B = BigUInt(data: BData)
        guard !B.isZero, !B.mod(prime).isZero else {
            throw ServiceFailure("Apple TV sent an invalid pairing key")
        }
        let A = clientPublic(privateKey: a)
        let innerHash = sha512(Data("Pair-Setup:\(pin)".utf8))
        let x = BigUInt(data: sha512(salt, innerHash))
        let v = generator.modPow(x, mod: prime)
        let u = BigUInt(data: sha512(A.paddedBytes(primeBytes), B.paddedBytes(primeBytes)))
        let kv = (multiplier * v).mod(prime)
        let base = B >= kv ? (B - kv) : (B + prime - kv)
        let exp = a + (u * x)
        let S = base.modPow(exp, mod: prime)
        let K = sha512(S.bytes)

        let hn = [UInt8](sha512(prime.bytes))
        let hg = [UInt8](sha512(generator.bytes))
        let xorBytes = BigUInt(data: Data(zip(hn, hg).map { $0 ^ $1 })).bytes
        let hi = BigUInt(data: sha512(Data("Pair-Setup".utf8))).bytes
        let aBytes = A.bytes
        let bBytes = B.bytes
        let M1 = sha512(xorBytes, hi, salt, aBytes, bBytes, K)
        let M2 = sha512(aBytes, M1, K)
        return (aBytes, M1, M2, K)
    }

    static func step3(pairingId: Data, signingKey: Curve25519.Signing.PrivateKey, sessionKeyK: Data, name: String?) throws -> (encrypted: Data, encryptKey: Data) {
        let iosDeviceX = hkdf(salt: "Pair-Setup-Controller-Sign-Salt", info: "Pair-Setup-Controller-Sign-Info", sharedSecret: sessionKeyK)
        let encryptKey = hkdf(salt: "Pair-Setup-Encrypt-Salt", info: "Pair-Setup-Encrypt-Info", sharedSecret: sessionKeyK)
        let pub = signingKey.publicKey.rawRepresentation
        let signature = try signingKey.signature(for: iosDeviceX + pairingId + pub)
        var items: [(UInt8, Data)] = [
            (HAPTLV8.identifier, pairingId),
            (HAPTLV8.publicKey, pub),
            (HAPTLV8.signature, signature),
        ]
        if let name, !name.isEmpty {
            items.append((HAPTLV8.name, OPACK.pack(.dict([(.string("name"), .string(name))]))))
        }
        let cipher = HAPChaChaCipher(outputKey: encryptKey, inputKey: encryptKey)
        let encrypted = try cipher.encrypt(HAPTLV8.encode(items), nonce: Data("PS-Msg05".utf8))
        return (encrypted, encryptKey)
    }

    static func step4(encrypted: Data, encryptKey: Data, signingKey: Curve25519.Signing.PrivateKey, pairingId: Data) throws -> HAPCredentials {
        let cipher = HAPChaChaCipher(outputKey: encryptKey, inputKey: encryptKey)
        let plain: Data
        do {
            plain = try cipher.decrypt(encrypted, nonce: Data("PS-Msg06".utf8))
        } catch {
            throw ServiceFailure("Could not verify Apple TV pairing response")
        }
        let tlv = HAPTLV8.decode(plain)
        guard let atvId = tlv[HAPTLV8.identifier], let ltpk = tlv[HAPTLV8.publicKey] else {
            throw ServiceFailure("Apple TV returned incomplete pairing credentials")
        }
        return HAPCredentials(ltpk: ltpk, ltsk: signingKey.rawRepresentation, atvId: atvId, clientId: pairingId)
    }

    static func verify1(credentials: HAPCredentials, ephemeralPrivate: Curve25519.KeyAgreement.PrivateKey,
                        serverPublic: Data, encrypted: Data) throws -> (encryptedM3: Data, sharedSecret: Data) {
        let peerPublic = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: serverPublic)
        let shared = try ephemeralPrivate.sharedSecretFromKeyAgreement(with: peerPublic)
        let sharedSecret = shared.withUnsafeBytes { Data($0) }
        let sessionKey = hkdf(salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info", sharedSecret: sharedSecret)
        let cipher = HAPChaChaCipher(outputKey: sessionKey, inputKey: sessionKey)
        let decrypted: Data
        do {
            decrypted = try cipher.decrypt(encrypted, nonce: Data("PV-Msg02".utf8))
        } catch {
            throw ServiceFailure("Apple TV rejected saved credentials: pair this Apple TV again")
        }
        let tlv = HAPTLV8.decode(decrypted)
        guard let identifier = tlv[HAPTLV8.identifier], let signature = tlv[HAPTLV8.signature],
              identifier == credentials.atvId else {
            throw ServiceFailure("Apple TV identity did not match saved credentials")
        }
        let ephPub = ephemeralPrivate.publicKey.rawRepresentation
        let ltpk = try Curve25519.Signing.PublicKey(rawRepresentation: credentials.ltpk)
        guard ltpk.isValidSignature(signature, for: serverPublic + identifier + ephPub) else {
            throw ServiceFailure("Apple TV signature check failed: pair this Apple TV again")
        }
        let ltsk = try Curve25519.Signing.PrivateKey(rawRepresentation: credentials.ltsk)
        let clientSig = try ltsk.signature(for: ephPub + credentials.clientId + serverPublic)
        let payload = HAPTLV8.encode([(HAPTLV8.identifier, credentials.clientId), (HAPTLV8.signature, clientSig)])
        let encryptedM3 = try cipher.encrypt(payload, nonce: Data("PV-Msg03".utf8))
        return (encryptedM3, sharedSecret)
    }

    static func deriveKeys(sharedSecret: Data, salt: String, outputInfo: String, inputInfo: String) -> (output: Data, input: Data) {
        (hkdf(salt: salt, info: outputInfo, sharedSecret: sharedSecret),
         hkdf(salt: salt, info: inputInfo, sharedSecret: sharedSecret))
    }
}

// MARK: - OPACK binary serialization

enum OPACKValue: Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case data(Data)
    case uuid(UUID)
    case array([OPACKValue])
    case dict([(OPACKValue, OPACKValue)])

    static func == (lhs: OPACKValue, rhs: OPACKValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): return true
        case (.bool(let a), .bool(let b)): return a == b
        case (.int(let a), .int(let b)): return a == b
        case (.uint(let a), .uint(let b)): return a == b
        case (.int(let a), .uint(let b)): return a >= 0 && UInt64(a) == b
        case (.uint(let a), .int(let b)): return b >= 0 && a == UInt64(b)
        case (.double(let a), .double(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.data(let a), .data(let b)): return a == b
        case (.uuid(let a), .uuid(let b)): return a == b
        case (.array(let a), .array(let b)): return a == b
        case (.dict(let a), .dict(let b)):
            guard a.count == b.count else { return false }
            for ((k1, v1), (k2, v2)) in zip(a, b) {
                if k1 != k2 || v1 != v2 { return false }
            }
            return true
        default: return false
        }
    }

    subscript(key: String) -> OPACKValue? {
        guard case .dict(let pairs) = self else { return nil }
        return pairs.first { $0.0 == .string(key) }?.1
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var dataValue: Data? {
        if case .data(let d) = self { return d }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let v): return Int(exactly: v)
        case .uint(let v): return Int(exactly: v)
        default: return nil
        }
    }

    var uint64Value: UInt64? {
        switch self {
        case .uint(let v): return v
        case .int(let v) where v >= 0: return UInt64(v)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let v): return v
        case .int(let v): return Double(v)
        case .uint(let v): return Double(v)
        default: return nil
        }
    }

    var dictPairs: [(OPACKValue, OPACKValue)]? {
        if case .dict(let pairs) = self { return pairs }
        return nil
    }

    static func dict(_ pairs: [(String, OPACKValue)]) -> OPACKValue {
        .dict(pairs.map { (.string($0.0), $0.1) })
    }
}

enum OPACK {
    enum DecodeError: Error { case malformed, unsupportedTag(UInt8), tooDeep }
    private static let maxDepth = 64

    static func pack(_ value: OPACKValue) -> Data {
        var objectList: [Data] = []
        return packNode(value, objectList: &objectList)
    }

    private static func leBytes(_ value: UInt64, count: Int) -> Data {
        var out = Data(capacity: count)
        var v = value
        for _ in 0..<count {
            out.append(UInt8(v & 0xFF))
            v >>= 8
        }
        return out
    }

    private static func packUInt(_ value: UInt64) -> Data {
        if value < 0x28 {
            return Data([UInt8(value + 8)])
        } else if value <= 0xFF {
            return Data([0x30]) + leBytes(value, count: 1)
        } else if value <= 0xFFFF {
            return Data([0x31]) + leBytes(value, count: 2)
        } else if value <= 0xFFFF_FFFF {
            return Data([0x32]) + leBytes(value, count: 4)
        } else {
            return Data([0x33]) + leBytes(value, count: 8)
        }
    }

    private static func packNode(_ value: OPACKValue, objectList: inout [Data]) -> Data {
        var packed = Data()
        switch value {
        case .null:
            packed = Data([0x04])
        case .bool(let b):
            packed = Data([b ? 0x01 : 0x02])
        case .uuid(let u):
            let raw = withUnsafeBytes(of: u.uuid) { Data($0) }
            packed = Data([0x05]) + raw
        case .uint(let v):
            packed = packUInt(v)
        case .int(let v):
            if v >= 0 {
                packed = packUInt(UInt64(v))
            } else {
                packed = Data([0x33]) + leBytes(UInt64(bitPattern: v), count: 8)
            }
        case .double(let d):
            packed = Data([0x36]) + leBytes(d.bitPattern, count: 8)
        case .string(let s):
            let encoded = Data(s.utf8)
            let len = UInt64(encoded.count)
            if len <= 0x20 {
                packed = Data([UInt8(0x40 + len)]) + encoded
            } else if len <= 0xFF {
                packed = Data([0x61]) + leBytes(len, count: 1) + encoded
            } else if len <= 0xFFFF {
                packed = Data([0x62]) + leBytes(len, count: 2) + encoded
            } else if len <= 0xFF_FFFF {
                packed = Data([0x63]) + leBytes(len, count: 3) + encoded
            } else {
                packed = Data([0x64]) + leBytes(len, count: 4) + encoded
            }
        case .data(let d):
            let len = UInt64(d.count)
            if len <= 0x20 {
                packed = Data([UInt8(0x70 + len)]) + d
            } else if len <= 0xFF {
                packed = Data([0x91]) + leBytes(len, count: 1) + d
            } else if len <= 0xFFFF {
                packed = Data([0x92]) + leBytes(len, count: 2) + d
            } else if len <= 0xFFFF_FFFF {
                packed = Data([0x93]) + leBytes(len, count: 4) + d
            } else {
                packed = Data([0x94]) + leBytes(len, count: 8) + d
            }
        case .array(let items):
            packed.append(UInt8(0xD0 + min(items.count, 0xF)))
            for item in items {
                packed.append(packNode(item, objectList: &objectList))
            }
            if items.count >= 0xF { packed.append(0x03) }
        case .dict(let pairs):
            packed.append(UInt8(0xE0 + min(pairs.count, 0xF)))
            for (k, v) in pairs {
                packed.append(packNode(k, objectList: &objectList))
                packed.append(packNode(v, objectList: &objectList))
            }
            if pairs.count >= 0xF { packed.append(0x03) }
        }

        if let index = objectList.firstIndex(of: packed) {
            let idx = UInt64(index)
            if idx < 0x21 {
                return Data([UInt8(0xA0 + idx)])
            } else if idx <= 0xFF {
                return Data([0xC1]) + leBytes(idx, count: 1)
            } else if idx <= 0xFFFF {
                return Data([0xC2]) + leBytes(idx, count: 2)
            } else if idx <= 0xFFFF_FFFF {
                return Data([0xC3]) + leBytes(idx, count: 4)
            } else {
                return Data([0xC4]) + leBytes(idx, count: 8)
            }
        } else if packed.count > 1 {
            objectList.append(packed)
        }
        return packed
    }

    static func unpack(_ data: Data) throws -> OPACKValue {
        var objectList: [OPACKValue] = []
        var offset = 0
        return try unpackNode([UInt8](data), offset: &offset, objectList: &objectList, depth: 0)
    }

    private static func readLE(_ bytes: [UInt8], offset: inout Int, count: Int) throws -> UInt64 {
        guard offset + count <= bytes.count else { throw DecodeError.malformed }
        var out: UInt64 = 0
        for i in 0..<count {
            out |= UInt64(bytes[offset + i]) << (8 * i)
        }
        offset += count
        return out
    }

    private static func unpackNode(_ bytes: [UInt8], offset: inout Int, objectList: inout [OPACKValue], depth: Int) throws -> OPACKValue {
        guard depth < maxDepth else { throw DecodeError.tooDeep }
        guard offset < bytes.count else { throw DecodeError.malformed }
        let tag = bytes[offset]
        offset += 1

        let value: OPACKValue
        var addToList = true

        switch tag {
        case 0x01:
            value = .bool(true)
            addToList = false
        case 0x02:
            value = .bool(false)
            addToList = false
        case 0x04:
            value = .null
            addToList = false
        case 0x05:
            guard offset + 16 <= bytes.count else { throw DecodeError.malformed }
            let raw = Array(bytes[offset..<(offset + 16)])
            offset += 16
            let u: uuid_t = (raw[0], raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7],
                             raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15])
            value = .uuid(UUID(uuid: u))
        case 0x06:
            let v = try readLE(bytes, offset: &offset, count: 8)
            value = .uint(v)
        case 0x08...0x2F:
            value = .uint(UInt64(tag - 8))
            addToList = false
        case 0x30...0x33:
            let n = 1 << Int(tag & 0x0F)
            let v = try readLE(bytes, offset: &offset, count: n)
            value = .uint(v)
        case 0x35:
            let bits = UInt32(try readLE(bytes, offset: &offset, count: 4))
            value = .double(Double(Float(bitPattern: bits)))
        case 0x36:
            let bits = try readLE(bytes, offset: &offset, count: 8)
            value = .double(Double(bitPattern: bits))
        case 0x40...0x60:
            let len = Int(tag - 0x40)
            guard offset + len <= bytes.count else { throw DecodeError.malformed }
            guard let s = String(bytes: bytes[offset..<(offset + len)], encoding: .utf8) else { throw DecodeError.malformed }
            offset += len
            value = .string(s)
        case 0x61...0x64:
            let countBytes = Int(tag & 0x0F)
            let len = Int(try readLE(bytes, offset: &offset, count: countBytes))
            guard offset + len <= bytes.count else { throw DecodeError.malformed }
            guard let s = String(bytes: bytes[offset..<(offset + len)], encoding: .utf8) else { throw DecodeError.malformed }
            offset += len
            value = .string(s)
        case 0x70...0x90:
            let len = Int(tag - 0x70)
            guard offset + len <= bytes.count else { throw DecodeError.malformed }
            let d = Data(bytes[offset..<(offset + len)])
            offset += len
            value = .data(d)
        case 0x91...0x94:
            let countBytes = 1 << (Int(tag & 0x0F) - 1)
            let len = Int(try readLE(bytes, offset: &offset, count: countBytes))
            guard offset + len <= bytes.count else { throw DecodeError.malformed }
            let d = Data(bytes[offset..<(offset + len)])
            offset += len
            value = .data(d)
        case 0xD0...0xDF:
            let count = Int(tag & 0x0F)
            var out: [OPACKValue] = []
            if count == 0x0F {
                while true {
                    guard offset < bytes.count else { throw DecodeError.malformed }
                    if bytes[offset] == 0x03 { offset += 1; break }
                    out.append(try unpackNode(bytes, offset: &offset, objectList: &objectList, depth: depth + 1))
                }
            } else {
                out.reserveCapacity(count)
                for _ in 0..<count {
                    out.append(try unpackNode(bytes, offset: &offset, objectList: &objectList, depth: depth + 1))
                }
            }
            value = .array(out)
            addToList = false
        case 0xE0...0xEF:
            let count = Int(tag & 0x0F)
            var out: [(OPACKValue, OPACKValue)] = []
            if count == 0x0F {
                while true {
                    guard offset < bytes.count else { throw DecodeError.malformed }
                    if bytes[offset] == 0x03 { offset += 1; break }
                    let k = try unpackNode(bytes, offset: &offset, objectList: &objectList, depth: depth + 1)
                    let v = try unpackNode(bytes, offset: &offset, objectList: &objectList, depth: depth + 1)
                    out.append((k, v))
                }
            } else {
                out.reserveCapacity(count)
                for _ in 0..<count {
                    let k = try unpackNode(bytes, offset: &offset, objectList: &objectList, depth: depth + 1)
                    let v = try unpackNode(bytes, offset: &offset, objectList: &objectList, depth: depth + 1)
                    out.append((k, v))
                }
            }
            value = .dict(out)
            addToList = false
        case 0xA0...0xC0:
            let idx = Int(tag - 0xA0)
            guard idx < objectList.count else { throw DecodeError.malformed }
            return objectList[idx]
        case 0xC1...0xC4:
            let len = Int(tag - 0xC0)
            let idx = Int(try readLE(bytes, offset: &offset, count: len))
            guard idx < objectList.count else { throw DecodeError.malformed }
            return objectList[idx]
        default:
            throw DecodeError.unsupportedTag(tag)
        }

        if addToList && !objectList.contains(value) {
            objectList.append(value)
        }
        return value
    }
}

// MARK: - Minimal binary plist writer & RTIKeyedArchiver helpers

enum BinaryPlistWriter {
    enum Node {
        case int(Int64)
        case string(String)
        case data(Data)
        case uid(UInt8)
        case array([Node])
        case dict([(String, Node)])
    }

    static func encode(_ root: Node) -> Data {
        var objects: [Data] = []

        func countAndSize(_ marker: UInt8, _ count: Int) -> Data {
            if count < 0x0F {
                return Data([marker | UInt8(count)])
            }
            return Data([marker | 0x0F]) + encodeInt(Int64(count))
        }

        func encodeInt(_ v: Int64) -> Data {
            if v >= 0 && v <= 0xFF {
                return Data([0x10, UInt8(v)])
            } else if v >= 0 && v <= 0xFFFF {
                return Data([0x11, UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
            } else if v >= 0 && v <= 0xFFFF_FFFF {
                var be = UInt32(v).bigEndian
                return Data([0x12]) + withUnsafeBytes(of: &be) { Data($0) }
            } else {
                var be = UInt64(bitPattern: v).bigEndian
                return Data([0x13]) + withUnsafeBytes(of: &be) { Data($0) }
            }
        }

        func appendNode(_ node: Node) -> Int {
            let index = objects.count
            objects.append(Data()) // reserve slot in preorder
            let encoded: Data
            switch node {
            case .int(let v):
                encoded = encodeInt(v)
            case .string(let s):
                if s.allSatisfy(\.isASCII) {
                    let ascii = Data(s.utf8)
                    encoded = countAndSize(0x50, ascii.count) + ascii
                } else {
                    let utf16 = [UInt16](s.utf16)
                    var raw = Data(capacity: utf16.count * 2)
                    for u in utf16 {
                        raw.append(UInt8(u >> 8))
                        raw.append(UInt8(u & 0xFF))
                    }
                    encoded = countAndSize(0x60, utf16.count) + raw
                }
            case .data(let d):
                encoded = countAndSize(0x40, d.count) + d
            case .uid(let v):
                encoded = Data([0x80, v])
            case .array(let items):
                let refs = items.map { UInt8(appendNode($0)) }
                encoded = countAndSize(0xA0, items.count) + Data(refs)
            case .dict(let pairs):
                let keyRefs = pairs.map { UInt8(appendNode(.string($0.0))) }
                let valRefs = pairs.map { UInt8(appendNode($0.1)) }
                encoded = countAndSize(0xD0, pairs.count) + Data(keyRefs) + Data(valRefs)
            }
            objects[index] = encoded
            return index
        }

        _ = appendNode(root)
        var out = Data("bplist00".utf8)
        var offsets: [Int] = []
        for obj in objects {
            offsets.append(out.count)
            out.append(obj)
        }
        let offsetTableStart = out.count
        let offsetSize = offsets.last.map { $0 <= 0xFF ? 1 : $0 <= 0xFFFF ? 2 : 4 } ?? 1
        for off in offsets {
            for shift in stride(from: (offsetSize - 1) * 8, through: 0, by: -8) {
                out.append(UInt8((off >> shift) & 0xFF))
            }
        }
        var trailer = Data(repeating: 0, count: 6)
        trailer.append(UInt8(offsetSize))
        trailer.append(1) // objectRefSize (< 256 objects)
        var numObjectsBE = UInt64(objects.count).bigEndian
        var topObjectBE = UInt64(0).bigEndian
        var tableOffsetBE = UInt64(offsetTableStart).bigEndian
        trailer.append(withUnsafeBytes(of: &numObjectsBE) { Data($0) })
        trailer.append(withUnsafeBytes(of: &topObjectBE) { Data($0) })
        trailer.append(withUnsafeBytes(of: &tableOffsetBE) { Data($0) })
        out.append(trailer)
        return out
    }

    static func rtiInputTextPayload(sessionUUID: Data, text: String) -> Data {
        encode(.dict([
            ("$version", .int(100000)),
            ("$archiver", .string("RTIKeyedArchiver")),
            ("$top", .dict([("textOperations", .uid(1))])),
            ("$objects", .array([
                .string("$null"),
                .dict([
                    ("keyboardOutput", .uid(2)),
                    ("$class", .uid(7)),
                    ("targetSessionUUID", .uid(5)),
                ]),
                .dict([
                    ("insertionText", .uid(3)),
                    ("$class", .uid(4)),
                ]),
                .string(text),
                .dict([
                    ("$classname", .string("TIKeyboardOutput")),
                    ("$classes", .array([.string("TIKeyboardOutput"), .string("NSObject")])),
                ]),
                .dict([
                    ("NS.uuidbytes", .data(sessionUUID)),
                    ("$class", .uid(6)),
                ]),
                .dict([
                    ("$classname", .string("NSUUID")),
                    ("$classes", .array([.string("NSUUID"), .string("NSObject")])),
                ]),
                .dict([
                    ("$classname", .string("RTITextOperations")),
                    ("$classes", .array([.string("RTITextOperations"), .string("NSObject")])),
                ]),
            ])),
        ]))
    }

    static func rtiClearTextPayload(sessionUUID: Data) -> Data {
        encode(.dict([
            ("$version", .int(100000)),
            ("$archiver", .string("RTIKeyedArchiver")),
            ("$top", .dict([("textOperations", .uid(1))])),
            ("$objects", .array([
                .string("$null"),
                .dict([
                    ("$class", .uid(7)),
                    ("targetSessionUUID", .uid(5)),
                    ("keyboardOutput", .uid(2)),
                    ("textToAssert", .uid(4)),
                ]),
                .dict([("$class", .uid(3))]),
                .dict([
                    ("$classname", .string("TIKeyboardOutput")),
                    ("$classes", .array([.string("TIKeyboardOutput"), .string("NSObject")])),
                ]),
                .string(""),
                .dict([
                    ("NS.uuidbytes", .data(sessionUUID)),
                    ("$class", .uid(6)),
                ]),
                .dict([
                    ("$classname", .string("NSUUID")),
                    ("$classes", .array([.string("NSUUID"), .string("NSObject")])),
                ]),
                .dict([
                    ("$classname", .string("RTITextOperations")),
                    ("$classes", .array([.string("RTITextOperations"), .string("NSObject")])),
                ]),
            ])),
        ]))
    }

    /// Reads `sessionUUID` (`NS.uuidbytes`) from an `RTIKeyedArchiver` `bplist00` payload sent by `_tiStart`.
    static func readRTISessionUUID(_ archive: Data) -> Data? {
        let bytes = [UInt8](archive)
        guard bytes.count >= 40,
              String(bytes: bytes[0..<8], encoding: .ascii) == "bplist00" else {
            return nil
        }
        let trailer = bytes[(bytes.count - 32)...]
        let t = [UInt8](trailer)
        let offsetIntSize = Int(t[6])
        let objectRefSize = Int(t[7])
        guard (1...8).contains(offsetIntSize), (1...8).contains(objectRefSize) else { return nil }
        func readBE(_ slice: ArraySlice<UInt8>) -> Int {
            slice.reduce(0) { ($0 << 8) | Int($1) }
        }
        let numObjects = readBE(t[8..<16])
        let topObject = readBE(t[16..<24])
        let offsetTableOffset = readBE(t[24..<32])
        guard numObjects > 0, topObject < numObjects,
              offsetTableOffset >= 8,
              offsetTableOffset + numObjects * offsetIntSize <= bytes.count - 32 else {
            return nil
        }
        var offsets = [Int]()
        offsets.reserveCapacity(numObjects)
        for i in 0..<numObjects {
            let start = offsetTableOffset + i * offsetIntSize
            offsets.append(readBE(bytes[start..<(start + offsetIntSize)]))
        }

        enum PlistVal {
            case uid(Int)
            case string(String)
            case data(Data)
            case array([PlistVal])
            case dict([String: PlistVal])
            case other
        }

        func readLength(_ pos: inout Int, lowNibble: Int) -> Int? {
            if lowNibble != 0x0F { return lowNibble }
            guard pos < bytes.count, (bytes[pos] & 0xF0) == 0x10 else { return nil }
            let n = 1 << Int(bytes[pos] & 0x0F)
            pos += 1
            guard pos + n <= bytes.count else { return nil }
            let val = readBE(bytes[pos..<(pos + n)])
            pos += n
            return val
        }

        func parseObject(_ idx: Int, depth: Int = 0) -> PlistVal? {
            guard depth < 32, idx >= 0, idx < offsets.count else { return nil }
            var pos = offsets[idx]
            guard pos < offsetTableOffset else { return nil }
            let marker = bytes[pos]
            pos += 1
            let hi = marker & 0xF0
            let lo = Int(marker & 0x0F)
            switch hi {
            case 0x40:
                guard let len = readLength(&pos, lowNibble: lo), pos + len <= offsetTableOffset else { return nil }
                return .data(Data(bytes[pos..<(pos + len)]))
            case 0x50:
                guard let len = readLength(&pos, lowNibble: lo), pos + len <= offsetTableOffset,
                      let s = String(bytes: bytes[pos..<(pos + len)], encoding: .ascii) else { return nil }
                return .string(s)
            case 0x60:
                guard let count = readLength(&pos, lowNibble: lo), pos + count * 2 <= offsetTableOffset,
                      let s = String(bytes: bytes[pos..<(pos + count * 2)], encoding: .utf16BigEndian) else { return nil }
                return .string(s)
            case 0x80:
                let n = lo + 1
                guard pos + n <= offsetTableOffset else { return nil }
                return .uid(readBE(bytes[pos..<(pos + n)]))
            case 0xA0:
                guard let count = readLength(&pos, lowNibble: lo),
                      pos + count * objectRefSize <= offsetTableOffset else { return nil }
                var arr: [PlistVal] = []
                for i in 0..<count {
                    let ref = readBE(bytes[(pos + i * objectRefSize)..<(pos + (i + 1) * objectRefSize)])
                    arr.append(parseObject(ref, depth: depth + 1) ?? .other)
                }
                return .array(arr)
            case 0xD0:
                guard let count = readLength(&pos, lowNibble: lo),
                      pos + count * 2 * objectRefSize <= offsetTableOffset else { return nil }
                var out: [String: PlistVal] = [:]
                for i in 0..<count {
                    let kRef = readBE(bytes[(pos + i * objectRefSize)..<(pos + (i + 1) * objectRefSize)])
                    let vStart = pos + count * objectRefSize + i * objectRefSize
                    let vRef = readBE(bytes[vStart..<(vStart + objectRefSize)])
                    if case .string(let key)? = parseObject(kRef, depth: depth + 1),
                       let val = parseObject(vRef, depth: depth + 1) {
                        out[key] = val
                    }
                }
                return .dict(out)
            default:
                return .other
            }
        }

        guard case .dict(let root)? = parseObject(topObject),
              case .dict(let top)? = root["$top"],
              case .array(let objects)? = root["$objects"] else { return nil }

        func resolve(_ val: PlistVal?) -> PlistVal? {
            if case .uid(let idx)? = val, idx >= 0, idx < objects.count {
                return objects[idx]
            }
            return val
        }

        guard let sessionObj = resolve(top["sessionUUID"]) else { return nil }
        switch sessionObj {
        case .data(let raw):
            return raw
        case .dict(let d):
            if case .data(let raw)? = resolve(d["NS.uuidbytes"]) { return raw }
            return nil
        default:
            return nil
        }
    }
}
