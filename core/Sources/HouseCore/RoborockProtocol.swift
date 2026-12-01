import CommonCrypto
import CryptoKit
import Foundation

/// The pieces of Roborock's cloud protocol that are pure computation: the account API's
/// signatures, the MQTT credentials, and the "1.0" frames the robots speak, encrypted with
/// each robot's own key. Kept apart from `RoborockService` so each piece can be checked
/// against known values without an account.
enum RoborockProtocol {
    // MARK: - Hashes

    static func md5(_ data: Data) -> Data { Data(Insecure.MD5.hash(data: data)) }
    static func md5(_ text: String) -> Data { md5(Data(text.utf8)) }
    static func md5Hex(_ text: String) -> String { hex(md5(text)) }
    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func data(hex: String) -> Data? {
        var out = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    /// Random letters and digits: the sign key `ks` the login asks for.
    static func randomAlphanumeric(_ count: Int) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<count).map { _ in alphabet.randomElement()! })
    }

    static func randomBytes(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - Account API

    /// What the account API calls this installation: a random token made once and kept, so
    /// Roborock sees one phone signing in again rather than a new one every time.
    static func newDeviceIdentifier() -> String { base64URL(randomBytes(16)) }

    /// `header_clientid`: base64 of md5(email + device identifier).
    static func clientId(email: String, deviceIdentifier: String) -> String {
        md5(Data(email.utf8) + Data(deviceIdentifier.utf8)).base64EncodedString()
    }

    /// The Hawk `Authorization` header the IoT API (home data) takes, signed with `rriot.h`.
    static func hawk(id u: String, session s: String, key h: String, path: String,
                     params: [String: String] = [:], timestamp: Int, nonce: String) -> String {
        let paramsHash = params.isEmpty ? "" : md5Hex(params.keys.sorted().map { "\($0)=\(params[$0]!)" }.joined(separator: "&"))
        let prestr = [u, s, nonce, String(timestamp), md5Hex(path), paramsHash, ""].joined(separator: ":")
        let mac = Data(HMAC<SHA256>.authenticationCode(for: Data(prestr.utf8), using: SymmetricKey(data: Data(h.utf8))))
        return "Hawk id=\"\(u)\",s=\"\(s)\",ts=\"\(timestamp)\",nonce=\"\(nonce)\",mac=\"\(mac.base64EncodedString())\""
    }

    /// Six random bytes, as the Hawk nonce wants them (eight characters).
    static func hawkNonce() -> String { base64URL(randomBytes(6)) }

    // MARK: - MQTT

    /// The broker's user name and password, both derived from the account's `rriot` keys.
    static func mqttCredentials(u: String, s: String, k: String) -> (username: String, password: String) {
        let user = md5Hex(u + ":" + k), pass = md5Hex(s + ":" + k)
        return (String(user.dropFirst(2).prefix(8)), String(pass.suffix(16)))
    }

    /// The `security.endpoint` every request carries: six bytes of md5(rriot.k).
    static func endpoint(k: String) -> String {
        md5(k).subdata(in: 8..<14).base64EncodedString()
    }

    // MARK: - Frames

    static let salt = "TXdfu$jyZ#TZHsg4"

    /// The timestamp's hex digits, shuffled: part of every frame's key.
    static func encodeTimestamp(_ timestamp: UInt32) -> String {
        let hex = Array(String(format: "%08x", timestamp))
        return String([5, 6, 3, 7, 1, 2, 0, 4].map { hex[$0] })
    }

    /// The AES key of one frame: md5(shuffled timestamp + the robot's local key + salt).
    static func frameKey(localKey: String, timestamp: UInt32) -> Data {
        md5(encodeTimestamp(timestamp) + localKey + salt)
    }

    struct Frame: Equatable {
        var seq: UInt32
        var random: UInt32
        var timestamp: UInt32
        /// 101 a request, 102 a reply (or a pushed change), 300/301 map data.
        var proto: UInt16
        /// The decrypted payload.
        var payload: Data
    }

    enum FrameError: Error { case short, version, checksum, decrypt }

    /// "1.0" | seq | random | timestamp | protocol | length | AES-128-ECB payload | CRC32, big-endian.
    static func encode(_ frame: Frame, localKey: String) throws -> Data {
        let cipher = try aesECB(frame.payload, key: frameKey(localKey: localKey, timestamp: frame.timestamp), encrypt: true)
        var out = Data("1.0".utf8)
        out.appendBE(frame.seq)
        out.appendBE(frame.random)
        out.appendBE(frame.timestamp)
        out.appendBE(frame.proto)
        out.appendBE(UInt16(cipher.count))
        out.append(cipher)
        out.appendBE(crc32(out))
        return out
    }

    static func decode(_ data: Data, localKey: String) throws -> Frame {
        let bytes = [UInt8](data)
        guard bytes.count >= 23 else { throw FrameError.short }
        guard bytes[0...2] == [0x31, 0x2e, 0x30] else { throw FrameError.version }
        func be(_ at: Int, _ size: Int) -> UInt32 { bytes[at..<at + size].reduce(0) { $0 << 8 | UInt32($1) } }
        let length = Int(be(17, 2))
        guard bytes.count >= 19 + length + 4 else { throw FrameError.short }
        let body = Data(bytes[0..<19 + length])
        guard crc32(body) == be(19 + length, 4) else { throw FrameError.checksum }
        let timestamp = be(11, 4)
        let plain: Data
        do {
            plain = try aesECB(Data(bytes[19..<19 + length]), key: frameKey(localKey: localKey, timestamp: timestamp), encrypt: false)
        } catch { throw FrameError.decrypt }
        return Frame(seq: be(3, 4), random: be(7, 4), timestamp: timestamp, proto: UInt16(be(15, 2)), payload: plain)
    }

    /// AES-128-ECB with PKCS#7 padding, which CryptoKit does not offer.
    static func aesECB(_ input: Data, key: Data, encrypt: Bool) throws -> Data {
        var out = Data(count: input.count + kCCBlockSizeAES128)
        let capacity = out.count
        var moved = 0
        let status = out.withUnsafeMutableBytes { outBytes in
            input.withUnsafeBytes { inBytes in
                key.withUnsafeBytes { keyBytes in
                    CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count, nil,
                            inBytes.baseAddress, input.count, outBytes.baseAddress, capacity, &moved)
                }
            }
        }
        guard status == kCCSuccess else { throw FrameError.decrypt }
        return out.prefix(moved)
    }

    /// zlib's CRC-32 (IEEE), which the frames end with.
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }

    /// The plaintext of an RPC request: the method call as a JSON string under dps 101.
    static func requestPayload(id: Int, method: String, params: Any, timestamp: UInt32,
                               security: (endpoint: String, nonce: String)?) -> Data {
        var inner: [String: Any] = ["id": id, "method": method, "params": params]
        if let security { inner["security"] = ["endpoint": security.endpoint, "nonce": security.nonce] }
        let innerText = (try? JSONSerialization.data(withJSONObject: inner, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let outer: [String: Any] = ["dps": ["101": innerText], "t": Int(timestamp)]
        return (try? JSONSerialization.data(withJSONObject: outer, options: [.sortedKeys])) ?? Data()
    }
}

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}

// MARK: - The robot's words in the panel's terms

/// How a V1 Roborock vacuum's `get_status` reads in the panel's vocabulary (`VacuumVocabulary`).
enum RoborockStatus {
    /// The panel's status for a state code; nil for "offline" (101).
    static func panelStatus(state: Int, battery: Int) -> String? {
        switch state {
        case 4, 5, 7, 11, 16, 17, 18, 29, 6301...6310: return "cleaning"
        case 6, 15, 26: return "returning"
        case 8: return battery < 100 ? "charging" : "docked"
        case 14, 22, 23, 100: return "docked"
        case 10: return "paused"
        case 9, 12: return "error"
        case 101: return nil
        default: return "idle" // 1, 2, 3, 13, 103 (locked) and codes newer than this table
        }
    }

    /// Newer models take a mode code (101…104); older ones a percentage.
    static func isPercentFan(_ value: Int) -> Bool { !(101...110).contains(value) }

    static func fan(_ value: Int) -> String? {
        switch value {
        case 101: return "quiet"
        case 102: return "balanced"
        case 103: return "turbo"
        case 104, 108: return "max"
        case 105, 106, 109, 110: return nil // off (mop only), custom, smart
        case ...40: return "quiet"
        case ...65: return "balanced"
        case ...80: return "turbo"
        default: return "max"
        }
    }

    static func fanValue(_ name: String, percent: Bool) -> Int? {
        let codes: [String: Int] = percent
            ? ["quiet": 38, "balanced": 60, "turbo": 75, "max": 100]
            : ["quiet": 101, "balanced": 102, "turbo": 103, "max": 104]
        return codes[name]
    }

    static func mop(_ value: Int) -> String? {
        switch value {
        case 200: return "off"
        case 201: return "low"
        case 202, 207: return "medium"
        case 203: return "high"
        default: return nil
        }
    }

    static func mopValue(_ name: String) -> Int? { ["off": 200, "low": 201, "medium": 202, "high": 203][name] }

    static func errorText(_ code: Int) -> String {
        let table: [Int: String] = [
            1: "Lidar blocked", 2: "Bumper stuck", 3: "Wheels suspended", 4: "Cliff sensor dirty",
            5: "Main brush jammed", 6: "Side brush jammed", 7: "Wheels jammed", 8: "Robot trapped",
            9: "No dustbin", 10: "Filter blocked", 11: "Magnetic strip detected", 12: "Low battery",
            13: "Charging error", 14: "Battery error", 15: "Wall sensor dirty", 16: "Robot tilted",
            17: "Side brush error", 18: "Fan error", 19: "Dock has no power", 20: "Optical sensor dirty",
            21: "Bumper error", 22: "Cannot find the dock", 23: "Could not return to the dock",
            24: "In a no-go zone", 25: "Camera error", 26: "Wall sensor error", 27: "Mop lift jammed",
            28: "On carpet", 29: "Filter blocked", 30: "Invisible wall", 31: "Cannot cross carpet",
            32: "Internal error", 38: "Water tank problem", 39: "Water tank problem",
            40: "Water tank problem", 41: "Clean water tank empty",
        ]
        return table[code] ?? "Error \(code)"
    }

    /// The panel's state from one `get_status` answer, and whether the robot is online.
    static func reading(_ status: [String: Any]) -> (state: [String: Any], online: Bool) {
        func int(_ key: String) -> Int? { status.double(key).map { Int($0) } }
        let code = int("state") ?? 0
        let battery = int("battery") ?? 0
        var state: [String: Any] = ["battery": battery]
        let errorCode = int("error_code") ?? 0
        let panel = panelStatus(state: code, battery: battery)
        if let panel { state["status"] = panel }
        if panel == "error" { state["error"] = errorText(errorCode) }
        if let fan = int("fan_power").flatMap(Self.fan) { state["fan"] = fan }
        if let mop = int("water_box_mode").flatMap(Self.mop) { state["mop"] = mop }
        if let area = status.double("clean_area") { state["area"] = (area / 1e5).rounded() / 10 }
        if let seconds = status.double("clean_time") { state["time"] = Int((seconds / 60).rounded()) }
        return (state, code != 101)
    }

    /// What the vacuum can do, given its status (a mop only when it reports a water level).
    static func features(_ status: [String: Any], rooms: [[String: String]]) -> [String: Any] {
        ["fans": VacuumVocabulary.fans,
         "mops": status["water_box_mode"] == nil ? [] : VacuumVocabulary.mops,
         "locate": true, "stop": true, "rooms": rooms]
    }
}
