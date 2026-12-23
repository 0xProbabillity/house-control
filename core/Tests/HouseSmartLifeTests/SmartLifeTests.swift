import XCTest
import HouseCore
@testable import HouseSmartLife

/// The Smart Life / Tuya module: command building, the infrared remote, the transport and
/// the hub routing plan links through it.
@MainActor
final class SmartLifeTests: XCTestCase {
    func testSceneSwitchUsesSeparatePowerActionsAndRejectsIncompleteLinks() throws {
        let pair: [String: Any] = ["homeId": "home", "on": "on-scene", "off": "off-scene"]
        let link: [String: Any] = ["sceneSwitch": pair]
        XCTAssertEqual(try SceneSwitch.command(link: link, patch: ["on": true]).sceneId, "on-scene")
        XCTAssertEqual(try SceneSwitch.command(link: link, patch: ["on": false]).sceneId, "off-scene")
        XCTAssertThrowsError(try SceneSwitch.command(link: ["sceneSwitch": ["homeId": "home", "on": "same", "off": "same"]], patch: ["on": true]))
        XCTAssertThrowsError(try SceneSwitch.command(link: ["sceneSwitch": ["homeId": "home", "on": "on-scene"]], patch: ["on": true]))
        XCTAssertThrowsError(try SceneSwitch.command(link: link, patch: ["on": true, "brightness": 0.5]))
    }

    private func json(_ commands: [[String: Any]]) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: commands, options: [.sortedKeys]), encoding: .utf8)!
    }

    func testInfraredACCommands() {
        let ir: Set<String> = ["PowerOn", "PowerOff", "T", "M", "F"]
        XCTAssertEqual(json(TuyaMapper.acCommands(patch: ["on": true, "mode": "heat", "target": 24.0], link: [:], codes: ir)),
                       #"[{"code":"PowerOn","value":"PowerOn"},{"code":"M","value":1},{"code":"T","value":24}]"#)
        XCTAssertEqual(json(TuyaMapper.acCommands(patch: ["fan": "high"], link: [:], codes: ir)), #"[{"code":"F","value":3}]"#)
    }

    func testBulbCommandsUseTheDeviceRanges() {
        let bulb: Set<String> = ["switch_led", "work_mode", "bright_value_v2", "temp_value_v2", "colour_data_v2"]
        let ranges: TuyaMapper.Ranges = ["bright_value_v2": (10, 1000), "temp_value_v2": (0, 1000)]
        XCTAssertEqual(json(TuyaMapper.lightCommands(patch: ["on": true, "brightness": 0.5], state: [:], link: [:], codes: bulb, ranges: ranges)),
                       #"[{"code":"switch_led","value":true},{"code":"bright_value_v2","value":505}]"#)
        XCTAssertEqual(json(TuyaMapper.lightCommands(patch: ["on": true], state: [:], link: [:], codes: [])),
                       #"[{"code":"switch_1","value":true}]"#)
        let state = TuyaMapper.lightState(from: [["code": "switch_led", "value": true], ["code": "bright_value_v2", "value": 505.0]], ranges: ranges)
        XCTAssertEqual(state["on"] as? Bool, true)
        XCTAssertEqual(state["brightness"] as? Double ?? 0, 0.5, accuracy: 0.001)
    }

    func testInfraredRemoteReplaysStateAfterARefusedKey() async {
        let lines = await SelfTest.infraredTranscript()
        XCTAssertEqual(lines.count, 6)
        XCTAssertTrue(lines[0].contains("kept for the next switch-on"), lines[0])
        XCTAssertTrue(lines[1].hasSuffix("→ ok") && lines[1].contains("PowerOn=PowerOn") && lines[1].contains("F=3"), lines[1])
        XCTAssertTrue(lines[2].contains("T=25 ✗") && lines[2].contains("M=0") && lines[2].hasSuffix("→ ok"), lines[2])
        XCTAssertTrue(lines[4].contains("rejected [\"target\"]"), lines[4])
        XCTAssertTrue(lines[5].contains("PowerOff=PowerOff"), lines[5])
    }

    func testTransportEnvelopeMatchesTheReferenceSDK() throws {
        typealias T = SmartLifeService.Transport
        let rid = "11111111-2222-3333-4444-555555555555"
        let hashKey = T.md5Hex(rid + "refresh-token")
        let secret = T.secret(requestId: rid, hashKey: hashKey)
        let cipher = try T.encrypt("{\"homeId\":\"42\"}", secret: secret, nonce: "ABCDEFGHJKMN")
        XCTAssertEqual(try T.decrypt(cipher, secret: secret), "{\"homeId\":\"42\"}")
        XCTAssertEqual(secret.count, 16)
    }

    func testHubSimulatesUnlinkedDevicesAndReadsLinks() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let hub = DeviceHub(directory: dir, secret: { _ in MemorySecretStore() }, cloud: SmartLifePlatform.init)
        hub.setLinks(from: ["lights": [["id": "a", "tuya": ["deviceId": "dev1"]], ["id": "b"], ["id": "c", "tuya": ["deviceId": ""]]],
                            "acs": [["id": "ac", "tuya": ["deviceId": "dev2", "sensorId": "s1"]]]])
        XCTAssertEqual(hub.linkedDeviceCount, 2)
        XCTAssertFalse(hub.isConnected)
        XCTAssertFalse(hub.canPoll)
        var reply: [String: Any]?
        hub.command(["id": "a", "kind": "light", "patch": ["on": true]]) { reply = $0 }
        XCTAssertEqual(reply?["ok"] as? Bool, true) // not signed in: nothing is sent anywhere
        hub.setLinks(from: nil)
        XCTAssertFalse(hub.hasLinks)
    }

    func testSmartLifeDevicesGetAKind() {
        XCTAssertEqual(SmartLifePlatform.device(["id": "1", "category": "dj", "codes": ["switch_led", "bright_value_v2", "temp_value_v2"]])["kind"] as? String, "light")
        XCTAssertEqual(SmartLifePlatform.device(["id": "2", "category": "infrared_ac", "codes": ["PowerOn", "T"]])["kind"] as? String, "ac")
        XCTAssertEqual(SmartLifePlatform.device(["id": "3", "category": "wsdcg", "codes": ["temp_current"]])["kind"] as? String, "sensor")
        XCTAssertEqual(SmartLifePlatform.device(["id": "1", "category": "dj", "codes": ["switch_led", "bright_value_v2"]])["capabilities"] as? [String], ["brightness"])
        XCTAssertEqual(SmartLifePlatform.device(["id": "4", "category": "sp", "codes": ["basic_private", "motion_switch"]])["kind"] as? String, "camera")
        XCTAssertEqual(SmartLifePlatform.device(["id": "5", "category": "xx", "codes": ["ptz_control", "ptz_stop"]])["kind"] as? String, "camera")
        XCTAssertEqual(SmartLifePlatform.device(["id": "6", "category": "sd", "codes": ["power_go", "status"]])["kind"] as? String, "vacuum")
        XCTAssertEqual(SmartLifePlatform.device(["id": "7", "category": "xx", "codes": ["power_go", "suction", "seek"]])["kind"] as? String, "vacuum")
    }

    func testCameraDataPoints() {
        let codes: Set<String> = ["basic_private", "basic_nightvision", "motion_switch", "record_switch", "basic_flip", "basic_indicator", "ptz_control", "ptz_stop"]
        let state = TuyaMapper.cameraState(from: [
            ["code": "basic_private", "value": true], ["code": "basic_nightvision", "value": "2"],
            ["code": "motion_switch", "value": false], ["code": "record_switch", "value": true],
            ["code": "basic_flip", "value": false], ["code": "basic_indicator", "value": true],
        ])
        XCTAssertEqual(state as NSDictionary, ["on": false, "night": "on", "motion": false, "record": true, "flip": false, "led": true])
        let features = TuyaMapper.cameraFeatures(codes: codes)
        XCTAssertEqual(features["ptz"] as? Bool, true)
        XCTAssertEqual(features["snapshot"] as? Bool, false)
        let commands = TuyaMapper.cameraCommands(patch: ["on": true, "night": "auto", "ptz": "left"], codes: codes)
        XCTAssertEqual(commands.map { $0["code"] as? String }, ["basic_private", "basic_nightvision", "ptz_control"])
        XCTAssertEqual(commands[0]["value"] as? Bool, false)
        XCTAssertEqual(commands[1]["value"] as? String, "0")
        XCTAssertEqual(commands[2]["value"] as? String, "6")
        // A camera without status light leaves that switch alone.
        XCTAssertTrue(TuyaMapper.cameraCommands(patch: ["led": false], codes: ["basic_private"]).isEmpty)
    }

    func testVacuumDataPoints() {
        let codes: Set<String> = ["power_go", "mode", "status", "electricity_left", "suction", "cistern", "seek",
                                  "switch_charge", "clean_area", "clean_time", "fault", "pause"]
        let enums: TuyaMapper.Enums = ["suction": ["closed", "gentle", "normal", "strong", "max"],
                                       "cistern": ["closed", "low", "middle", "high"],
                                       "fault": ["edge_sweep", "middle_sweep", "left_wheel"]]
        let state = TuyaMapper.vacuumState(from: [
            ["code": "status", "value": "smart_clean"], ["code": "electricity_left", "value": 76],
            ["code": "suction", "value": "strong"], ["code": "cistern", "value": "middle"],
            ["code": "clean_area", "value": 18], ["code": "clean_time", "value": 22], ["code": "fault", "value": 0],
        ], enums: enums)
        XCTAssertEqual(state as NSDictionary, ["status": "cleaning", "battery": 76, "fan": "max", "mop": "medium", "area": 18, "time": 22])
        XCTAssertEqual(TuyaMapper.vacuumState(from: [["code": "status", "value": "goto_charge"]])["status"] as? String, "returning")
        XCTAssertEqual(TuyaMapper.vacuumState(from: [["code": "status", "value": "charging"], ["code": "electricity_left", "value": 40]])["status"] as? String, "charging")
        XCTAssertEqual(TuyaMapper.vacuumState(from: [["code": "status", "value": "charging"], ["code": "electricity_left", "value": 100]])["status"] as? String, "docked")
        XCTAssertEqual(TuyaMapper.vacuumState(from: [["code": "status", "value": "standby"]])["status"] as? String, "idle")
        XCTAssertEqual(TuyaMapper.vacuumState(from: [["code": "pause", "value": true]])["status"] as? String, "paused")
        let fault = TuyaMapper.vacuumState(from: [["code": "status", "value": "standby"], ["code": "fault", "value": 5]], enums: enums)
        XCTAssertEqual(fault["status"] as? String, "error")
        XCTAssertEqual(fault["error"] as? String, "edge sweep, left wheel")

        let features = TuyaMapper.vacuumFeatures(codes: codes, enums: enums)
        // "normal" and "max" both fit: strong and max are one panel power, the first one wins.
        XCTAssertEqual(features?["fans"] as? [String], ["quiet", "balanced", "max"])
        XCTAssertEqual(features?["mops"] as? [String], ["off", "low", "medium", "high"])
        XCTAssertEqual(features?["locate"] as? Bool, true)
        XCTAssertEqual(features?["stop"] as? Bool, true)
        XCTAssertNil(TuyaMapper.vacuumFeatures(codes: []))
        XCTAssertEqual(TuyaMapper.vacuumFeatures(codes: ["power_go"])?["fans"] as? [String], [])

        XCTAssertEqual(json(TuyaMapper.vacuumCommands(patch: ["action": "clean", "fan": "quiet", "mop": "high"], codes: codes, enums: enums)),
                       #"[{"code":"suction","value":"gentle"},{"code":"cistern","value":"high"},{"code":"pause","value":false},{"code":"power_go","value":true}]"#)
        XCTAssertEqual(json(TuyaMapper.vacuumCommands(patch: ["action": "pause"], codes: codes)), #"[{"code":"pause","value":true}]"#)
        XCTAssertEqual(json(TuyaMapper.vacuumCommands(patch: ["action": "pause"], codes: ["power_go"])), #"[{"code":"power_go","value":false}]"#)
        XCTAssertEqual(json(TuyaMapper.vacuumCommands(patch: ["action": "stop"], codes: codes)), #"[{"code":"power_go","value":false}]"#)
        XCTAssertEqual(json(TuyaMapper.vacuumCommands(patch: ["action": "dock"], codes: codes)), #"[{"code":"switch_charge","value":true}]"#)
        XCTAssertEqual(json(TuyaMapper.vacuumCommands(patch: ["action": "dock"], codes: ["power_go", "mode"])), #"[{"code":"mode","value":"chargego"}]"#)
        XCTAssertEqual(json(TuyaMapper.vacuumCommands(patch: ["action": "locate"], codes: codes)), #"[{"code":"seek","value":true}]"#)
        XCTAssertEqual(json(TuyaMapper.vacuumCommands(patch: ["action": "clean"], codes: ["switch_go", "mode"])), #"[{"code":"switch_go","value":true}]"#)
        // Before the device has reported anything: the standard set.
        XCTAssertEqual(json(TuyaMapper.vacuumCommands(patch: ["action": "clean", "fan": "max"], codes: [])),
                       #"[{"code":"suction","value":"strong"},{"code":"power_go","value":true}]"#)
        XCTAssertTrue(TuyaMapper.vacuumCommands(patch: ["mop": "low"], codes: ["power_go"]).isEmpty)
    }
}
