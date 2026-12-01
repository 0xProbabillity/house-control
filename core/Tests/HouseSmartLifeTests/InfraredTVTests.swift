import XCTest
import HouseCore
@testable import HouseSmartLife

/// TVs behind a Smart Life IR blaster: library remotes and keys learned as Tap-to-Run scenes.
@MainActor
final class InfraredTVTests: XCTestCase {
    /// The functions a Samsung `infrared_tv` remote reports (from a real account's diagnostics).
    let samsung: Set<String> = ["-/--", "Back", "C", "Channel+", "Channel-", "Down", "Home", "Left", "Menu", "OK",
                                "Power", "Right", "Up", "Volume+", "Volume-"]

    func testLibraryRemoteFeatures() {
        let f = TuyaMapper.InfraredTVKeys(codes: samsung, link: [:]).features
        XCTAssertEqual(f["power"] as? Bool, true)
        XCTAssertEqual(f["volume"] as? String, "steps")
        XCTAssertEqual(f["mute"] as? Bool, false)
        XCTAssertEqual(f["estimated"] as? Bool, true)
        let keys = Set(f["keys"] as? [String] ?? [])
        for key in ["power", "up", "down", "left", "right", "ok", "back", "home", "menu", "volumeUp", "volumeDown",
                    "channelUp", "channelDown", "0", "5", "9"] {
            XCTAssertTrue(keys.contains(key), key)
        }
        XCTAssertFalse(keys.contains("mute"))
        XCTAssertFalse(keys.contains("playpause"))
    }

    func testNamesMatchLoosely() {
        let keys = TuyaMapper.InfraredTVKeys(codes: ["power_on", "POWER OFF", "Vol+", "mute", "TV/AV", "Play/Pause", "Num3"], link: [:])
        XCTAssertNotNil(keys.press("powerOn"))
        XCTAssertNotNil(keys.press("powerOff"))
        XCTAssertNotNil(keys.press("volumeUp"))
        XCTAssertNil(keys.press("volumeDown"))
        XCTAssertNotNil(keys.press("input"))
        XCTAssertNotNil(keys.press("playpause"))
        XCTAssertNotNil(keys.press("3"))
        guard case .command(let command)? = keys.press("volumeUp")?.action else { return XCTFail() }
        XCTAssertEqual(command["code"] as? String, "Vol+")
        XCTAssertEqual(command["value"] as? String, "Vol+")
    }

    func testLearnedKeysAreScenesAndWinOverTheLibrary() {
        let link: [String: Any] = ["deviceId": "diy", "homeId": "h1", "keys": ["power": "s-power", "mute": "s-mute", "volumeUp": ""]]
        let keys = TuyaMapper.InfraredTVKeys(codes: ["Power"], link: link)
        guard case .scene(let home, let scene)? = keys.press("power")?.action else { return XCTFail() }
        XCTAssertEqual(home, "h1")
        XCTAssertEqual(scene, "s-power")
        XCTAssertNil(keys.press("volumeUp")) // an empty scene is no key
        let f = keys.features
        XCTAssertEqual(f["mute"] as? Bool, true)
        XCTAssertEqual(f["volume"] as? String, "none")
        // A learned remote with no scenes can do nothing yet.
        XCTAssertEqual(TuyaMapper.InfraredTVKeys(codes: [], link: [:]).features["power"] as? Bool, false)
    }

    private func run(_ tv: InfraredTV, _ patch: [String: Any], codes: Set<String>, link: [String: Any] = [:],
                     state: [String: Any] = [:]) async throws -> [String] {
        var sent: [String] = []
        try await tv.apply(patch: patch, state: state, link: link, codes: codes, to: "remote",
                           send: { sent.append("\($0["code"] ?? "")=\($0["value"] ?? "")") },
                           trigger: { sent.append("scene \($0)/\($1)") }, note: { _ in })
        return sent
    }

    func testTogglePowerIsPressedOnlyForARealChange() async throws {
        let tv = InfraredTV()
        tv.spacing = 0
        let r1 = try await run(tv, ["on": true], codes: samsung)
        XCTAssertEqual(r1, ["Power=Power"])
        // Two changes merged on the way can repeat the state the TV is already in.
        let r2 = try await run(tv, ["on": true], codes: samsung)
        XCTAssertEqual(r2, [])
        let r3 = try await run(tv, ["on": false], codes: samsung)
        XCTAssertEqual(r3, ["Power=Power"])
        // Discrete keys are always sent.
        let r4 = try await run(tv, ["on": false], codes: ["PowerOn", "PowerOff"])
        XCTAssertEqual(r4, ["PowerOff=PowerOff"])
    }

    func testKeysAndScenes() async throws {
        let tv = InfraredTV()
        tv.spacing = 0
        let r5 = try await run(tv, ["key": "volumeUp"], codes: samsung)
        XCTAssertEqual(r5, ["Volume+=Volume+"])
        let r6 = try await run(tv, ["key": "ok"], codes: samsung)
        XCTAssertEqual(r6, ["OK=OK"])
        let link: [String: Any] = ["homeId": "h", "keys": ["mute": "m"]]
        let r7 = try await run(tv, ["muted": true], codes: samsung, link: link)
        XCTAssertEqual(r7, ["scene h/m"])
        do {
            _ = try await run(tv, ["key": "mute"], codes: samsung)
            XCTFail("no mute key")
        } catch let rejected as CommandRejection {
            XCTAssertTrue(rejected.message.contains("mute"))
        }
    }

    func testDigitsBecomeAChannelNumber() async throws {
        let tv = InfraredTV()
        tv.spacing = 0
        tv.digitPause = 0.15
        var sent: [String] = []
        for digit in ["1", "0", "7"] {
            try await tv.apply(patch: ["key": digit], state: [:], link: [:], codes: samsung, to: "remote",
                               send: { sent.append("\($0["code"] ?? "")=\($0["value"] ?? "")") },
                               trigger: { _, _ in }, note: { _ in })
        }
        XCTAssertEqual(sent, [])
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(sent, ["C=107"])
    }

    func testRemotesAreListedAsTVs() {
        let tvRemote = SmartLifePlatform.device(["id": "a", "name": "TV", "category": "infrared_tv", "codes": []])
        XCTAssertEqual(tvRemote["kind"] as? String, "tv")
        XCTAssertEqual(tvRemote["infrared"] as? Bool, true)
        let learned = SmartLifePlatform.device(["id": "b", "name": "DIY", "category": "infrared_diy", "codes": []])
        XCTAssertEqual(learned["kind"] as? String, "light")
        XCTAssertEqual(learned["also"] as? [String], ["tv"])
        XCTAssertEqual(SmartLifePlatform.device(["id": "c", "category": "infrared_ac", "codes": []])["kind"] as? String, "ac")
    }
}
