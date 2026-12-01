import XCTest
@testable import HouseCore

/// Roborock: the cloud protocol's signatures and frames against values computed independently
/// (Python's hashlib/zlib and OpenSSL), the MQTT packets byte by byte, and the robot's
/// status in the panel's words. Nothing here talks to Roborock.
@MainActor
final class RoborockTests: XCTestCase {
    private typealias P = RoborockProtocol

    // MARK: - Frames

    private let vectorPlaintext = #"{"dps":{"101":"{\"id\":12345,\"method\":\"get_status\",\"params\":[]}"},"t":1700000000}"#
    private let vectorFrame = "312e30000186a1000030396553f10000650060cd75d0cc7be588661f01a212fcb60d6beb2cc7abec7dfb460f123abaa8f7c1749e39307b23d48dab10d077bd85816d986dc21cfda2fbf778441e893e19a2e78204c155cd49b2f2e43160389a86c8500ed340a39fd8e8af87a6ece520e97c666327991e3f"

    func testFrameMatchesKnownVector() throws {
        XCTAssertEqual(P.encodeTimestamp(1_700_000_000), "1030556f")
        XCTAssertEqual(P.hex(P.frameKey(localKey: "0123456789abcdef", timestamp: 1_700_000_000)), "636322e9ad7f7117a110699a5f24b854")
        let frame = P.Frame(seq: 100_001, random: 12345, timestamp: 1_700_000_000, proto: 101, payload: Data(vectorPlaintext.utf8))
        XCTAssertEqual(P.hex(try P.encode(frame, localKey: "0123456789abcdef")), vectorFrame)
        let decoded = try P.decode(try XCTUnwrap(P.data(hex: vectorFrame)), localKey: "0123456789abcdef")
        XCTAssertEqual(decoded, frame)
    }

    func testFrameRoundTripAndChecks() throws {
        let payload = P.requestPayload(id: 20000, method: "app_segment_clean", params: [["segments": [16, 17]]],
                                       timestamp: 1_712_345_678, security: ("QVQ26O4H", "00ff"))
        let frame = P.Frame(seq: 999_999, random: 99999, timestamp: 1_712_345_678, proto: 102, payload: payload)
        let bytes = try P.encode(frame, localKey: "localKeyOfRobot1")
        XCTAssertEqual(try P.decode(bytes, localKey: "localKeyOfRobot1"), frame)

        var corrupted = bytes
        corrupted[25] ^= 0x01
        XCTAssertThrowsError(try P.decode(corrupted, localKey: "localKeyOfRobot1"))
        XCTAssertThrowsError(try P.decode(bytes.prefix(10), localKey: "localKeyOfRobot1"))
        // Another robot's key never yields the request (the padding check may or may not catch it).
        XCTAssertNotEqual((try? P.decode(bytes, localKey: "anotherRobotsKey"))?.payload, payload)

        // The request carries the call as a JSON string under dps 101, with the frame's timestamp.
        let outer = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        XCTAssertEqual(outer["t"] as? Int, 1_712_345_678)
        let inner = try XCTUnwrap((outer["dps"] as? [String: Any])?["101"] as? String)
        let call = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(inner.utf8)) as? [String: Any])
        XCTAssertEqual(call["id"] as? Int, 20000)
        XCTAssertEqual(call["method"] as? String, "app_segment_clean")
        XCTAssertEqual((call["params"] as? [[String: Any]])?.first?["segments"] as? [Int], [16, 17])
        XCTAssertEqual(call["security"] as? [String: String], ["endpoint": "QVQ26O4H", "nonce": "00ff"])
    }

    func testCRC32IsZlibs() {
        XCTAssertEqual(P.crc32(Data("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(P.crc32(Data()), 0)
    }

    // MARK: - Signatures and credentials

    func testMQTTCredentialsAndEndpoint() {
        let credentials = P.mqttCredentials(u: "uid123", s: "sec456", k: "key789")
        XCTAssertEqual(credentials.username, "418bf470")
        XCTAssertEqual(credentials.password, "c20c862fba52bfd8")
        XCTAssertEqual(P.endpoint(k: "key789"), "QVQ26O4H")
    }

    func testHawkHeader() {
        XCTAssertEqual(P.hawk(id: "uid123", session: "sec456", key: "hkey", path: "/v3/user/homes/123",
                              timestamp: 1_700_000_000, nonce: "AbCdEfGh"),
                       #"Hawk id="uid123",s="sec456",ts="1700000000",nonce="AbCdEfGh",mac="xMaQeTqfnJ0VH43zRKj4qKBFOi3xIIiUUD+3de4MAgE=""#)
        XCTAssertTrue(P.hawk(id: "uid123", session: "sec456", key: "hkey", path: "/v3/user/homes/123",
                             params: ["b": "2", "a": "1"], timestamp: 1_700_000_000, nonce: "AbCdEfGh")
            .hasSuffix(#"mac="mMqbPD7SLjmSWBAwNlzqkK4nPy5cU7KKFI+/Knxgazs=""#))
        XCTAssertEqual(P.hawkNonce().count, 8)
    }

    func testClientIdAndIdentifiers() {
        XCTAssertEqual(P.clientId(email: "owner@example.com", deviceIdentifier: "device-abc"), "k3OA3E3nB0ubrC/jUbn2hg==")
        let identifier = P.newDeviceIdentifier()
        XCTAssertEqual(identifier.count, 22)
        XCTAssertFalse(identifier.contains { "+/=".contains($0) })
        let ks = P.randomAlphanumeric(16)
        XCTAssertEqual(ks.count, 16)
        XCTAssertTrue(ks.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) })
    }

    func testFormEncodingEscapesPlusAndAt() {
        XCTAssertEqual(RoborockService.encode([("email", "a+b@x.io"), ("platform", "")]), "email=a%2Bb%40x.io&platform=")
    }

    // MARK: - MQTT packets

    func testRemainingLengthVarint() {
        let cases: [(Int, [UInt8])] = [(0, [0x00]), (127, [0x7F]), (128, [0x80, 0x01]), (321, [0xC1, 0x02]),
                                       (16383, [0xFF, 0x7F]), (16384, [0x80, 0x80, 0x01]), (2_097_152, [0x80, 0x80, 0x80, 0x01])]
        for (value, bytes) in cases { XCTAssertEqual([UInt8](MQTTPacket.varint(value)), bytes, "\(value)") }
    }

    func testConnectSubscribePublishBytes() {
        XCTAssertEqual([UInt8](MQTTPacket.connect(clientId: "c", username: "u", password: "p", keepAlive: 45)),
                       [0x10, 20, 0, 4, 0x4D, 0x51, 0x54, 0x54, 5, 0xC2, 0, 45, 0, 0, 1, 0x63, 0, 1, 0x75, 0, 1, 0x70])
        XCTAssertEqual([UInt8](MQTTPacket.subscribe(packetId: 1, topic: "a/b")),
                       [0x82, 9, 0, 1, 0, 0, 3, 0x61, 0x2F, 0x62, 0])
        XCTAssertEqual([UInt8](MQTTPacket.publish(topic: "t", payload: Data([0xAA, 0xBB]))),
                       [0x30, 6, 0, 1, 0x74, 0, 0xAA, 0xBB])
        // A payload past 127 bytes needs a two-byte length.
        let big = MQTTPacket.publish(topic: "t", payload: Data(count: 200))
        XCTAssertEqual([UInt8](big.prefix(3)), [0x30, 0xCC, 0x01])
        XCTAssertEqual(big.count, 3 + 204)
    }

    func testParsesIncomingPackets() throws {
        var buffer = Data([0x20, 0x03, 0x00, 0x87, 0x00, // CONNACK 135
                           0x90, 0x04, 0x00, 0x01, 0x00, 0x00, // SUBACK id 1, granted QoS 0
                           0x30, 0x08, 0x00, 0x03, 0x61, 0x2F, 0x62, 0x00, 0x68, 0x69, // PUBLISH a/b "hi"
                           0x32, 0x0A, 0x00, 0x01, 0x74, 0x00, 0x07, 0x02, 0x01, 0x01, 0x6F, 0x6B, // QoS 1 with a property
                           0xD0, 0x00,
                           0x30, 0x10, 0x00]) // a PUBLISH that has not all arrived
        XCTAssertEqual(try MQTTPacket.parse(&buffer), .connack(reason: 135))
        XCTAssertEqual(try MQTTPacket.parse(&buffer), .suback(packetId: 1, reasons: [0]))
        XCTAssertEqual(try MQTTPacket.parse(&buffer), .publish(topic: "a/b", payload: Data("hi".utf8), qos: 0, packetId: nil))
        XCTAssertEqual(try MQTTPacket.parse(&buffer), .publish(topic: "t", payload: Data("ok".utf8), qos: 1, packetId: 7))
        XCTAssertEqual(try MQTTPacket.parse(&buffer), .pingResponse)
        XCTAssertNil(try MQTTPacket.parse(&buffer))
        XCTAssertEqual(buffer.count, 3) // kept for when the rest arrives
    }

    // MARK: - The robot in the panel's words

    func testStatusInPanelTerms() {
        let cleaning: [String: Any] = ["state": 5, "battery": 87, "fan_power": 102, "water_box_mode": 201,
                                       "clean_area": 25_500_000, "clean_time": 1830, "error_code": 0, "in_cleaning": 1]
        let (state, online) = RoborockStatus.reading(cleaning)
        XCTAssertTrue(online)
        XCTAssertEqual(state["status"] as? String, "cleaning")
        XCTAssertEqual(state["battery"] as? Int, 87)
        XCTAssertEqual(state["fan"] as? String, "balanced")
        XCTAssertEqual(state["mop"] as? String, "low")
        XCTAssertEqual(state["area"] as? Double, 25.5)
        XCTAssertEqual(state["time"] as? Int, 31)
        XCTAssertNil(state["error"])

        XCTAssertEqual(RoborockStatus.reading(["state": 8, "battery": 64])
            .state["status"] as? String, "charging")
        XCTAssertEqual(RoborockStatus.reading(["state": 8, "battery": 100]).state["status"] as? String, "docked")
        XCTAssertEqual(RoborockStatus.reading(["state": 100, "battery": 100]).state["status"] as? String, "docked")
        XCTAssertEqual(RoborockStatus.reading(["state": 15, "battery": 40]).state["status"] as? String, "returning")
        XCTAssertEqual(RoborockStatus.reading(["state": 10, "battery": 40]).state["status"] as? String, "paused")
        XCTAssertEqual(RoborockStatus.reading(["state": 3, "battery": 40]).state["status"] as? String, "idle")
        XCTAssertEqual(RoborockStatus.reading(["state": 6302, "battery": 40]).state["status"] as? String, "cleaning")
        XCTAssertEqual(RoborockStatus.reading(["state": 29, "battery": 40]).state["status"] as? String, "cleaning")
        XCTAssertEqual(RoborockStatus.reading(["state": 103, "battery": 40]).state["status"] as? String, "idle")
        let stuck = RoborockStatus.reading(["state": 12, "battery": 40, "error_code": 5]).state
        XCTAssertEqual(stuck["status"] as? String, "error")
        XCTAssertEqual(stuck["error"] as? String, "Main brush jammed")
        XCTAssertEqual(RoborockStatus.errorText(41), "Clean water tank empty")
        XCTAssertEqual(RoborockStatus.errorText(77), "Error 77")
        XCTAssertFalse(RoborockStatus.reading(["state": 101, "battery": 40]).online)
        for status in [5, 8, 10, 12, 15, 3].compactMap({ RoborockStatus.panelStatus(state: $0, battery: 50) }) {
            XCTAssertTrue(VacuumVocabulary.statuses.contains(status))
        }
    }

    func testFanAndMopCodes() {
        XCTAssertEqual(RoborockStatus.fan(101), "quiet")
        XCTAssertEqual(RoborockStatus.fan(104), "max")
        XCTAssertEqual(RoborockStatus.fan(108), "max")
        XCTAssertNil(RoborockStatus.fan(105))
        // Older models: percentages.
        XCTAssertEqual([38, 60, 75, 77, 90, 100].map { RoborockStatus.fan($0) }, ["quiet", "balanced", "turbo", "turbo", "max", "max"])
        XCTAssertTrue(RoborockStatus.isPercentFan(60))
        XCTAssertFalse(RoborockStatus.isPercentFan(102))
        XCTAssertEqual(RoborockStatus.fanValue("balanced", percent: true), 60)
        XCTAssertEqual(RoborockStatus.fanValue("turbo", percent: false), 103)
        XCTAssertEqual(RoborockStatus.mop(207), "medium")
        XCTAssertEqual(RoborockStatus.mopValue("high"), 203)

        let mops = RoborockStatus.features(["water_box_mode": 200], rooms: [])["mops"] as? [String]
        XCTAssertEqual(mops, VacuumVocabulary.mops)
        XCTAssertEqual(RoborockStatus.features(["state": 8], rooms: [])["mops"] as? [String], [])
        XCTAssertEqual(RoborockStatus.features([:], rooms: [])["fans"] as? [String], VacuumVocabulary.fans)
    }

    func testActionsBecomeRPCs() throws {
        func method(_ action: String, rooms: [Int] = [], status: [String: Any]? = nil) throws -> String {
            try RoborockService.command(action, rooms: rooms, status: status).0
        }
        XCTAssertEqual(try method("clean"), "app_start")
        XCTAssertEqual(try method("clean", status: ["state": 10, "in_cleaning": 3]), "resume_segment_clean")
        XCTAssertEqual(try method("clean", status: ["state": 10, "in_cleaning": 2]), "resume_zoned_clean")
        XCTAssertEqual(try method("clean", status: ["state": 15, "in_cleaning": 1]), "app_start")
        XCTAssertEqual(try method("pause"), "app_pause")
        XCTAssertEqual(try method("stop"), "app_stop")
        XCTAssertEqual(try method("dock"), "app_charge")
        XCTAssertEqual(try method("locate"), "find_me")
        let rooms = try RoborockService.command("clean", rooms: [16, 18], status: nil)
        XCTAssertEqual(rooms.0, "app_segment_clean")
        XCTAssertEqual((rooms.1 as? [[String: [Int]]])?.first?["segments"], [16, 18])
        XCTAssertThrowsError(try method("mow"))

        XCTAssertNoThrow(try RoborockService.check(["ok"], what: "fan"))
        XCTAssertNoThrow(try RoborockService.check("ok", what: "fan"))
        XCTAssertThrowsError(try RoborockService.check("unknown_method", what: "fan"))
        XCTAssertEqual(RoborockService.rpcFailure(["code": -10007, "message": "invalid status"]).message,
                       "The vacuum cannot do that right now.")
    }

    // MARK: - Account data

    func testHomeDataAndRooms() {
        let result: [String: Any] = [
            "products": [["id": "p1", "name": "Roborock Qrevo", "model": "roborock.vacuum.a75", "category": "robot.vacuum.cleaner"],
                         ["id": "p2", "name": "Roborock Dyad", "model": "roborock.wetdryvac.a56", "category": "roborock.wetdryvac"],
                         ["id": "p3", "name": "Roborock Saros", "model": "roborock.vacuum.b01", "category": "robot.vacuum.cleaner"]],
            "devices": [["duid": "d1", "name": "Downstairs", "localKey": "k1", "productId": "p1", "pv": "1.0", "online": true],
                        ["duid": "d2", "name": "Dyad", "localKey": "k2", "productId": "p2", "pv": "A01", "online": true]],
            "receivedDevices": [["duid": "d3", "name": "Upstairs", "localKey": "k3", "productId": "p3", "pv": "B01", "online": false]],
            "rooms": [["id": 1_234_567, "name": "Kitchen"], ["id": 1_234_568, "name": "Hall"]],
        ]
        let home = RoborockService.home(from: result)
        XCTAssertEqual(home.robots.count, 3)
        XCTAssertTrue(home.robots["d1"]!.supported)
        XCTAssertEqual(home.robots["d1"]!.model, "roborock.vacuum.a75")
        XCTAssertFalse(home.robots["d2"]!.isVacuum)
        XCTAssertTrue(home.robots["d3"]!.isVacuum)
        XCTAssertFalse(home.robots["d3"]!.supported)
        XCTAssertEqual(home.rooms["1234567"], "Kitchen")

        let rooms = RoborockService.rooms([[16, "1234567"], [17, "1234568", 14], [18, "999"]], names: home.rooms)
        XCTAssertEqual(rooms, [["id": "16", "name": "Kitchen"], ["id": "17", "name": "Hall"], ["id": "18", "name": "Room 18"]])
    }

    private let login: [String: Any] = [
        "uid": 4_242, "token": "rr-token", "rruid": "rr123", "region": "eu", "countrycode": "49", "country": "DE",
        "nickname": "Owner",
        "rriot": ["u": "uid123", "s": "sec456", "h": "hkey", "k": "key789",
                  "r": ["r": "EU", "a": "https://api-eu.roborock.com", "m": "ssl://mqtt-eu-3.roborock.com:8883", "l": "https://wood-eu.roborock.com"]],
    ]

    func testSignInAnswerIsKeptAndShared() throws {
        let user = try XCTUnwrap(RoborockService.userData(login))
        XCTAssertEqual(user.uid, 4242)
        XCTAssertEqual(user.countryCode, "49")
        XCTAssertEqual(user.rriot.r.m, "ssl://mqtt-eu-3.roborock.com:8883")
        XCTAssertNil(RoborockService.userData(["token": "x"]))

        let vault = MemorySecretStore()
        let service = RoborockService(vault: vault)
        XCTAssertFalse(service.isConnected)
        XCTAssertNil(service.shareable)
        XCTAssertEqual(service.info["connected"] as? Bool, false)

        // A paired device hands over its session.
        let config = RoborockService.Config(deviceIdentifier: "device-abc", email: "owner@example.com",
                                            baseURL: "https://euiot.roborock.com", user: user)
        let shared = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        service.adopt(shared.merging(["updated": 1.0]) { a, _ in a })
        XCTAssertTrue(service.isConnected)
        XCTAssertEqual(service.info["email"] as? String, "owner@example.com")
        XCTAssertEqual(service.info["nickname"] as? String, "Owner")
        XCTAssertEqual(service.info["region"] as? String, "EU")
        XCTAssertNil(service.info["needsSignIn"])
        XCTAssertEqual((service.shareable?["user"] as? [String: Any])?["token"] as? String, "rr-token")

        // A new instance reads it back from the vault.
        XCTAssertTrue(RoborockService(vault: vault).isConnected)

        // Disconnecting forgets the session but keeps the installation's identifier.
        service.disconnect()
        XCTAssertFalse(service.isConnected)
        let kept = try XCTUnwrap(vault.read().flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(kept["deviceIdentifier"] as? String, "device-abc")
        XCTAssertNil(kept["user"])
    }

    func testAccountErrorsInWords() {
        XCTAssertTrue(RoborockService.failure(.init(code: 2018, message: "")).message.contains("code is not right"))
        XCTAssertTrue(RoborockService.failure(.init(code: 3009, message: "")).message.contains("agreement"))
        XCTAssertTrue(RoborockService.failure(.init(code: 9002, message: "")).message.contains("too many codes"))
        XCTAssertEqual(RoborockService.failure(.init(code: 1234, message: "nope")).message, "Roborock answered 1234 (nope).")
    }

    func testHubRegistersRoborock() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("roborock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let hub = DeviceHub(directory: directory, secret: { _ in MemorySecretStore() })
        XCTAssertTrue(hub.services.contains { $0.id == "roborock" })
        XCTAssertTrue(DeviceHub.shareablePlatforms.contains("roborock"))
        let config = RoborockService.Config(deviceIdentifier: "device-abc", email: "owner@example.com",
                                            baseURL: "https://euiot.roborock.com", user: RoborockService.userData(login))
        var shared = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        shared["updated"] = 100.0
        XCTAssertTrue(hub.adoptConnections(["roborock": shared]))
        XCTAssertTrue(hub.roborock.isConnected)
        XCTAssertNotNil(hub.shareableConnections["roborock"])
    }

    /// `HOUSE_TEST_ROBOROCK_BROKER=mqtt-eu-3.roborock.com` opens one TLS connection to a real
    /// broker with made-up credentials: it must parse our MQTT 5 CONNECT and turn it down.
    func testRealBrokerRefusesMadeUpCredentials() async throws {
        guard let host = ProcessInfo.processInfo.environment["HOUSE_TEST_ROBOROCK_BROKER"] else {
            throw XCTSkip("Set HOUSE_TEST_ROBOROCK_BROKER to try a real Roborock broker")
        }
        let client = RoborockMQTT(host: host, port: 8883, tls: true, clientId: P.hex(P.randomBytes(8)),
                                  username: "00000000", password: "0000000000000000")
        do {
            try await client.connect()
            client.close()
            XCTFail("The broker accepted made-up credentials")
        } catch let refused as RoborockMQTT.Refused {
            XCTAssertTrue([134, 135].contains(refused.reason), "reason \(refused.reason)")
        }
    }
}
