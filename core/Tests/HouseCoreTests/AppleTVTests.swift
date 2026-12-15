import XCTest
import CryptoKit
@testable import HouseCore

@MainActor
final class AppleTVTests: XCTestCase {
    // MARK: - BigUInt & HAP SRP-6a

    func testBigUIntArithmeticAndModPow() throws {
        let a = try XCTUnwrap(BigUInt(hex: "123456789ABCDEF0112233445566778899AABBCCDDEEFF00"))
        let b = try XCTUnwrap(BigUInt(hex: "0FEDCBA98765432100FFEEDDCCBBAA998877665544332211"))
        let sum = a + b
        XCTAssertEqual(sum - b, a)
        XCTAssertEqual(sum - a, b)

        // Multi-limb Knuth D division check including remainder & zero-padding.
        let prod = a * b
        let (q, r) = prod.divMod(b)
        XCTAssertEqual(q, a)
        XCTAssertTrue(r.isZero)

        let remVal = BigUInt(12345)
        let (q2, r2) = (prod + remVal).divMod(b)
        XCTAssertEqual(q2, a)
        XCTAssertEqual(r2, remVal)

        // Trigger Knuth D qhat add-back with a known edge divisor pattern.
        let num = try XCTUnwrap(BigUInt(hex: "7FFFFFFF800000000000000000000000"))
        let div = try XCTUnwrap(BigUInt(hex: "800000000000000000000001"))
        let (q3, r3) = num.divMod(div)
        XCTAssertEqual((q3 * div) + r3, num)
        XCTAssertTrue(r3 < div)

        XCTAssertEqual(BigUInt.zero.bytes, Data([0]))
        XCTAssertEqual(BigUInt(0x12).paddedBytes(4), Data([0, 0, 0, 0x12]))

        // Small modPow check: 5^117 mod 19 = 1
        XCTAssertEqual(BigUInt(5).modPow(BigUInt(117), mod: BigUInt(19)), BigUInt(1))
    }

    func testHAPSRPGoldenVector() throws {
        // Exact vector computed independently against srptools (RFC 5054 3072-bit, SHA-512, g = 5).
        let salt = Data(hex: "0102030405060708090a0b0c0d0e0f10")!
        let a = BigUInt(data: Data(repeating: 0x11, count: 32))
        let res = try HAPSRP.process(
            pin: "0427",
            salt: salt,
            serverPublic: try serverPublicForTest(pin: "0427", salt: salt, bBytes: Data(repeating: 0x22, count: 32)),
            clientPrivate: a
        )
        XCTAssertEqual(
            res.K,
            Data(hex: "dc0c9abb12eeb25ab424fb001af4461d9967c30e6ae5fc8e13f682448ad79740e82f80e34c8e53b784fd93760d072d99d59ad32a0fe4dccf957a70a894d6fb64")!
        )
        XCTAssertEqual(
            res.M1,
            Data(hex: "225eb573147b1286fa3241c2ded6e92304ee57601d5aa978f03ae223381bffc990f07ab7fb4347d78cc5340942ba964c68ecf7ba46dd62ce2290de2db9f941bd")!
        )
        XCTAssertEqual(
            res.M2,
            Data(hex: "2fa697785312df678132e24813eb3582efe761fd9afa772bb9b6a1f2aab32e78f8a4b5d47898b7af3f30f74be4d8dbcc5ff6dcc426cd0210d8e69d3827703df0")!
        )
    }

    func testHAPPairSetupAndPairVerifyRoundTrip() throws {
        let pin = "4829"
        let salt = HAPSRP.randomBytes(16)
        let bBytes = HAPSRP.randomBytes(32)
        let bInt = BigUInt(data: bBytes)
        let serverPub = try serverPublicForTest(pin: pin, salt: salt, bBytes: bBytes)

        // Pair-Setup M1..M6
        let aInt = BigUInt(data: HAPSRP.randomBytes(32))
        let srp = try HAPSRP.process(pin: pin, salt: salt, serverPublic: serverPub, clientPrivate: aInt)

        // Server verifies M1 and produces M2
        let x = BigUInt(data: HAPSRP.sha512(salt, HAPSRP.sha512(Data("Pair-Setup:\(pin)".utf8))))
        let v = HAPSRP.generator.modPow(x, mod: HAPSRP.prime)
        let u = BigUInt(data: HAPSRP.sha512(BigUInt(data: srp.A).paddedBytes(384), BigUInt(data: serverPub).paddedBytes(384)))
        let serverS = (BigUInt(data: srp.A) * v.modPow(u, mod: HAPSRP.prime)).mod(HAPSRP.prime).modPow(bInt, mod: HAPSRP.prime)
        let serverK = HAPSRP.sha512(serverS.bytes)
        XCTAssertEqual(serverK, srp.K)

        let clientSigning = Curve25519.Signing.PrivateKey()
        let clientId = Data("CLIENT-123".utf8)
        let (m5Encrypted, encryptKey) = try HAPSRP.step3(
            pairingId: clientId,
            signingKey: clientSigning,
            sessionKeyK: srp.K,
            name: "House Control"
        )

        // Server decrypts M5 and verifies client signature
        let serverPS = HAPChaChaCipher(outputKey: encryptKey, inputKey: encryptKey)
        let m5Plain = try serverPS.decrypt(m5Encrypted, nonce: Data("PS-Msg05".utf8))
        let m5TLV = HAPTLV8.decode(m5Plain)
        XCTAssertEqual(m5TLV[HAPTLV8.identifier], clientId)
        XCTAssertEqual(m5TLV[HAPTLV8.publicKey], clientSigning.publicKey.rawRepresentation)
        let nameDict = try OPACK.unpack(try XCTUnwrap(m5TLV[HAPTLV8.name]))
        XCTAssertEqual(nameDict["name"]?.stringValue, "House Control")

        // Server builds M6
        let atvSigning = Curve25519.Signing.PrivateKey()
        let atvId = Data("AA:BB:CC:DD:EE:FF".utf8)
        let atvX = HAPSRP.hkdf(salt: "Pair-Setup-Accessory-Sign-Salt", info: "Pair-Setup-Accessory-Sign-Info", sharedSecret: serverK)
        let atvSig = try atvSigning.signature(for: atvX + atvId + atvSigning.publicKey.rawRepresentation)
        let m6Plain = HAPTLV8.encode([
            (HAPTLV8.identifier, atvId),
            (HAPTLV8.publicKey, atvSigning.publicKey.rawRepresentation),
            (HAPTLV8.signature, atvSig),
        ])
        let m6Encrypted = try serverPS.encrypt(m6Plain, nonce: Data("PS-Msg06".utf8))

        let creds = try HAPSRP.step4(encrypted: m6Encrypted, encryptKey: encryptKey, signingKey: clientSigning, pairingId: clientId)
        XCTAssertEqual(creds.atvId, atvId)
        XCTAssertEqual(creds.ltpk, atvSigning.publicKey.rawRepresentation)

        // Pair-Verify M1..M4
        let ephClient = Curve25519.KeyAgreement.PrivateKey()
        let ephServer = Curve25519.KeyAgreement.PrivateKey()
        let serverShared = try ephServer.sharedSecretFromKeyAgreement(with: ephClient.publicKey).withUnsafeBytes { Data($0) }
        let pvKey = HAPSRP.hkdf(salt: "Pair-Verify-Encrypt-Salt", info: "Pair-Verify-Encrypt-Info", sharedSecret: serverShared)
        let pvCipher = HAPChaChaCipher(outputKey: pvKey, inputKey: pvKey)
        let pvServerSig = try atvSigning.signature(for: ephServer.publicKey.rawRepresentation + atvId + ephClient.publicKey.rawRepresentation)
        let m2Enc = try pvCipher.encrypt(
            HAPTLV8.encode([(HAPTLV8.identifier, atvId), (HAPTLV8.signature, pvServerSig)]),
            nonce: Data("PV-Msg02".utf8)
        )

        let (m3Enc, clientShared) = try HAPSRP.verify1(
            credentials: creds,
            ephemeralPrivate: ephClient,
            serverPublic: ephServer.publicKey.rawRepresentation,
            encrypted: m2Enc
        )
        XCTAssertEqual(clientShared, serverShared)
        let m3Dec = HAPTLV8.decode(try pvCipher.decrypt(m3Enc, nonce: Data("PV-Msg03".utf8)))
        XCTAssertEqual(m3Dec[HAPTLV8.identifier], clientId)
        XCTAssertTrue(clientSigning.publicKey.isValidSignature(
            try XCTUnwrap(m3Dec[HAPTLV8.signature]),
            for: ephClient.publicKey.rawRepresentation + clientId + ephServer.publicKey.rawRepresentation
        ))
    }

    private func serverPublicForTest(pin: String, salt: Data, bBytes: Data) throws -> Data {
        let k = BigUInt(data: HAPSRP.sha512(HAPSRP.prime.bytes, HAPSRP.generator.paddedBytes(384)))
        let x = BigUInt(data: HAPSRP.sha512(salt, HAPSRP.sha512(Data("Pair-Setup:\(pin)".utf8))))
        let v = HAPSRP.generator.modPow(x, mod: HAPSRP.prime)
        let b = BigUInt(data: bBytes)
        let B = ((k * v) + HAPSRP.generator.modPow(b, mod: HAPSRP.prime)).mod(HAPSRP.prime)
        return B.bytes
    }

    // MARK: - TLV8, HAPSession, ChaCha20 nonces

    func testHAPTLV8Fragmentation() {
        let large = Data((0..<600).map { UInt8($0 & 0xFF) })
        let encoded = HAPTLV8.encode([
            (HAPTLV8.seqNo, Data([3])),
            (HAPTLV8.publicKey, large),
            (HAPTLV8.proof, Data([0xAA, 0xBB])),
        ])
        // 600 bytes = 255 + 255 + 90 -> 3 chunks of tag 0x03
        XCTAssertGreaterThan(encoded.count, 608)
        let decoded = HAPTLV8.decode(encoded)
        XCTAssertEqual(decoded[HAPTLV8.seqNo], Data([3]))
        XCTAssertEqual(decoded[HAPTLV8.publicKey], large)
        XCTAssertEqual(decoded[HAPTLV8.proof], Data([0xAA, 0xBB]))
        XCTAssertEqual(HAPTLV8.errorMessage(HAPTLV8.errAuthentication), "That is not the code on the TV")
        XCTAssertTrue(HAPTLV8.errorMessage(HAPTLV8.errUnavailable).contains("Anyone on the Same Network"))
    }

    func testHAPSessionAndChaChaNonces() throws {
        let keyOut = HAPSRP.randomBytes(32)
        let keyIn = HAPSRP.randomBytes(32)
        let clientSession = HAPSession()
        let serverSession = HAPSession()
        clientSession.enable(outputKey: keyOut, inputKey: keyIn)
        serverSession.enable(outputKey: keyIn, inputKey: keyOut)

        // Payload spanning > 2 HAP 1024-byte frames, fed in irregular chunks.
        let payload = Data((0..<2500).map { UInt8(($0 * 7) & 0xFF) })
        let encrypted = try clientSession.encrypt(payload)
        var decrypted = Data()
        var i = 0
        while i < encrypted.count {
            let end = min(i + 13, encrypted.count)
            decrypted.append(try serverSession.decrypt(encrypted[i..<end]))
            i = end
        }
        XCTAssertEqual(decrypted, payload)

        // Companion 12-byte counter nonce: counter in low 8 bytes LE + 4 zero bytes.
        let cOut = HAPChaChaCipher(outputKey: keyOut, inputKey: keyIn, nonceLength: 12)
        let cIn = HAPChaChaCipher(outputKey: keyIn, inputKey: keyOut, nonceLength: 12)
        let aad = Data([0x08, 0x00, 0x00, 0x20])
        let msg = Data("companion opack".utf8)
        let sealed = try cOut.encrypt(msg, aad: aad)
        XCTAssertEqual(try cIn.decrypt(sealed, aad: aad), msg)
    }

    // MARK: - OPACK (matching pyatv test_opack.py vectors)

    func testOPACKMatchesPyatvVectors() throws {
        XCTAssertEqual(OPACK.pack(.bool(true)), Data([0x01]))
        XCTAssertEqual(OPACK.pack(.bool(false)), Data([0x02]))
        XCTAssertEqual(OPACK.pack(.null), Data([0x04]))
        let uuid = try XCTUnwrap(UUID(uuidString: "12345678-1234-5678-1234-567812345678"))
        XCTAssertEqual(OPACK.pack(.uuid(uuid)), Data(hex: "0512345678123456781234567812345678"))

        XCTAssertEqual(OPACK.pack(.int(0)), Data([0x08]))
        XCTAssertEqual(OPACK.pack(.int(0x0F)), Data([0x17]))
        XCTAssertEqual(OPACK.pack(.int(0x27)), Data([0x2F]))
        XCTAssertEqual(OPACK.pack(.int(0x28)), Data([0x30, 0x28]))
        XCTAssertEqual(OPACK.pack(.int(0x1FF)), Data([0x31, 0xFF, 0x01]))
        XCTAssertEqual(OPACK.pack(.int(0x01FF_FFFF)), Data([0x32, 0xFF, 0xFF, 0xFF, 0x01]))
        XCTAssertEqual(OPACK.pack(.int(0x01FF_FFFF_FFFF_FFFF)), Data([0x33, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]))
        XCTAssertEqual(OPACK.pack(.double(1.0)), Data(hex: "36000000000000f03f"))

        XCTAssertEqual(OPACK.pack(.string("a")), Data([0x41, 0x61]))
        XCTAssertEqual(OPACK.pack(.string("abc")), Data([0x43, 0x61, 0x62, 0x63]))
        XCTAssertEqual(OPACK.pack(.string(String(repeating: "a", count: 33))), Data([0x61, 0x21]) + Data(repeating: 0x61, count: 33))
        XCTAssertEqual(OPACK.pack(.string(String(repeating: "a", count: 256))), Data([0x62, 0x00, 0x01]) + Data(repeating: 0x61, count: 256))

        XCTAssertEqual(OPACK.pack(.data(Data([0xAC]))), Data([0x71, 0xAC]))
        XCTAssertEqual(OPACK.pack(.data(Data(repeating: 0x61, count: 33))), Data([0x91, 0x21]) + Data(repeating: 0x61, count: 33))

        XCTAssertEqual(OPACK.pack(.array([])), Data([0xD0]))
        XCTAssertEqual(OPACK.pack(.array([.int(1), .string("test"), .bool(false)])), Data(hex: "d309447465737402"))
        XCTAssertEqual(OPACK.pack(.array(Array(repeating: .string("a"), count: 15))),
                       Data([0xDF, 0x41, 0x61]) + Data(repeating: 0xA0, count: 14) + Data([0x03]))

        XCTAssertEqual(OPACK.pack(.dict([] as [(OPACKValue, OPACKValue)])), Data([0xE0]))
        XCTAssertEqual(OPACK.pack(.dict([(.string("a"), .int(12)), (.bool(false), .null)])), Data(hex: "e24161140204"))

        // Back-reference pointer reuse
        XCTAssertEqual(OPACK.pack(.array([.string("foo"), .string("bar"), .string("foo"), .string("bar")])),
                       Data(hex: "d443666f6f43626172a0a1"))
        let nested = OPACKValue.dict([
            ("a", .string("b")),
            ("c", .dict([("d", .string("a"))])),
            ("d", .bool(true)),
        ])
        let packedNested = OPACK.pack(nested)
        XCTAssertEqual(packedNested, Data(hex: "e3416141624163e14164a0a301"))
        XCTAssertEqual(try OPACK.unpack(packedNested), nested)

        // Companion-like command round-trip
        let cmd = OPACKValue.dict([
            ("_i", .string("_launchApp")),
            ("_t", .int(2)),
            ("_c", .dict([("_bundleID", .string("com.netflix.Netflix"))])),
            ("_x", .int(42)),
        ])
        XCTAssertEqual(try OPACK.unpack(OPACK.pack(cmd)), cmd)
    }

    // MARK: - BinaryPlist & RTI

    func testBinaryPlistRTIPayloads() throws {
        let uuid = Data((0..<16).map { UInt8($0 + 1) })
        let inputData = BinaryPlistWriter.rtiInputTextPayload(sessionUUID: uuid, text: "Pel·lícula 🎬")
        let clearData = BinaryPlistWriter.rtiClearTextPayload(sessionUUID: uuid)

        let inputObj = try PropertyListSerialization.propertyList(from: inputData, format: nil) as? [String: Any]
        XCTAssertEqual(inputObj?["$archiver"] as? String, "RTIKeyedArchiver")
        let objs = try XCTUnwrap(inputObj?["$objects"] as? [Any])
        XCTAssertEqual(objs[3] as? String, "Pel·lícula 🎬")
        XCTAssertEqual((objs[5] as? [String: Any])?["NS.uuidbytes"] as? Data, uuid)

        let clearObj = try PropertyListSerialization.propertyList(from: clearData, format: nil) as? [String: Any]
        let clearObjs = try XCTUnwrap(clearObj?["$objects"] as? [Any])
        XCTAssertEqual(clearObjs[4] as? String, "")

        // Simulate `_tiStart` archive returned by Apple TV and extract sessionUUID.
        let tiStartArchive = BinaryPlistWriter.encode(.dict([
            ("$version", .int(100000)),
            ("$archiver", .string("NSKeyedArchiver")),
            ("$top", .dict([("sessionUUID", .uid(1))])),
            ("$objects", .array([
                .string("$null"),
                .dict([("NS.uuidbytes", .data(uuid)), ("$class", .uid(2))]),
                .dict([("$classname", .string("NSUUID"))]),
            ])),
        ]))
        XCTAssertEqual(BinaryPlistWriter.readRTISessionUUID(tiStartArchive), uuid)
    }

    // MARK: - AirPlay HTTP, DataStream & MRP

    func testAirPlayHTTPAndDataStreamFraming() throws {
        let req = AirPlayHTTP.formatRequest(
            method: "SETUP",
            uri: "rtsp://192.168.1.10/123",
            protocolVersion: "RTSP/1.0",
            headers: [("CSeq", "1")],
            body: Data([1, 2, 3])
        )
        let reqStr = String(decoding: req, as: UTF8.self)
        XCTAssertTrue(reqStr.hasPrefix("SETUP rtsp://192.168.1.10/123 RTSP/1.0\r\n"))
        XCTAssertTrue(reqStr.contains("Content-Length: 3\r\n"))

        var buf = Data("RTSP/1.0 200 OK\r\nCSeq: 1\r\nContent-Length: 4\r\n\r\nab".utf8)
        XCTAssertNil(AirPlayHTTP.parseResponse(&buf))
        buf.append(Data("cd".utf8))
        let parsed = try XCTUnwrap(AirPlayHTTP.parseResponse(&buf))
        XCTAssertEqual(parsed.status, 200)
        XCTAssertEqual(parsed.headers["cseq"], "1")
        XCTAssertEqual(parsed.body, Data("abcd".utf8))
        XCTAssertTrue(buf.isEmpty)

        // DataStream 32-byte BE header framing
        let frame = AirPlayDataStreamChannel.encodeFrame(type: "sync", command: "comm", seqno: 0x123456789, payload: Data([0xAA, 0xBB]))
        XCTAssertEqual(frame.count, 34)
        var frameBuf = Data(frame.prefix(20))
        XCTAssertNil(AirPlayDataStreamChannel.decodeFrame(&frameBuf))
        frameBuf.append(frame.dropFirst(20))
        let decodedFrame = try XCTUnwrap(AirPlayDataStreamChannel.decodeFrame(&frameBuf))
        XCTAssertEqual(decodedFrame.type, "sync")
        XCTAssertEqual(decodedFrame.command, "comm")
        XCTAssertEqual(decodedFrame.seqno, 0x123456789)
        XCTAssertEqual(decodedFrame.payload, Data([0xAA, 0xBB]))

        // MRP varint framing + unframed 0x08 message
        let msgA = MRPCodec.wakeDevice()
        let msgB = MRPCodec.setConnectionStateConnected()
        let encodedList = AirPlayDataStreamChannel.encodeMRPData([msgA, msgB])
        XCTAssertEqual(AirPlayDataStreamChannel.decodeMRPData(encodedList), [msgA, msgB])
        XCTAssertEqual(AirPlayDataStreamChannel.decodeMRPData(msgA), [msgA])
    }

    func testMRPCodecAndStateTracking() throws {
        // Exact 60-byte HID event buffer for `left` (page 1, usage 0x8B, down = true).
        let hid = MRPCodec.hidEventData(usagePage: 1, usage: 0x8B, down: true)
        XCTAssertEqual(hid.count, 60)
        XCTAssertEqual(
            hid,
            Data(hex: "438922cf0802000000000000000000000100000000000000020000002000000003000000010000000000000001008b00010000000000000001000000")!
        )

        var state = MRPState()

        // Device info (power off -> on)
        let devOff = MRPCodec.envelope(type: MRPCodec.msgDeviceInfo, extField: MRPCodec.extDeviceInfo) {
            $0.string(2, "Living Room").string(19, "UID-1").string(39, "AppleTV14,1").int(22, 0)
        }
        XCTAssertTrue(state.apply(try XCTUnwrap(MRPWire.parse(devOff))))
        XCTAssertEqual(state.isOn, false)
        XCTAssertEqual(state.deviceUID, "UID-1")

        let devOn = MRPCodec.envelope(type: MRPCodec.msgDeviceInfoUpdate, extField: MRPCodec.extDeviceInfo) {
            $0.int(22, 1)
        }
        XCTAssertTrue(state.apply(try XCTUnwrap(MRPWire.parse(devOn))))
        XCTAssertEqual(state.isOn, true)

        // Volume capabilities & volume did change
        let volCap = MRPCodec.envelope(type: MRPCodec.msgVolumeControlAvailability, extField: MRPCodec.extVolumeControlAvailability) {
            $0.bool(1, true).int(2, 3)
        }
        XCTAssertTrue(state.apply(try XCTUnwrap(MRPWire.parse(volCap))))
        XCTAssertTrue(state.volumeAbsolute)
        XCTAssertTrue(state.volumeRelative)

        let volVal = MRPCodec.envelope(type: MRPCodec.msgVolumeDidChange, extField: MRPCodec.extVolumeDidChange) {
            $0.float(1, 0.42).string(3, "UID-1")
        }
        XCTAssertTrue(state.apply(try XCTUnwrap(MRPWire.parse(volVal))))
        XCTAssertEqual(state.volume, 42)

        // Set now playing client + SetStateMessage with PlaybackQueue & SupportedCommands
        let setClient = MRPCodec.envelope(type: MRPCodec.msgSetNowPlayingClient, extField: MRPCodec.extSetNowPlayingClient) {
            $0.message(1) { $0.string(2, "com.netflix.Netflix").string(7, "Netflix") }
        }
        XCTAssertTrue(state.apply(try XCTUnwrap(MRPWire.parse(setClient))))
        XCTAssertEqual(state.appId, "com.netflix.Netflix")
        XCTAssertEqual(state.appName, "Netflix")

        let setState = MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
            s.int(6, 1) // Playing
            s.message(2) { cmds in
                cmds.message(1) { $0.int(1, MRPCodec.cmdTogglePlayPause).bool(2, true) }
            }
            s.message(3) { q in
                q.int(1, 0)
                q.message(2) { item in
                    item.string(1, "item-1").message(2) { meta in
                        meta.string(1, "Pilot").string(63, "Severance")
                    }
                }
            }
            s.message(9) { path in
                path.message(2) { $0.string(2, "com.netflix.Netflix") }
                path.message(3) { $0.string(1, "MediaRemote-DefaultPlayer") }
            }
        }
        XCTAssertTrue(state.apply(try XCTUnwrap(MRPWire.parse(setState))))
        XCTAssertEqual(state.playing, "playing")
        XCTAssertEqual(state.title, "Severance · Pilot")
        XCTAssertTrue(state.supportsTogglePlayPause)

        // UpdateContentItemMessage changes episode title
        let updateItem = MRPCodec.envelope(type: MRPCodec.msgUpdateContentItem, extField: MRPCodec.extUpdateContentItem) { u in
            u.message(1) { item in
                item.string(1, "item-1").message(2) { $0.string(1, "Half Loop") }
            }
            u.message(2) { path in
                path.message(2) { $0.string(2, "com.netflix.Netflix") }
                path.message(3) { $0.string(1, "MediaRemote-DefaultPlayer") }
            }
        }
        XCTAssertTrue(state.apply(try XCTUnwrap(MRPWire.parse(updateItem))))
        XCTAssertEqual(state.title, "Severance · Half Loop")
    }

    func testMRPStateTvOS27NowPlayingPlayerAndSetStateFallback() throws {
        // 1. SetNowPlayingPlayer without SetNowPlayingClient (tvOS 27.2+) sets appId, appName & player.
        var state = MRPState()
        let player1 = MRPCodec.envelope(type: MRPCodec.msgSetNowPlayingPlayer, extField: MRPCodec.extSetNowPlayingPlayer) {
            $0.message(1) { path in
                path.message(2) { $0.string(2, "com.google.ios.youtube").string(7, "YouTube") }
                path.message(3) { $0.string(1, "YouTubePlayer") }
            }
        }
        XCTAssertTrue(state.apply(try XCTUnwrap(MRPWire.parse(player1))))
        XCTAssertEqual(state.appId, "com.google.ios.youtube")
        XCTAssertEqual(state.appName, "YouTube")
        XCTAssertEqual(state.clientDisplayName, "YouTube")
        let genAfterPlayer1 = state.clientGeneration
        XCTAssertGreaterThan(genAfterPlayer1, 0)

        let state1 = MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
            s.int(6, 1) // Playing
            s.message(2) { cmds in
                cmds.message(1) { $0.int(1, MRPCodec.cmdTogglePlayPause).bool(2, true) }
            }
            s.message(3) { q in
                q.int(1, 0)
                q.message(2) { item in
                    item.string(1, "yt-1").message(2) { $0.string(1, "Live Concert") }
                }
            }
            s.message(9) { path in
                path.message(2) { $0.string(2, "com.google.ios.youtube") }
                path.message(3) { $0.string(1, "YouTubePlayer") }
            }
        }
        XCTAssertTrue(state.apply(try XCTUnwrap(MRPWire.parse(state1))))
        XCTAssertEqual(state.playing, "playing")
        XCTAssertEqual(state.title, "Live Concert")
        XCTAssertTrue(state.supportsTogglePlayPause)

        // 2. Switching apps via another SetNowPlayingPlayer updates active app; empty bundleId is ignored.
        let emptyPlayer = MRPCodec.envelope(type: MRPCodec.msgSetNowPlayingPlayer, extField: MRPCodec.extSetNowPlayingPlayer) {
            $0.message(1) { path in
                path.message(2) { $0.string(2, "") }
                path.message(3) { $0.string(1, "Unknown") }
            }
        }
        XCTAssertFalse(state.apply(try XCTUnwrap(MRPWire.parse(emptyPlayer))))
        XCTAssertEqual(state.appId, "com.google.ios.youtube")

        let player2 = MRPCodec.envelope(type: MRPCodec.msgSetNowPlayingPlayer, extField: MRPCodec.extSetNowPlayingPlayer) {
            $0.message(1) { path in
                path.message(2) { $0.string(2, "com.firecore.infuse") }
                path.message(3) { $0.string(1, "MediaRemote-DefaultPlayer") }
            }
        }
        XCTAssertTrue(state.apply(try XCTUnwrap(MRPWire.parse(player2))))
        XCTAssertEqual(state.appId, "com.firecore.infuse")
        XCTAssertEqual(state.appName, "Infuse")
        XCTAssertGreaterThan(state.clientGeneration, genAfterPlayer1)

        // 3. Connecting mid-playback with SetState only:
        var midState = MRPState()
        let idleEmpty = MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
            s.int(6, 3) // Stopped, empty queue
            s.message(9) { path in
                path.message(2) { $0.string(2, "com.apple.TVMusic") }
                path.message(3) { $0.string(1, "Default") }
            }
        }
        XCTAssertFalse(midState.apply(try XCTUnwrap(MRPWire.parse(idleEmpty))))
        XCTAssertNil(midState.appId)

        // Playing SetState using displayID (field 4) and displayName (field 5) fallback.
        let playingFallback = MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
            s.int(6, 1) // Playing
            s.string(4, "com.disney.disneyplus")
            s.string(5, "Disney+")
            s.message(3) { q in
                q.int(1, 0)
                q.message(2) { item in
                    item.string(1, "d-1").message(2) { $0.string(1, "Andor") }
                }
            }
            s.message(9) { path in
                path.message(3) { $0.string(1, "DisneyPlayer") }
            }
        }
        XCTAssertTrue(midState.apply(try XCTUnwrap(MRPWire.parse(playingFallback))))
        XCTAssertEqual(midState.appId, "com.disney.disneyplus")
        XCTAssertEqual(midState.appName, "Disney+")
        XCTAssertEqual(midState.clientDisplayName, "Disney+")
        XCTAssertEqual(midState.playing, "playing")
        XCTAssertEqual(midState.title, "Andor")

        // When current client pauses, another client reporting Playing takes over; if still Playing, it does not.
        let stillPlayingNew = MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
            s.int(6, 1)
            s.message(9) { path in
                path.message(2) { $0.string(2, "com.plexapp.plex") }
                path.message(3) { $0.string(1, "PlexPlayer") }
            }
        }
        XCTAssertFalse(midState.apply(try XCTUnwrap(MRPWire.parse(stillPlayingNew))))
        XCTAssertEqual(midState.appId, "com.disney.disneyplus")

        let pausedDisney = MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
            s.int(6, 2) // Paused
            s.message(9) { path in
                path.message(2) { $0.string(2, "com.disney.disneyplus") }
                path.message(3) { $0.string(1, "DisneyPlayer") }
            }
        }
        XCTAssertTrue(midState.apply(try XCTUnwrap(MRPWire.parse(pausedDisney))))
        XCTAssertEqual(midState.playing, "paused")

        let plexPlaying = MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
            s.int(6, 1)
            s.message(9) { path in
                path.message(2) { $0.string(2, "com.plexapp.plex") }
                path.message(3) { $0.string(1, "PlexPlayer") }
            }
        }
        XCTAssertTrue(midState.apply(try XCTUnwrap(MRPWire.parse(plexPlaying))))
        XCTAssertEqual(midState.appId, "com.plexapp.plex")
        XCTAssertEqual(midState.playing, "playing")

        // 4. parentApplicationBundleIdentifier (field 3) fallback when bundleIdentifier (field 2) is omitted.
        var parentState = MRPState()
        let parentPlayer = MRPCodec.envelope(type: MRPCodec.msgSetNowPlayingPlayer, extField: MRPCodec.extSetNowPlayingPlayer) {
            $0.message(1) { path in
                path.message(2) { $0.string(3, "com.apple.TVWatchList") }
                path.message(3) { $0.string(1, "Default") }
            }
        }
        XCTAssertTrue(parentState.apply(try XCTUnwrap(MRPWire.parse(parentPlayer))))
        XCTAssertEqual(parentState.appId, "com.apple.TVWatchList")
        XCTAssertEqual(parentState.appName, "Apple TV")

        // 5. RemoveClient clears appId/appName and advances clientGeneration.
        let genBeforeRemove = parentState.clientGeneration
        let removeClient = MRPCodec.envelope(type: MRPCodec.msgRemoveClient, extField: MRPCodec.extRemoveClient) {
            $0.message(1) { $0.string(2, "com.apple.TVWatchList") }
        }
        XCTAssertTrue(parentState.apply(try XCTUnwrap(MRPWire.parse(removeClient))))
        XCTAssertNil(parentState.appId)
        XCTAssertNil(parentState.appName)
        XCTAssertGreaterThan(parentState.clientGeneration, genBeforeRemove)

        // 6. Classic tvOS: once SetNowPlayingClient is received, background SetNowPlayingPlayer or
        // competing Playing SetState without a newer timestamp do not override an actively Playing client.
        var classic = MRPState()
        let explicitClient = MRPCodec.envelope(type: MRPCodec.msgSetNowPlayingClient, extField: MRPCodec.extSetNowPlayingClient) {
            $0.message(1) { $0.string(2, "com.netflix.Netflix").string(7, "Netflix") }
        }
        XCTAssertTrue(classic.apply(try XCTUnwrap(MRPWire.parse(explicitClient))))

        let otherPlayer = MRPCodec.envelope(type: MRPCodec.msgSetNowPlayingPlayer, extField: MRPCodec.extSetNowPlayingPlayer) {
            $0.message(1) { path in
                path.message(2) { $0.string(2, "com.spotify.client") }
                path.message(3) { $0.string(1, "SpotifyPlayer") }
            }
        }
        XCTAssertFalse(classic.apply(try XCTUnwrap(MRPWire.parse(otherPlayer))))
        XCTAssertEqual(classic.appId, "com.netflix.Netflix")

        let netflixPlaying = MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
            s.int(6, 1) // Playing
            s.double(11, 1000.0)
            s.message(9) { path in
                path.message(2) { $0.string(2, "com.netflix.Netflix") }
                path.message(3) { $0.string(1, "MediaRemote-DefaultPlayer") }
            }
        }
        XCTAssertTrue(classic.apply(try XCTUnwrap(MRPWire.parse(netflixPlaying))))
        XCTAssertEqual(classic.playing, "playing")

        let otherPlayingState = MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
            s.int(6, 1)
            s.message(9) { path in
                path.message(2) { $0.string(2, "com.spotify.client") }
                path.message(3) { $0.string(1, "SpotifyPlayer") }
            }
        }
        XCTAssertFalse(classic.apply(try XCTUnwrap(MRPWire.parse(otherPlayingState))))
        XCTAssertEqual(classic.appId, "com.netflix.Netflix")

        // When the explicit client is idle (stale SetNowPlayingClient), an actively Playing client takes over.
        let netflixStopped = MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
            s.int(6, 3) // Stopped -> idle
            s.double(11, 1005.0)
            s.message(9) { path in
                path.message(2) { $0.string(2, "com.netflix.Netflix") }
                path.message(3) { $0.string(1, "MediaRemote-DefaultPlayer") }
            }
        }
        XCTAssertTrue(classic.apply(try XCTUnwrap(MRPWire.parse(netflixStopped))))
        XCTAssertEqual(classic.playing, "idle")
        XCTAssertTrue(classic.apply(try XCTUnwrap(MRPWire.parse(otherPlayingState))))
        XCTAssertEqual(classic.appId, "com.spotify.client")
        XCTAssertEqual(classic.playing, "playing")

        // 7. Empty SetNowPlayingClient does not lock out SetNowPlayingPlayer / SetState fallback.
        var emptyClientState = MRPState()
        let emptyClient = MRPCodec.envelope(type: MRPCodec.msgSetNowPlayingClient, extField: MRPCodec.extSetNowPlayingClient) {
            $0.message(1) { $0.string(2, "") }
        }
        XCTAssertFalse(emptyClientState.apply(try XCTUnwrap(MRPWire.parse(emptyClient))))
        XCTAssertTrue(emptyClientState.apply(try XCTUnwrap(MRPWire.parse(player1))))
        XCTAssertEqual(emptyClientState.appId, "com.google.ios.youtube")

        // 8. PlaybackQueue.resolvedPlayerPath (field 5) resolves appId/appName without field 9 playerPath.
        var queuePathState = MRPState()
        let resolvedQueueMsg = MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
            s.int(6, 1) // Playing
            s.message(3) { q in
                q.int(1, 0)
                q.message(2) { item in
                    item.string(1, "item-q").message(2) { $0.string(1, "Queue Movie") }
                }
                q.message(5) { path in
                    path.message(2) { $0.string(2, "com.amazon.aiv.AIVApp").string(7, "Prime Video") }
                    path.message(3) { $0.string(1, "PrimePlayer") }
                }
            }
        }
        XCTAssertTrue(queuePathState.apply(try XCTUnwrap(MRPWire.parse(resolvedQueueMsg))))
        XCTAssertEqual(queuePathState.appId, "com.amazon.aiv.AIVApp")
        XCTAssertEqual(queuePathState.appName, "Prime Video")
        XCTAssertEqual(queuePathState.playing, "playing")
        XCTAssertEqual(queuePathState.title, "Queue Movie")

        // 9. When currently active client is idle (Stopped), a new client sending SetState(Paused) with content takes over.
        let stopPrime = MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
            s.int(6, 3) // Stopped -> idle
            s.message(9) { path in
                path.message(2) { $0.string(2, "com.amazon.aiv.AIVApp") }
                path.message(3) { $0.string(1, "PrimePlayer") }
            }
        }
        XCTAssertTrue(queuePathState.apply(try XCTUnwrap(MRPWire.parse(stopPrime))))
        XCTAssertEqual(queuePathState.playing, "idle")

        let pausedNewClient = MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
            s.int(6, 2) // Paused with content
            s.message(3) { q in
                q.int(1, 0)
                q.message(2) { item in
                    item.string(1, "hb-1").message(2) { $0.string(1, "The Last of Us") }
                }
            }
            s.message(9) { path in
                path.message(2) { $0.string(2, "com.wbd.stream") }
                path.message(3) { $0.string(1, "MaxPlayer") }
            }
        }
        XCTAssertTrue(queuePathState.apply(try XCTUnwrap(MRPWire.parse(pausedNewClient))))
        XCTAssertEqual(queuePathState.appId, "com.wbd.stream")
        XCTAssertEqual(queuePathState.appName, "Max")
        XCTAssertEqual(queuePathState.playing, "paused")
        XCTAssertEqual(queuePathState.title, "The Last of Us")

        // 10. UpdatePlayer (58) and SetDefaultSupportedCommands (72) with displayName populate client metadata.
        var metaState = MRPState()
        let updatePlayer = MRPCodec.envelope(type: MRPCodec.msgUpdatePlayer, extField: MRPCodec.extUpdatePlayer) {
            $0.message(1) { path in
                path.message(2) { $0.string(2, "tv.twitch").string(7, "Twitch") }
                path.message(3) { $0.string(1, "TwitchPlayer") }
            }
        }
        XCTAssertFalse(metaState.apply(try XCTUnwrap(MRPWire.parse(updatePlayer))))
        let twitchCommands = MRPCodec.envelope(type: MRPCodec.msgSetDefaultSupportedCommands, extField: MRPCodec.extSetDefaultSupportedCommands) { s in
            s.string(4, "tv.twitch")
            s.string(5, "Twitch Live")
            s.message(2) { cmds in
                cmds.message(1) { $0.int(1, MRPCodec.cmdTogglePlayPause).bool(2, true) }
            }
        }
        XCTAssertFalse(metaState.apply(try XCTUnwrap(MRPWire.parse(twitchCommands))))
        let twitchActive = MRPCodec.envelope(type: MRPCodec.msgSetNowPlayingPlayer, extField: MRPCodec.extSetNowPlayingPlayer) {
            $0.message(1) { path in
                path.message(2) { $0.string(2, "tv.twitch") }
                path.message(3) { $0.string(1, "TwitchPlayer") }
            }
        }
        XCTAssertTrue(metaState.apply(try XCTUnwrap(MRPWire.parse(twitchActive))))
        XCTAssertEqual(metaState.appName, "Twitch")
        XCTAssertTrue(metaState.supportsTogglePlayPause)

        var displayNameFromCmd = MRPState()
        let cmdOnlyClient = MRPCodec.envelope(type: MRPCodec.msgSetDefaultSupportedCommands, extField: MRPCodec.extSetDefaultSupportedCommands) { s in
            s.string(4, "com.example.custom")
            s.string(5, "Custom Player")
            s.message(2) { cmds in
                cmds.message(1) { $0.int(1, MRPCodec.cmdTogglePlayPause).bool(2, true) }
            }
        }
        XCTAssertFalse(displayNameFromCmd.apply(try XCTUnwrap(MRPWire.parse(cmdOnlyClient))))
        let activateCustom = MRPCodec.envelope(type: MRPCodec.msgSetNowPlayingPlayer, extField: MRPCodec.extSetNowPlayingPlayer) {
            $0.message(1) { path in
                path.message(2) { $0.string(2, "com.example.custom") }
            }
        }
        XCTAssertTrue(displayNameFromCmd.apply(try XCTUnwrap(MRPWire.parse(activateCustom))))
        XCTAssertEqual(displayNameFromCmd.appName, "Custom Player")

        // 11. MRPCodec.envelope writes extension tags < 85 in ascending field order before field 85 (uniqueIdentifier).
        let envBytes = [UInt8](player1)
        var offset = 0
        var topTags: [Int] = []
        while offset < envBytes.count {
            let key = try XCTUnwrap(Proto.readVarint(envBytes, &offset))
            topTags.append(Int(key >> 3))
            switch key & 7 {
            case 0: _ = Proto.readVarint(envBytes, &offset)
            case 2:
                let len = try XCTUnwrap(Proto.readVarint(envBytes, &offset))
                offset += Int(len)
            default: XCTFail("unexpected wire type")
            }
        }
        XCTAssertEqual(topTags, [1, 4, MRPCodec.extSetNowPlayingPlayer, 85])
    }

    func testMRPStateTvOS27StaleClientAndPlayerClientPropertiesTimestamp() throws {
        func updateClient(_ bundle: String, _ name: String) -> Data {
            MRPCodec.envelope(type: MRPCodec.msgUpdateClient, extField: MRPCodec.extUpdateClient) {
                $0.message(1) { $0.string(2, bundle).string(7, name) }
            }
        }
        func props(_ bundle: String, _ name: String? = nil, player: String = "MediaRemote-DefaultPlayer", ts: Double) -> Data {
            MRPCodec.envelope(type: MRPCodec.msgPlayerClientProperties, extField: MRPCodec.extPlayerClientProperties) {
                $0.message(1) { path in
                    path.message(2) {
                        $0.string(2, bundle)
                        if let name { $0.string(7, name) }
                    }
                    path.message(3) { $0.string(1, player) }
                }
                $0.double(2, ts)
            }
        }
        func stateMsg(_ bundle: String, ps: Int, ts: Double, player: String = "MediaRemote-DefaultPlayer") -> Data {
            MRPCodec.envelope(type: MRPCodec.msgSetState, extField: MRPCodec.extSetState) { s in
                s.int(6, ps)
                s.double(11, ts)
                s.message(9) { path in
                    path.message(2) { $0.string(2, bundle) }
                    path.message(3) { $0.string(1, player) }
                }
            }
        }

        // Exact captured tvOS 27.2.1 initial dump sequence: stale SetNowPlayingClient(UHF), newer Plex timestamp,
        // and idle system daemons with distantPast (-63114076800.0) timestamps.
        var state = MRPState()
        let staleClient = MRPCodec.envelope(type: MRPCodec.msgSetNowPlayingClient, extField: MRPCodec.extSetNowPlayingClient) {
            $0.message(1) { $0.string(2, "com.nakiostudio.uhf.ios") }
        }
        let musicPlayer = MRPCodec.envelope(type: MRPCodec.msgSetNowPlayingPlayer, extField: MRPCodec.extSetNowPlayingPlayer) {
            $0.message(1) { path in
                path.message(2) { $0.string(2, "com.apple.TVMusic") }
                path.message(3) { $0.string(1, "Music") }
            }
        }

        let capturedOrder: [Data] = [
            staleClient,
            updateClient("com.nakiostudio.uhf.ios", "UHF"),
            stateMsg("com.nakiostudio.uhf.ios", ps: 2, ts: 818951441.73),
            props("com.nakiostudio.uhf.ios", "UHF", ts: 818951441.73),
            updateClient("com.plexapp.plex", "Plex"),
            stateMsg("com.plexapp.plex", ps: 2, ts: 818956844.90),
            props("com.plexapp.plex", "Plex", ts: 818956844.90),
            musicPlayer,
            props("com.apple.TVMusic", "Música", player: "Music", ts: -63114076800.0),
            props("com.apple.TVAirPlay", "AirPlay", ts: -63114076800.0),
        ]
        for msg in capturedOrder {
            _ = state.apply(try XCTUnwrap(MRPWire.parse(msg)))
        }
        XCTAssertEqual(state.appId, "com.plexapp.plex")
        XCTAssertEqual(state.appName, "Plex")

        // Reverse order (Plex properties arrive before UHF properties after stale SetNowPlayingClient(UHF)).
        var reversed = MRPState()
        let reversedOrder: [Data] = [
            staleClient,
            props("com.plexapp.plex", "Plex", ts: 818956844.90),
            props("com.nakiostudio.uhf.ios", "UHF", ts: 818951441.73),
            props("com.apple.TVMusic", "Música", player: "Music", ts: -63114076800.0),
        ]
        for msg in reversedOrder {
            _ = reversed.apply(try XCTUnwrap(MRPWire.parse(msg)))
        }
        XCTAssertEqual(reversed.appId, "com.plexapp.plex")
        XCTAssertEqual(reversed.appName, "Plex")

        // Live playback in a new app takes over immediately even after SetNowPlayingClient was received.
        XCTAssertTrue(state.apply(try XCTUnwrap(MRPWire.parse(stateMsg("com.google.ios.youtube", ps: 1, ts: 818960000)))))
        XCTAssertEqual(state.appId, "com.google.ios.youtube")
        XCTAssertEqual(state.appName, "YouTube")
        XCTAssertEqual(state.playing, "playing")

        // Switching directly to another app Playing with a strictly newer timestamp switches without an intermediate Pause.
        XCTAssertTrue(state.apply(try XCTUnwrap(MRPWire.parse(stateMsg("com.netflix.Netflix", ps: 1, ts: 818960050)))))
        XCTAssertEqual(state.appId, "com.netflix.Netflix")
        XCTAssertEqual(state.appName, "Netflix")
        XCTAssertEqual(state.playing, "playing")

        // clearIdleActiveClient does NOT clear an actively playing client, and DOES clear when idle.
        XCTAssertFalse(state.clearIdleActiveClient())
        XCTAssertEqual(state.appId, "com.netflix.Netflix")

        XCTAssertTrue(state.apply(try XCTUnwrap(MRPWire.parse(stateMsg("com.netflix.Netflix", ps: 3, ts: 818960060)))))
        XCTAssertEqual(state.playing, "idle")
        XCTAssertTrue(state.clearIdleActiveClient())
        XCTAssertNil(state.appId)
    }

    // MARK: - Discovery, Info & Vocabulary

    func testAppleTVDiscoveryInfoAndVocabulary() throws {
        let infoPlist = try PropertyListSerialization.data(
            fromPropertyList: [
                "name": "Living Room Apple TV",
                "model": "AppleTV14,1",
                "macAddress": "A4:83:E7:11:22:33",
            ] as [String: Any],
            format: .binary,
            options: 0
        )
        let parsed = try XCTUnwrap(AppleTVInfo.parse(infoPlist))
        XCTAssertEqual(parsed.name, "Living Room Apple TV")
        XCTAssertEqual(parsed.model, "Apple TV 4K (3rd gen)")
        XCTAssertEqual(parsed.rawModel, "AppleTV14,1")
        XCTAssertEqual(parsed.mac, "A4:83:E7:11:22:33")

        // HomePod and Mac AirPlay TXT records must NOT match as TVs.
        XCTAssertEqual(TVDiscovery.airPlayKind(txt: ["model": "AppleTV14,1", "manufacturer": "Apple Inc."]), "appletv")
        XCTAssertNil(TVDiscovery.airPlayKind(txt: ["model": "AudioAccessory5,1", "manufacturer": "Apple Inc."]))
        XCTAssertNil(TVDiscovery.airPlayKind(txt: ["model": "Mac14,2", "manufacturer": "Apple Inc."]))
        XCTAssertEqual(TVDiscovery.airPlayKind(txt: ["manufacturer": "Samsung"]), "samsung")
        let normalizedCompTXT = TVDiscovery.normalizeTXT(["rpMd": "AppleTV14,1", "rpFl": "0x36782"])
        XCTAssertTrue(AppleTVInfo.isAppleTVModel(normalizedCompTXT["rpmd"]))
        XCTAssertEqual(TVDiscovery.airPlayKind(txt: TVDiscovery.normalizeTXT(["Model": "AppleTV14,1"])), "appletv")

        // Discovery merge folds _airplay._tcp and _companion-link._tcp into one entry.
        let merged = TVDiscovery.merge([
            FoundTV(kind: "appletv", name: "Living Room", host: "192.168.1.90", port: 7000, model: "Apple TV 4K (3rd gen)", maker: "Apple"),
            FoundTV(kind: "appletv", name: "Living Room", host: "192.168.1.90", model: "Apple TV 4K (3rd gen)", maker: "Apple", companionPort: 49153),
        ])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].port, 7000)
        XCTAssertEqual(merged[0].companionPort, 49153)
        XCTAssertEqual(merged[0].dictionary["title"] as? String, "Apple TV")

        // App vocabulary
        XCTAssertEqual(TVVocabulary.appName("com.netflix.Netflix"), "Netflix")
        XCTAssertEqual(TVVocabulary.appName("com.google.ios.youtube"), "YouTube")
        XCTAssertEqual(TVVocabulary.appName("com.apple.TVMusic"), "Apple Music")
        XCTAssertEqual(TVVocabulary.appName("com.firecore.infuse"), "Infuse")
        XCTAssertEqual(TVVocabulary.appName("com.apple.podcasts"), "Podcasts")
        XCTAssertEqual(TVService.kindTitle("appletv"), "Apple TV")
    }

    // MARK: - Live tests (skipped unless HOUSE_TEST_APPLETV_HOST is set)

    func testPairLive() async throws {
        guard let host = ProcessInfo.processInfo.environment["HOUSE_TEST_APPLETV_HOST"],
              let dir = ProcessInfo.processInfo.environment["HOUSE_TEST_APPLETV_DIR"],
              ProcessInfo.processInfo.environment["HOUSE_TEST_APPLETV_PAIR"] != nil else {
            throw XCTSkip("no Apple TV")
        }
        let vaultDir = URL(fileURLWithPath: dir)
        let service = TVService(vault: FileSecretStore(url: vaultDir.appendingPathComponent("tvs.json")))
        _ = try await service.pair(kind: "appletv", host: host, port: 7000, name: nil)
        let pin1URL = vaultDir.appendingPathComponent("pin1.txt")
        var pin1: String?
        for _ in 0..<180 {
            if let t = try? String(contentsOf: pin1URL, encoding: .utf8), t.trimmingCharacters(in: .whitespacesAndNewlines).count == 4 {
                pin1 = t.trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        let infoAfter1 = try await service.finishPairing(code: try XCTUnwrap(pin1))
        if infoAfter1["pairing"] != nil {
            let pin2URL = vaultDir.appendingPathComponent("pin2.txt")
            var pin2: String?
            for _ in 0..<180 {
                if let t = try? String(contentsOf: pin2URL, encoding: .utf8), t.trimmingCharacters(in: .whitespacesAndNewlines).count == 4 {
                    pin2 = t.trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            _ = try await service.finishPairing(code: try XCTUnwrap(pin2))
        }
        XCTAssertFalse(service.records.isEmpty)
    }

    func testRemoteLive() async throws {
        guard let host = ProcessInfo.processInfo.environment["HOUSE_TEST_APPLETV_HOST"],
              let dir = ProcessInfo.processInfo.environment["HOUSE_TEST_APPLETV_DIR"] else {
            throw XCTSkip("no Apple TV")
        }
        let service = TVService(vault: FileSecretStore(url: URL(fileURLWithPath: dir).appendingPathComponent("tvs.json")))
        guard let rec = service.records.first(where: { $0.host == host && $0.kind == "appletv" }) else {
            throw XCTSkip("not paired")
        }
        let readings = try await service.read([rec.id])
        print("Apple TV reading:", readings[rec.id]?.tv ?? [:], readings[rec.id]?.tvFeatures ?? [:])
        XCTAssertNotNil(readings[rec.id]?.tv?["on"])
    }
}
