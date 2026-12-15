import XCTest
@testable import HouseCore

/// Home Assistant, Philips Hue and Apple Home: their translation to and from the panel's
/// vocabulary, and the hub's routing. `HOUSE_TEST_HA_URL` + `HOUSE_TEST_HA_TOKEN` also run
/// the Home Assistant client against a real server (tools/lab/homeassistant.sh starts one).
@MainActor
final class ServiceTests: XCTestCase {

    // MARK: - Colour

    func testColourConversionsRoundTrip() {
        for hex in ["#ff0000", "#00ff00", "#0000ff", "#ffa040", "#8050ff"] {
            let (h, s, _) = ColorMath.hsv(hex)!
            XCTAssertEqual(ColorMath.hex(hue: h, saturation: s), hex)
            let (x, y) = ColorMath.xy(hex)!
            let back = ColorMath.rgb(ColorMath.hex(x: x, y: y))!, orig = ColorMath.rgb(hex)!
            XCTAssertEqual(back.r, orig.r, accuracy: 0.03, hex)
            XCTAssertEqual(back.g, orig.g, accuracy: 0.03, hex)
            XCTAssertEqual(back.b, orig.b, accuracy: 0.03, hex)
        }
        XCTAssertEqual(ColorMath.mired(kelvin: 2500), 400)
        XCTAssertEqual(ColorMath.kelvin(mired: 250), 4000)
        XCTAssertNil(ColorMath.rgb("red"))
    }

    // MARK: - Home Assistant

    func testHomeAssistantListsLightsClimateAndSensors() {
        let light = HomeAssistantService.device(from: [
            "entity_id": "light.bed_light", "state": "off",
            "attributes": ["friendly_name": "Bed Light", "supported_color_modes": ["color_temp", "hs"]],
        ])
        XCTAssertEqual(light?.kind, .light)
        XCTAssertEqual(light?.capabilities, ["brightness", "temp", "color"])
        let plug = HomeAssistantService.device(from: ["entity_id": "switch.decorative_lights", "state": "unavailable", "attributes": [:]])
        XCTAssertEqual(plug?.capabilities, [])
        XCTAssertEqual(plug?.online, false)
        let ac = HomeAssistantService.device(from: [
            "entity_id": "climate.hvac", "state": "cool", "attributes": ["min_temp": 7, "max_temp": 35, "hvac_modes": ["off", "cool"]],
        ])
        XCTAssertEqual(ac?.kind, .ac)
        XCTAssertEqual(ac?.range?.min, 10)
        XCTAssertEqual(ac?.range?.max, 32)
        XCTAssertEqual(HomeAssistantService.device(from: [
            "entity_id": "sensor.outside", "state": "15.6", "attributes": ["unit_of_measurement": "°C"],
        ])?.kind, .sensor)
        XCTAssertNil(HomeAssistantService.device(from: ["entity_id": "sensor.power", "state": "3", "attributes": ["unit_of_measurement": "W"]]))
        XCTAssertNil(HomeAssistantService.device(from: ["entity_id": "fan.ceiling", "state": "on", "attributes": [:]]))
    }

    func testHomeAssistantReadsLightState() {
        let white = HomeAssistantService.reading(from: [
            "entity_id": "light.ceiling", "state": "on",
            "attributes": ["brightness": 255, "color_mode": "color_temp", "color_temp_kelvin": 2631],
        ]).light!
        XCTAssertEqual(white["on"] as? Bool, true)
        XCTAssertEqual(white["brightness"] as? Double, 1)
        XCTAssertEqual(white["temp"] as? Double, 2631)
        XCTAssertTrue(white["color"] is NSNull)
        let colour = HomeAssistantService.reading(from: [
            "entity_id": "light.kitchen", "state": "on",
            "attributes": ["brightness": 180, "color_mode": "hs", "rgb_color": [255, 64, 112]],
        ]).light!
        XCTAssertEqual(colour["color"] as? String, "#ff4070")
        XCTAssertEqual(HomeAssistantService.reading(from: ["entity_id": "light.x", "state": "unavailable", "attributes": [:]]).online, false)
    }

    func testHomeAssistantReadsClimate() {
        let reading = HomeAssistantService.reading(from: [
            "entity_id": "climate.hvac", "state": "fan_only",
            "attributes": ["hvac_modes": ["off", "heat", "cool", "auto", "dry", "fan_only"], "temperature": 21,
                           "current_temperature": 22, "fan_modes": ["on_low", "on_high", "auto_low", "auto_high", "off"],
                           "fan_mode": "on_high", "swing_modes": ["auto", "1", "off"], "swing_mode": "off",
                           "preset_modes": ["home", "eco"], "preset_mode": "eco"],
        ])
        XCTAssertEqual(reading.ac?["on"] as? Bool, true)
        XCTAssertEqual(reading.ac?["mode"] as? String, "fan")
        XCTAssertEqual(reading.ac?["target"] as? Double, 21)
        XCTAssertEqual(reading.ac?["roomTemp"] as? Double, 22)
        XCTAssertEqual(reading.ac?["fan"] as? String, "high")
        XCTAssertEqual(reading.ac?["swing"] as? String, "off")
        XCTAssertEqual(reading.ac?["eco"] as? Bool, true)
        XCTAssertEqual(reading.ac?["idle"] as? Bool, false)
        XCTAssertEqual(reading.features?["modes"] as? [String], ["cool", "heat", "dry", "fan", "auto"])
        XCTAssertEqual(reading.features?["fans"] as? [String], ["low", "high"])
        XCTAssertEqual(reading.features?["eco"] as? Bool, true)
        XCTAssertEqual(reading.features?["sleep"] as? Bool, false)
        // A thermostat that is on but whose room is already warm enough is idle, not heating.
        func idle(_ state: String, _ action: String?) -> Bool? {
            var attributes: [String: Any] = ["hvac_modes": ["off", "heat"], "temperature": 21]
            attributes["hvac_action"] = action
            return HomeAssistantService.reading(from: ["entity_id": "climate.heater", "state": state, "attributes": attributes]).ac?["idle"] as? Bool
        }
        XCTAssertEqual(idle("heat", "idle"), true)
        XCTAssertEqual(idle("heat", "heating"), false)
        XCTAssertEqual(idle("heat", nil), false)
        XCTAssertEqual(idle("off", "off"), false)
        // A heat_cool-only thermostat reports a range instead of one set-point.
        let range = HomeAssistantService.reading(from: [
            "entity_id": "climate.ecobee", "state": "heat_cool",
            "attributes": ["hvac_modes": ["off", "heat_cool"], "target_temp_low": 21, "target_temp_high": 24],
        ])
        XCTAssertEqual(range.ac?["mode"] as? String, "auto")
        XCTAssertEqual(range.ac?["target"] as? Double, 23)
    }

    func testHomeAssistantBuildsServiceCalls() {
        let off = HomeAssistantService.calls(for: "light.a", patch: ["on": false], state: [:], fans: [:], modes: [:])
        XCTAssertEqual(off.map(\.service), ["turn_off"])
        let dim = HomeAssistantService.calls(for: "light.a", patch: ["brightness": 0.5, "temp": 3000.0], state: [:], fans: [:], modes: [:])
        XCTAssertEqual(dim.first?.service, "turn_on")
        XCTAssertEqual(dim.first?.data["brightness_pct"] as? Int, 50)
        XCTAssertEqual(dim.first?.data["color_temp_kelvin"] as? Int, 3000)
        XCTAssertEqual(dim.first?.data["entity_id"] as? String, "light.a")
        let colour = HomeAssistantService.calls(for: "light.a", patch: ["color": "#ff8000"], state: [:], fans: [:], modes: [:])
        XCTAssertEqual(colour.first?.data["rgb_color"] as? [Int], [255, 128, 0])
        XCTAssertEqual(HomeAssistantService.calls(for: "switch.p", patch: ["on": true], state: [:], fans: [:], modes: [:]).map(\.service), ["turn_on"])

        let modes = HomeAssistantService.modeTable(["off", "cool", "heat_cool", "fan_only"])
        XCTAssertEqual(modes, ["cool": "cool", "auto": "heat_cool", "fan": "fan_only"])
        let fans = FanNames.table(["on_low", "on_high", "auto_low", "off"])
        XCTAssertEqual(fans, ["low": "on_low", "high": "on_high"])
        let on = HomeAssistantService.calls(for: "climate.x", patch: ["on": true], state: ["mode": "auto"], fans: fans, modes: modes)
        XCTAssertEqual(on.first?.data["hvac_mode"] as? String, "heat_cool")
        let change = HomeAssistantService.calls(for: "climate.x", patch: ["target": 23.0, "fan": "high", "eco": true],
                                                state: ["mode": "cool"], fans: fans, modes: modes)
        XCTAssertEqual(Set(change.map(\.service)), ["set_temperature", "set_fan_mode", "set_preset_mode"])
        XCTAssertEqual(HomeAssistantService.calls(for: "climate.x", patch: ["on": false], state: [:], fans: fans, modes: modes)
            .first?.data["hvac_mode"] as? String, "off")
    }

    func testHomeAssistantAddressIsNormalized() throws {
        XCTAssertEqual(try HomeAssistantService.normalize("homeassistant.local"), "http://homeassistant.local:8123")
        XCTAssertEqual(try HomeAssistantService.normalize(" http://10.0.0.5:8123/ "), "http://10.0.0.5:8123")
        XCTAssertEqual(try HomeAssistantService.normalize("https://ha.example.com"), "https://ha.example.com")
        XCTAssertThrowsError(try HomeAssistantService.normalize(""))
    }

    // MARK: - Hue

    func testHueReadsAndWritesLights() {
        let white: [String: Any] = [
            "id": "l1", "metadata": ["name": "Desk", "archetype": "classic_bulb"], "on": ["on": true],
            "dimming": ["brightness": 50.0], "color_temperature": ["mirek": 400, "mirek_valid": true],
            "color": ["xy": ["x": 0.5, "y": 0.4]],
        ]
        let state = HueService.lightState(white)
        XCTAssertEqual(state["on"] as? Bool, true)
        XCTAssertEqual(state["brightness"] as? Double, 0.5)
        XCTAssertEqual(state["temp"] as? Double, 2500)
        let colour = HueService.lightState(["on": ["on": true], "color_temperature": ["mirek": NSNull(), "mirek_valid": false],
                                            "color": ["xy": ["x": 0.6915, "y": 0.3083]]])
        XCTAssertEqual(colour["color"] as? String, "#ff0000")
        XCTAssertEqual(HueService.device(fromLight: white)?.capabilities, ["brightness", "temp", "color"])
        XCTAssertEqual(HueService.device(fromLight: ["id": "p", "on": ["on": false]])?.capabilities, [])

        let body = HueService.lightBody(patch: ["on": true, "brightness": 0.42, "temp": 2500.0, "color": "#ff0000"])
        XCTAssertEqual((body["on"] as? [String: Bool])?["on"], true)
        XCTAssertEqual((body["dimming"] as? [String: Double])?["brightness"], 42)
        XCTAssertEqual((body["color_temperature"] as? [String: Int])?["mirek"], 400)
        XCTAssertEqual(((body["color"] as? [String: Any])?["xy"] as? [String: Double])?["x"] ?? 0, 0.64, accuracy: 0.01)
        XCTAssertEqual(HueService.roomIndex([["metadata": ["name": "Living"], "children": [["rid": "dev1", "rtype": "device"]]]]),
                       ["dev1": "Living"])
        XCTAssertEqual(HueService.temperature(["temperature": ["temperature_report": ["temperature": 21.5]]]), 21.5)
    }

    // MARK: - Apple Home

    func testHomeKitMapsLights() {
        XCTAssertEqual(HomeKitMapper.kind(ofService: "00000043-0000-1000-8000-0026bb765291"), .light)
        XCTAssertEqual(HomeKitMapper.name(ofCharacteristic: "000000CE-0000-1000-8000-0026BB765291"), "colorTemperature")
        XCTAssertEqual(HomeKitMapper.capabilities(["on", "brightness", "hue", "saturation"]), ["brightness", "color"])
        let white = HomeKitMapper.lightState(["on": true, "brightness": 40, "colorTemperature": 250, "hue": 30, "saturation": 5])
        XCTAssertEqual(white["temp"] as? Double, 4000)
        XCTAssertEqual(white["brightness"] as? Double, 0.4)
        let colour = HomeKitMapper.lightState(["on": 1, "hue": 120, "saturation": 100])
        XCTAssertEqual(colour["color"] as? String, "#00ff00")
        XCTAssertEqual(colour["on"] as? Bool, true)
        let writes = HomeKitMapper.lightWrites(["on": true, "brightness": 0.5, "temp": 6500.0, "color": "#0000ff"],
                                               kind: .light, has: ["on", "brightness", "colorTemperature", "hue", "saturation"],
                                               limits: ["colorTemperature": (153, 500)])
        XCTAssertEqual(writes.map(\.0), ["on", "brightness", "colorTemperature", "hue", "saturation"])
        XCTAssertEqual(writes[2].1 as? Int, 154)
        XCTAssertEqual(writes[3].1 as? Double, 240)
        XCTAssertEqual(HomeKitMapper.lightWrites(["on": false, "brightness": 0.3], kind: .outlet, has: ["on"]).map(\.0), ["on"])
    }

    func testHomeKitMapsAirConditioners() {
        let ac = HomeKitMapper.acState(["active": 1, "targetState": 1, "heatingThreshold": 22, "coolingThreshold": 25,
                                        "currentTemperature": 20.46, "rotationSpeed": 100, "swing": 0], kind: .heaterCooler)
        XCTAssertEqual(ac["on"] as? Bool, true)
        XCTAssertEqual(ac["mode"] as? String, "heat")
        XCTAssertEqual(ac["target"] as? Double, 22)
        XCTAssertEqual(ac["roomTemp"] as? Double, 20.5)
        XCTAssertEqual(ac["fan"] as? String, "high")
        XCTAssertEqual(ac["swing"] as? String, "off")
        let features = HomeKitMapper.acFeatures(kind: .heaterCooler, has: ["active", "rotationSpeed"], validModes: [1, 2])
        XCTAssertEqual(features["modes"] as? [String], ["cool", "heat"])
        XCTAssertEqual(features["fans"] as? [String], ["low", "medium", "high"])
        XCTAssertEqual(features["swing"] as? Bool, false)

        let cool = HomeKitMapper.acWrites(["mode": "cool", "target": 24.0], state: ["mode": "heat"], kind: .heaterCooler,
                                          has: ["active", "targetState", "coolingThreshold", "heatingThreshold"])
        XCTAssertEqual(cool.map(\.0), ["targetState", "coolingThreshold"])
        XCTAssertEqual(cool[0].1 as? Int, 2)
        let off = HomeKitMapper.acWrites(["on": false], state: [:], kind: .thermostat, has: ["targetHeatingCooling"])
        XCTAssertEqual(off.first?.1 as? Int, 0)
        let thermostat = HomeKitMapper.acState(["targetHeatingCooling": 3, "targetTemperature": 21.4], kind: .thermostat)
        XCTAssertEqual(thermostat["mode"] as? String, "auto")
        XCTAssertEqual(thermostat["target"] as? Double, 21)
    }

    // MARK: - Hub routing

    // MARK: - Cameras

    func testHomeAssistantCamerasAreListedAndRead() {
        let state: [String: Any] = ["entity_id": "camera.porch", "state": "recording",
                                    "attributes": ["friendly_name": "Porch", "brand": "Reolink", "model_name": "E1",
                                                   "supported_features": 3, "motion_detection": true]]
        let device = HomeAssistantService.device(from: state)
        XCTAssertEqual(device?.kind, .camera)
        XCTAssertEqual(device?.detail, "camera · Reolink · E1")
        let reading = HomeAssistantService.reading(from: state)
        XCTAssertNil(reading.camera?["on"], "an HA camera's power cannot be read from its state")
        XCTAssertEqual(reading.camera?["record"] as? Bool, true)
        XCTAssertEqual(reading.camera?["motion"] as? Bool, true)
        XCTAssertEqual(reading.cameraFeatures?["privacy"] as? Bool, true)
        XCTAssertEqual(reading.cameraFeatures?["motion"] as? Bool, true)
        XCTAssertEqual(reading.cameraFeatures?["stream"] as? Bool, true)
        XCTAssertEqual(reading.cameraFeatures?["night"] as? Bool, false)

        XCTAssertEqual(HomeAssistantService.reading(from: ["entity_id": "camera.porch", "state": "idle", "attributes": [:]]).camera?["motion"] as? Bool, false)
        let gone = HomeAssistantService.reading(from: ["entity_id": "camera.porch", "state": "unavailable", "attributes": [:]])
        XCTAssertEqual(gone.camera?["online"] as? Bool, false)

        let calls = HomeAssistantService.calls(for: "camera.porch", patch: ["on": false, "motion": true], state: [:], fans: [:], modes: [:])
        XCTAssertEqual(calls.map(\.service), ["turn_off", "enable_motion_detection"])
        XCTAssertEqual(calls.first?.domain, "camera")
        XCTAssertEqual(HomeAssistantService.absolute("/api/hls/abc/master_playlist.m3u8", base: "http://ha.local:8123"),
                       "http://ha.local:8123/api/hls/abc/master_playlist.m3u8")
    }

    // MARK: - Robot vacuums

    func testHomeAssistantVacuumsAreListedAndRead() {
        let state: [String: Any] = [
            "entity_id": "vacuum.demo_vacuum_0_ground_floor", "state": "cleaning",
            "attributes": ["friendly_name": "Demo vacuum 0 ground floor", "fan_speed": "high",
                           "fan_speed_list": ["min", "medium", "high", "max"], "battery_level": 87,
                           "cleaned_area": 12.5, "supported_features": 8 | 32 | 512 | 4096 | 8192],
        ]
        let device = HomeAssistantService.device(from: state)
        XCTAssertEqual(device?.kind, .vacuum)
        XCTAssertEqual(device?.detail, "vacuum · min, medium, high, max")
        let reading = HomeAssistantService.reading(from: state)
        XCTAssertEqual(reading.vacuum as NSDictionary?, ["status": "cleaning", "battery": 87, "fan": "turbo", "area": 12.5])
        XCTAssertEqual(reading.vacuumFeatures?["fans"] as? [String], ["quiet", "balanced", "turbo", "max"])
        XCTAssertEqual(reading.vacuumFeatures?["mops"] as? [String], [])
        XCTAssertEqual(reading.vacuumFeatures?["locate"] as? Bool, true)
        XCTAssertEqual(reading.vacuumFeatures?["stop"] as? Bool, true)
        XCTAssertEqual((reading.vacuumFeatures?["rooms"] as? [Any])?.count, 0)

        // Without the attribute, the battery and the rest come from the device's other entities.
        let related: [[String: Any]] = [
            ["entity_id": "sensor.s7_battery", "state": "64", "attributes": ["device_class": "battery", "unit_of_measurement": "%"]],
            ["entity_id": "sensor.s7_cleaning_area", "state": "31.2", "attributes": ["unit_of_measurement": "m²"]],
            ["entity_id": "sensor.s7_total_cleaning_area", "state": "980", "attributes": ["unit_of_measurement": "m²"]],
            ["entity_id": "sensor.s7_cleaning_time", "state": "1500", "attributes": ["device_class": "duration", "unit_of_measurement": "s"]],
            ["entity_id": "binary_sensor.s7_charging", "state": "on", "attributes": ["device_class": "battery_charging"]],
        ]
        let rooms = [["id": "kitchen", "name": "Kitchen"]]
        let docked = HomeAssistantService.reading(from: [
            "entity_id": "vacuum.s7", "state": "docked", "attributes": ["supported_features": 16384 | 16],
        ], related: related, rooms: rooms)
        XCTAssertEqual(docked.vacuum as NSDictionary?, ["status": "charging", "battery": 64, "area": 31.2, "time": 25])
        XCTAssertEqual(docked.vacuumFeatures?["rooms"] as? [[String: String]], rooms)
        XCTAssertEqual(docked.vacuumFeatures?["fans"] as? [String], [])
        XCTAssertEqual(docked.vacuumFeatures?["locate"] as? Bool, false)

        let error = HomeAssistantService.reading(from: ["entity_id": "vacuum.s7", "state": "error", "attributes": [:]], related: [
            ["entity_id": "sensor.s7_vacuum_error", "state": "main_brush_jammed", "attributes": ["device_class": "enum"]],
        ])
        XCTAssertEqual(error.vacuum?["status"] as? String, "error")
        XCTAssertEqual(error.vacuum?["error"] as? String, "main brush jammed")
        let gone = HomeAssistantService.reading(from: ["entity_id": "vacuum.s7", "state": "unavailable", "attributes": [:]])
        XCTAssertFalse(gone.online)
        XCTAssertNil(gone.vacuum)
    }

    func testHomeAssistantVacuumRoomsComeFromTheAreaMapping() {
        let entry: [String: Any] = ["entity_id": "vacuum.s7", "options": ["vacuum": [
            "area_mapping": ["living_room": ["16", "17"], "kitchen": ["18"], "garage": []],
        ]]]
        let areas: [[String: Any]] = [["area_id": "kitchen", "name": "Kitchen"], ["area_id": "living_room", "name": "Living Room"]]
        XCTAssertEqual(HomeAssistantService.vacuumRooms(entry: entry, areas: areas),
                       [["id": "kitchen", "name": "Kitchen"], ["id": "living_room", "name": "Living Room"]])
        XCTAssertEqual(HomeAssistantService.vacuumRooms(entry: ["options": [:]], areas: areas), [])
    }

    func testHomeAssistantVacuumServiceCalls() {
        let fans = VacuumVocabulary.fanTable(["min", "medium", "high", "max"])
        func calls(_ patch: [String: Any]) -> [HomeAssistantService.Call] {
            HomeAssistantService.calls(for: "vacuum.s7", patch: patch, state: [:], fans: fans, modes: [:])
        }
        for (action, service) in [("clean", "start"), ("pause", "pause"), ("stop", "stop"), ("dock", "return_to_base"), ("locate", "locate")] {
            XCTAssertEqual(calls(["action": action]).map(\.service), [service])
        }
        let fast = calls(["action": "clean", "fan": "quiet"])
        XCTAssertEqual(fast.map(\.service), ["set_fan_speed", "start"])
        XCTAssertEqual(fast.first?.domain, "vacuum")
        XCTAssertEqual(fast.first?.data["fan_speed"] as? String, "min")
        XCTAssertEqual(fast.first?.data["entity_id"] as? String, "vacuum.s7")
        let rooms = calls(["action": "clean", "rooms": ["kitchen", "living_room"]])
        XCTAssertEqual(rooms.map(\.service), ["clean_area"])
        XCTAssertEqual(rooms.first?.data["cleaning_area_id"] as? [String], ["kitchen", "living_room"])
        XCTAssertTrue(calls(["fan": "unknown"]).isEmpty)
        XCTAssertTrue(calls(["mop": "high"]).isEmpty, "Home Assistant has no water flow control")
    }

    // MARK: - TVs

    func testHomeAssistantMediaPlayersAreTVs() {
        let tv: [String: Any] = [
            "entity_id": "media_player.living_room_tv", "state": "playing",
            "attributes": ["friendly_name": "Living Room TV", "device_class": "tv", "volume_level": 0.37,
                           "is_volume_muted": false, "source": "HDMI 2", "source_list": ["HDMI 1", "HDMI 2", "Netflix"],
                           "app_id": "com.netflix.ninja", "media_title": "Pilot", "media_series_title": "The Show",
                           // PAUSE, VOLUME_SET, VOLUME_MUTE, TURN_ON, TURN_OFF, SELECT_SOURCE, PLAY, NEXT_TRACK
                           "supported_features": 1 | 4 | 8 | 128 | 256 | 2048 | 16384 | 32],
        ]
        let device = HomeAssistantService.device(from: tv)
        XCTAssertEqual(device?.kind, .tv)
        XCTAssertEqual(device?.detail, "media player · tv")
        XCTAssertEqual(HomeAssistantService.device(from: ["entity_id": "media_player.receiver", "state": "off",
                                                          "attributes": ["device_class": "receiver"]])?.kind, .tv)
        XCTAssertEqual(HomeAssistantService.device(from: ["entity_id": "media_player.box", "state": "on", "attributes": [:]])?.kind, .tv)
        XCTAssertNil(HomeAssistantService.device(from: ["entity_id": "media_player.kitchen", "state": "idle",
                                                        "attributes": ["device_class": "speaker"]]), "speakers are not TVs")

        let reading = HomeAssistantService.reading(from: tv)
        XCTAssertEqual(reading.tv as NSDictionary?, ["on": true, "playing": "playing", "volume": 37, "muted": false,
                                                     "source": "HDMI 2", "app": "Netflix", "appId": "com.netflix.ninja",
                                                     "title": "The Show · Pilot"])
        let features = reading.tvFeatures
        XCTAssertEqual(features?["power"] as? Bool, true)
        XCTAssertEqual(features?["volume"] as? String, "level")
        XCTAssertEqual(features?["mute"] as? Bool, true)
        // No remote entity: only what the media player's own services do.
        XCTAssertEqual(features?["keys"] as? [String], ["playpause", "play", "pause", "next", "volumeUp", "volumeDown", "mute", "power"])
        XCTAssertEqual(features?["sources"] as? [[String: String]],
                       [["id": "HDMI 1", "name": "HDMI 1"], ["id": "HDMI 2", "name": "HDMI 2"], ["id": "Netflix", "name": "Netflix"]])
        XCTAssertEqual((features?["apps"] as? [Any])?.count, 0)
        XCTAssertEqual(features?["text"] as? Bool, false)

        // States: off and standby are off; paused, idle and a plain "on" are on.
        func state(_ value: String, features: Int = 0) -> DeviceReading {
            HomeAssistantService.reading(from: ["entity_id": "media_player.x", "state": value,
                                                "attributes": ["supported_features": features]])
        }
        XCTAssertEqual(state("off").tv as NSDictionary?, ["on": false])
        XCTAssertEqual(state("standby").tv?["on"] as? Bool, false)
        XCTAssertEqual(state("paused").tv as NSDictionary?, ["on": true, "playing": "paused"])
        XCTAssertEqual(state("idle").tv?["playing"] as? String, "idle")
        XCTAssertEqual(state("buffering").tv?["playing"] as? String, "playing")
        XCTAssertEqual(state("on").tv as NSDictionary?, ["on": true])
        let gone = state("unavailable")
        XCTAssertFalse(gone.online)
        XCTAssertEqual(gone.tv as NSDictionary?, ["on": false])
        // Volume by steps only (VOLUME_STEP), no power on, no sources without SELECT_SOURCE.
        let steps = state("on", features: 1024 | 256).tvFeatures
        XCTAssertEqual(steps?["volume"] as? String, "steps")
        XCTAssertEqual(steps?["power"] as? Bool, false)
        XCTAssertEqual(steps?["keys"] as? [String], ["volumeUp", "volumeDown", "power"])
        XCTAssertEqual(state("on").tvFeatures?["volume"] as? String, "none")
        // An app known by its id only gets its name.
        let app = HomeAssistantService.reading(from: ["entity_id": "media_player.x", "state": "on",
                                                      "attributes": ["app_id": "com.google.android.youtube.tv"]])
        XCTAssertEqual(app.tv?["app"] as? String, "YouTube")
        XCTAssertEqual(app.tv?["appId"] as? String, "com.google.android.youtube.tv")
    }

    func testHomeAssistantTVRemotesAddKeys() {
        let state: [String: Any] = ["entity_id": "media_player.living_room_tv", "state": "on",
                                    "attributes": ["supported_features": 4 | 8 | 128 | 256 | 512 | 1024 | 1 | 16384]]
        let android = HomeAssistantService.TVLinks(remote: "remote.living_room_tv", platform: "androidtv_remote",
                                                   remotePlatform: "androidtv_remote")
        let features = HomeAssistantService.reading(from: state, tv: android).tvFeatures
        let keys = features?["keys"] as? [String] ?? []
        for key in ["up", "down", "left", "right", "ok", "back", "home", "menu", "channelUp", "0", "9", "playpause"] {
            XCTAssertTrue(keys.contains(key), key)
        }
        XCTAssertEqual(keys, TVVocabulary.keys.filter(keys.contains), "in the vocabulary's order")
        // Android TV Remote opens apps by package but cannot list them.
        XCTAssertEqual(features?["apps"] as? [[String: String]], TVVocabulary.androidTVApps)

        // What the template request answers: media player, remote, their integrations.
        let links = HomeAssistantService.tvLinks(fromTemplate: """
        media_player.living_room_tv\tremote.living_room_tv\tandroidtv_remote\tandroidtv_remote
        media_player.lg\t\twebostv\t
        media_player.den\tremote.den\t\t

        """)
        XCTAssertEqual(links["media_player.living_room_tv"]?.remote, "remote.living_room_tv")
        XCTAssertEqual(links["media_player.living_room_tv"]?.remotePlatform, "androidtv_remote")
        XCTAssertNil(links["media_player.lg"]?.remote)
        XCTAssertEqual(links["media_player.lg"]?.platform, "webostv")
        XCTAssertEqual(links["media_player.den"]?.remote, "remote.den")
        XCTAssertNil(links["media_player.den"]?.platform)

        // LG webOS has no remote entity but takes its buttons through webostv.button.
        let lg = HomeAssistantService.reading(from: state, tv: links["media_player.lg"]!).tvFeatures?["keys"] as? [String] ?? []
        XCTAssertTrue(lg.contains("ok") && lg.contains("5"))
        XCTAssertFalse(HomeAssistantService.reading(from: state).tvFeatures?["keys"] as? [String] == lg)
    }

    func testHomeAssistantTVServiceCalls() {
        let all = 1 | 4 | 8 | 16 | 32 | 128 | 256 | 512 | 1024 | 2048 | 4096 | 16384
        func calls(_ patch: [String: Any], state: [String: Any] = [:], links: HomeAssistantService.TVLinks = .init(),
                   features: Int? = all, sources: [String] = []) -> [HomeAssistantService.Call] {
            HomeAssistantService.tvCalls(for: "media_player.tv", patch: patch, state: state, links: links,
                                         features: features, sources: sources)
        }
        func summary(_ list: [HomeAssistantService.Call]) -> [String] { list.map { "\($0.domain).\($0.service)" } }

        XCTAssertEqual(summary(calls(["on": true])), ["media_player.turn_on"])
        XCTAssertEqual(summary(calls(["on": false])), ["media_player.turn_off"])
        let volume = calls(["volume": 42])
        XCTAssertEqual(summary(volume), ["media_player.volume_set"])
        XCTAssertEqual(volume.first?.data["volume_level"] as? Double, 0.42)
        XCTAssertEqual(volume.first?.data["entity_id"] as? String, "media_player.tv")
        XCTAssertEqual(calls(["muted": true]).first?.data["is_volume_muted"] as? Bool, true)
        let source = calls(["source": "HDMI 1"])
        XCTAssertEqual(summary(source), ["media_player.select_source"])
        XCTAssertEqual(source.first?.data["source"] as? String, "HDMI 1")
        // A TV with volume steps only takes one step towards the level.
        XCTAssertEqual(summary(calls(["volume": 60], state: ["volume": 40], features: 1024)), ["media_player.volume_up"])

        // Keys the media player handles itself.
        for (key, service) in [("playpause", "media_play_pause"), ("play", "media_play"), ("pause", "media_pause"),
                               ("stop", "media_stop"), ("next", "media_next_track"), ("previous", "media_previous_track"),
                               ("volumeUp", "volume_up"), ("volumeDown", "volume_down")] {
            XCTAssertEqual(summary(calls(["key": key])), ["media_player.\(service)"], key)
        }
        XCTAssertEqual(calls(["key": "mute"], state: ["muted": true]).first?.data["is_volume_muted"] as? Bool, false)
        XCTAssertEqual(calls(["key": "power"], state: ["on": true]).first?.service, "turn_off")
        XCTAssertEqual(calls(["key": "power"], state: ["on": false]).first?.service, "turn_on")
        XCTAssertTrue(calls(["key": "up"]).isEmpty, "no remote, no arrows")

        // Navigation through the remote entity, in its integration's names.
        let android = HomeAssistantService.TVLinks(remote: "remote.tv", platform: "androidtv_remote", remotePlatform: "androidtv_remote")
        for (key, command) in [("up", "DPAD_UP"), ("ok", "DPAD_CENTER"), ("back", "BACK"), ("home", "HOME"), ("menu", "MENU"), ("7", "7")] {
            let sent = calls(["key": key], links: android)
            XCTAssertEqual(summary(sent), ["remote.send_command"], key)
            XCTAssertEqual(sent.first?.data["entity_id"] as? String, "remote.tv")
            XCTAssertEqual(sent.first?.data["command"] as? String, command, key)
        }
        // A media key the player cannot do goes through the remote instead.
        XCTAssertEqual(calls(["key": "stop"], links: android, features: 4).first?.data["command"] as? String, "MEDIA_STOP")
        let apple = HomeAssistantService.TVLinks(remote: "remote.apple_tv", platform: "apple_tv", remotePlatform: "apple_tv")
        XCTAssertEqual(calls(["key": "ok"], links: apple).first?.data["command"] as? String, "select")
        XCTAssertEqual(calls(["key": "back"], links: apple).first?.data["command"] as? String, "menu")
        let samsung = HomeAssistantService.TVLinks(remote: "remote.samsung", platform: "samsungtv", remotePlatform: "samsungtv")
        XCTAssertEqual(calls(["key": "back"], links: samsung).first?.data["command"] as? String, "KEY_RETURN")
        // A remote of an unknown integration gets Android TV names.
        let other = HomeAssistantService.TVLinks(remote: "remote.box")
        XCTAssertEqual(calls(["key": "left"], links: other).first?.data["command"] as? String, "DPAD_LEFT")
        let lg = HomeAssistantService.TVLinks(platform: "webostv")
        let button = calls(["key": "ok"], links: lg)
        XCTAssertEqual(summary(button), ["webostv.button"])
        XCTAssertEqual(button.first?.data["button"] as? String, "ENTER")
        XCTAssertEqual(button.first?.data["entity_id"] as? String, "media_player.tv")

        // Apps: Android TV Remote opens a package (or a link); others pick it from the sources.
        let netflix = calls(["app": "com.netflix.ninja"], links: android)
        XCTAssertEqual(summary(netflix), ["media_player.play_media"])
        XCTAssertEqual(netflix.first?.data["media_content_type"] as? String, "app")
        XCTAssertEqual(netflix.first?.data["media_content_id"] as? String, "com.netflix.ninja")
        let roku = calls(["app": "com.netflix.ninja"], sources: ["Home", "Netflix", "YouTube"])
        XCTAssertEqual(summary(roku), ["media_player.select_source"])
        XCTAssertEqual(roku.first?.data["source"] as? String, "Netflix")
        XCTAssertTrue(calls(["app": "com.unknown.app"], sources: ["HDMI 1"]).isEmpty)

        // Before any read, `calls(for:)` routes media players here too.
        XCTAssertEqual(HomeAssistantService.calls(for: "media_player.tv", patch: ["on": true], state: [:], fans: [:], modes: [:]).first?.service,
                       "turn_on")
    }

    func testHubReadsAndAsksLinkedCameras() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeService()
        let hub = DeviceHub(directory: dir, secret: { _ in MemorySecretStore() }, homeKit: fake)
        hub.setLinks(from: ["cameras": [["id": "cam", "link": ["service": "homekit", "id": "C1"]], ["id": "demo"]]])
        XCTAssertTrue(hub.canPoll)
        XCTAssertEqual(fake.watched, ["C1"])
        let update = await hub.poll()
        XCTAssertEqual((update?["cameras"] as? [String: Any])?["cam"] as? [String: Any] as NSDictionary?, ["on": false, "online": true])
        XCTAssertEqual(((update?["cameraFeatures"] as? [String: Any])?["cam"] as? [String: Any])?["privacy"] as? Bool, true)
        let still = try await hub.cameraSnapshot(appId: "cam")
        XCTAssertEqual(still, Data([0xFF, 0xD8]))
        let stream = try await hub.cameraStream(appId: "cam")
        XCTAssertEqual(stream?.url, "https://example.com/C1.m3u8")
        do {
            _ = try await hub.cameraSnapshot(appId: "demo")
            XCTFail("a demo camera has no platform to ask")
        } catch {}
    }

    func testNativeAppleHomeViewerResolvesOnlyLinkedCamerasInTheActivePlan() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let hub = DeviceHub(directory: dir, secret: { _ in MemorySecretStore() }, homeKit: FakeService())
        hub.setLinks(from: [
            "cameras": [
                ["id": "apple", "link": ["service": "homekit", "id": "profile"]],
                ["id": "ha", "link": ["service": "homeassistant", "id": "camera.ha"]],
                ["id": "demo"],
            ],
            "lights": [["id": "light", "link": ["service": "homekit", "id": "not-a-camera"]]],
        ])
        XCTAssertEqual(hub.appleHomeCameraID(appId: "apple"), "profile")
        for id in ["profile", "ha", "demo", "light", "missing"] {
            XCTAssertNil(hub.appleHomeCameraID(appId: id))
        }
        hub.setLinks(from: nil)
        XCTAssertNil(hub.appleHomeCameraID(appId: "apple"))
    }

    func testAppleHomeCameraSnapshotGivesNativeViewerErrorWhenConnected() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = NonCameraHomeKitService()
        let hub = DeviceHub(directory: dir, secret: { _ in MemorySecretStore() }, homeKit: service)
        hub.setLinks(from: ["cameras": [["id": "apple", "link": ["service": "homekit", "id": "profile"]]]])

        do {
            _ = try await hub.cameraSnapshot(appId: "apple")
            XCTFail("expected native viewer error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Apple Home cameras are shown in the native viewer")
        }

        service.connected = false
        do {
            _ = try await hub.cameraSnapshot(appId: "apple")
            XCTFail("expected connect error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Connect Apple Home to see this camera")
        }
    }

    func testAppleHomePreviewPolicyCapsDeduplicatesAndValidatesBounds() {
        let links = [
            "cam1": "prof-a",
            "cam1Dup": "prof-a",
            "cam2": "prof-b",
            "cam3": "prof-c",
            "tiny": "prof-d",
            "offscreen": "prof-e",
            "nan": "prof-f",
        ]
        let raw: [[String: Any]] = [
            ["id": "unlinked", "x": 10.0, "y": 10.0, "width": 120.0, "height": 80.0],
            ["id": "tiny", "x": 10.0, "y": 10.0, "width": 39.0, "height": 80.0],
            ["id": "offscreen", "x": -5.0, "y": 10.0, "width": 120.0, "height": 80.0],
            ["id": "nan", "x": Double.nan, "y": 10.0, "width": 120.0, "height": 80.0],
            ["id": "cam1", "x": 12.0, "y": 20.0, "width": 140.0, "height": 90.0, "radius": 20.0],
            ["id": "cam1Dup", "x": 12.0, "y": 120.0, "width": 140.0, "height": 90.0, "radius": 99.0],
            ["id": "cam2", "x": 12.0, "y": 220.0, "width": 140.0, "height": 90.0, "radius": 40.0],
            ["id": "cam3", "x": 12.0, "y": 320.0, "width": 140.0, "height": 90.0],
        ]
        let selected = AppleHomePreviewPolicy.selectSlots(from: raw, boundsWidth: 400, boundsHeight: 800,
                                                          resolveProfileID: { links[$0] })
        XCTAssertEqual(selected.count, AppleHomePreviewPolicy.maxConcurrent)
        XCTAssertEqual(selected, [
            .init(planID: "cam1", profileID: "prof-a", x: 12, y: 20, width: 140, height: 90, cornerRadius: 20),
            .init(planID: "cam2", profileID: "prof-b", x: 12, y: 220, width: 140, height: 90, cornerRadius: 24),
        ])
    }

    func testHubRoutesLinkedDevicesToTheirPlatform() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = FakeService()
        let hub = DeviceHub(directory: dir, secret: { _ in MemorySecretStore() }, homeKit: fake)
        hub.setLinks(from: [
            "lights": [["id": "lamp", "link": ["service": "homekit", "id": "L1"]], ["id": "sim"]],
            "acs": [["id": "ac", "link": ["service": "homekit", "id": "A1"], "sensor": ["service": "homekit", "id": "S1"]],
                    ["id": "ac2", "sensor": ["service": "homekit", "id": "S1"]]],
        ])
        XCTAssertEqual(hub.linkedDeviceCount, 2)
        XCTAssertTrue(hub.canPoll)
        XCTAssertEqual(fake.watched, ["L1", "A1", "S1"])

        let sent = expectation(description: "sent")
        hub.command(["id": "lamp", "kind": "light", "patch": ["on": true], "state": ["on": true]]) { reply in
            XCTAssertEqual(reply["ok"] as? Bool, true)
            sent.fulfill()
        }
        await fulfillment(of: [sent], timeout: 2)
        XCTAssertEqual(fake.sent.first?.id, "L1")
        XCTAssertEqual(fake.sent.first?.kind, .light)

        fake.failNext = true
        let refused = expectation(description: "refused")
        hub.command(["id": "ac", "kind": "ac", "patch": ["target": 22.0]]) { reply in
            XCTAssertEqual(reply["error"] as? String, "nope")
            refused.fulfill()
        }
        await fulfillment(of: [refused], timeout: 2)

        let update = await hub.poll()
        XCTAssertEqual((update?["lights"] as? [String: [String: Any]])?["lamp"]?["on"] as? Bool, true)
        let acs = update?["acs"] as? [String: [String: Any]]
        XCTAssertEqual(acs?["ac"]?["target"] as? Double, 23)
        XCTAssertEqual(acs?["ac"]?["roomTemp"] as? Double, 19.5)  // from the sensor, not the unit
        XCTAssertEqual(acs?["ac2"]?["roomTemp"] as? Double, 19.5) // a simulated AC with a real sensor
        XCTAssertNotNil((update?["features"] as? [String: Any])?["ac"])

        var simulated: [String: Any]?
        hub.command(["id": "sim", "kind": "light", "patch": ["on": true]]) { simulated = $0 }
        XCTAssertEqual(simulated?["ok"] as? Bool, true)
        XCTAssertTrue(fake.sent.count == 1)
    }

    // MARK: - A real Home Assistant (opt-in)

    func testLiveHomeAssistant() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["HOUSE_TEST_HA_URL"], let token = env["HOUSE_TEST_HA_TOKEN"] else {
            throw XCTSkip("Set HOUSE_TEST_HA_URL and HOUSE_TEST_HA_TOKEN (tools/lab/homeassistant.sh prints them)")
        }
        let service = HomeAssistantService(vault: MemorySecretStore())
        do {
            try await service.connect(url: url, token: "wrong")
            XCTFail("a wrong token must be refused")
        } catch {}
        try await service.connect(url: url, token: token)
        XCTAssertTrue(service.isConnected)
        let devices = try await service.devices()
        let light = try XCTUnwrap(devices.first { $0.id == "light.bed_light" })
        XCTAssertEqual(light.capabilities, ["brightness", "temp", "color"])
        XCTAssertTrue(devices.contains { $0.kind == .ac })
        XCTAssertTrue(devices.contains { $0.kind == .sensor })

        try await service.send(kind: .light, id: "light.bed_light", patch: ["on": true, "brightness": 0.4, "temp": 3000.0], state: [:])
        var state = try await service.read(["light.bed_light"])["light.bed_light"]?.light
        XCTAssertEqual(state?["on"] as? Bool, true)
        XCTAssertEqual(state?["brightness"] as? Double ?? 0, 0.4, accuracy: 0.01)
        XCTAssertEqual(state?["temp"] as? Double ?? 0, 3000, accuracy: 30)
        try await service.send(kind: .light, id: "light.bed_light", patch: ["color": "#00ff00"], state: [:])
        state = try await service.read(["light.bed_light"])["light.bed_light"]?.light
        XCTAssertEqual(state?["color"] as? String, "#00ff00")
        try await service.send(kind: .light, id: "light.bed_light", patch: ["on": false], state: [:])
        state = try await service.read(["light.bed_light"])["light.bed_light"]?.light
        XCTAssertEqual(state?["on"] as? Bool, false)

        _ = try await service.read(["climate.hvac"]) // learns its mode and fan names
        try await service.send(kind: .ac, id: "climate.hvac", patch: ["mode": "heat", "target": 23.0, "fan": "high"], state: ["mode": "heat"])
        let ac = try await service.read(["climate.hvac"])["climate.hvac"]
        XCTAssertEqual(ac?.ac?["mode"] as? String, "heat")
        XCTAssertEqual(ac?.ac?["target"] as? Double, 23)
        XCTAssertEqual(ac?.ac?["fan"] as? String, "high")
        try await service.send(kind: .ac, id: "climate.hvac", patch: ["on": false], state: [:])
        let off = try await service.read(["climate.hvac"])["climate.hvac"]
        XCTAssertEqual(off?.ac?["on"] as? Bool, false)
        try await service.send(kind: .ac, id: "climate.hvac", patch: ["on": true], state: ["mode": "cool"])
        service.disconnect()
        XCTAssertFalse(service.isConnected)
    }

    /// The demo integration's media players: "Lounge room" is a TV with sources and no volume
    /// control, "Living room" a YouTube player with volume and mute.
    func testLiveHomeAssistantTVs() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["HOUSE_TEST_HA_URL"], let token = env["HOUSE_TEST_HA_TOKEN"] else {
            throw XCTSkip("Set HOUSE_TEST_HA_URL and HOUSE_TEST_HA_TOKEN (tools/lab/homeassistant.sh prints them)")
        }
        let service = HomeAssistantService(vault: MemorySecretStore())
        try await service.connect(url: url, token: token)
        defer { service.disconnect() }
        let devices = try await service.devices()
        let lounge = try XCTUnwrap(devices.first { $0.id == "media_player.lounge_room" })
        XCTAssertEqual(lounge.kind, .tv)
        XCTAssertEqual(lounge.detail, "media player · tv")
        XCTAssertEqual(devices.first { $0.id == "media_player.living_room" }?.kind, .tv)

        func read(_ id: String, on service: HomeAssistantService) async throws -> DeviceReading {
            let readings = try await service.read([id])
            return try XCTUnwrap(readings[id])
        }
        let tv = lounge.id
        try await service.send(kind: .tv, id: tv, patch: ["on": true, "source": "dvd"], state: [:])
        var reading = try await read(tv, on: service)
        print("lab lounge room:", reading.tv ?? [:], reading.tvFeatures ?? [:])
        XCTAssertEqual(reading.tv?["on"] as? Bool, true)
        XCTAssertEqual(reading.tv?["app"] as? String, "Netflix")
        XCTAssertEqual(reading.tv?["source"] as? String, "dvd")
        XCTAssertEqual(reading.tv?["title"] as? String, "House of Cards · Chapter 1")
        XCTAssertEqual(reading.tvFeatures?["sources"] as? [[String: String]], [["id": "dvd", "name": "dvd"], ["id": "youtube", "name": "youtube"]])
        XCTAssertEqual(reading.tvFeatures?["volume"] as? String, "none")
        XCTAssertEqual(reading.tvFeatures?["keys"] as? [String], ["playpause", "play", "pause", "stop", "next", "previous", "power"])

        try await service.send(kind: .tv, id: tv, patch: ["source": "youtube"], state: [:])
        reading = try await read(tv, on: service)
        XCTAssertEqual(reading.tv?["source"] as? String, "youtube")
        try await service.send(kind: .tv, id: tv, patch: ["key": "pause"], state: [:])
        reading = try await read(tv, on: service)
        XCTAssertEqual(reading.tv?["playing"] as? String, "paused")
        try await service.send(kind: .tv, id: tv, patch: ["key": "playpause"], state: [:])
        reading = try await read(tv, on: service)
        XCTAssertEqual(reading.tv?["playing"] as? String, "playing")
        try await service.send(kind: .tv, id: tv, patch: ["key": "next"], state: [:])
        reading = try await read(tv, on: service)
        XCTAssertEqual(reading.tv?["title"] as? String, "House of Cards · Chapter 2")
        try await service.send(kind: .tv, id: tv, patch: ["key": "previous", "source": "dvd"], state: [:])
        try await service.send(kind: .tv, id: tv, patch: ["key": "power"], state: ["on": true])
        reading = try await read(tv, on: service)
        XCTAssertEqual(reading.tv?["on"] as? Bool, false)
        try await service.send(kind: .tv, id: tv, patch: ["on": true], state: [:])
        reading = try await read(tv, on: service)
        XCTAssertEqual(reading.tv?["on"] as? Bool, true)

        let player = "media_player.living_room"
        try await service.send(kind: .tv, id: player, patch: ["volume": 30, "muted": true], state: [:])
        reading = try await read(player, on: service)
        print("lab living room:", reading.tv ?? [:], reading.tvFeatures ?? [:])
        XCTAssertEqual(reading.tv?["volume"] as? Int, 30)
        XCTAssertEqual(reading.tv?["muted"] as? Bool, true)
        XCTAssertEqual(reading.tv?["app"] as? String, "YouTube")
        XCTAssertEqual(reading.tvFeatures?["volume"] as? String, "level")
        try await service.send(kind: .tv, id: player, patch: ["key": "mute"], state: ["muted": true])
        try await service.send(kind: .tv, id: player, patch: ["key": "volumeUp"], state: [:])
        reading = try await read(player, on: service)
        XCTAssertEqual(reading.tv?["muted"] as? Bool, false)
        XCTAssertGreaterThan(reading.tv?["volume"] as? Int ?? 0, 30)
        try await service.send(kind: .tv, id: player, patch: ["volume": 100], state: [:])

        // A remote entity named like the media player gives it arrow keys (the demo has no
        // remote of its own, so a pretend one is put into the state machine for a moment).
        func state(_ method: String, _ body: [String: Any]? = nil) async throws {
            var request = URLRequest(url: URL(string: url + "/api/states/remote.lounge_room")!)
            request.httpMethod = method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
            _ = try await URLSession.shared.data(for: request)
        }
        try await state("POST", ["state": "on", "attributes": ["friendly_name": "Lounge room remote"]])
        let fresh = HomeAssistantService(vault: MemorySecretStore())
        try await fresh.connect(url: url, token: token)
        let keys = try await read(tv, on: fresh).tvFeatures?["keys"] as? [String] ?? []
        try await state("DELETE")
        fresh.disconnect()
        print("lab lounge room keys with a remote:", keys)
        XCTAssertTrue(["up", "down", "left", "right", "ok", "back", "home", "menu", "0"].allSatisfy(keys.contains), "\(keys)")
    }

    // MARK: - A Hue Bridge (opt-in)

    /// `HOUSE_TEST_HUE_HOST=localhost:8443` with tools/lab/hue.mjs --auto running.
    func testLiveHueBridge() async throws {
        guard let host = ProcessInfo.processInfo.environment["HOUSE_TEST_HUE_HOST"] else {
            throw XCTSkip("Set HOUSE_TEST_HUE_HOST and run tools/lab/hue.mjs --auto")
        }
        let found = await ServiceDiscovery.hueBridges()
        XCTAssertTrue(found.contains { ($0["bridgeId"] as? String) == "ecb5fafffe0lab01" }, "announced over Bonjour: \(found)")

        let service = HueService(vault: MemorySecretStore())
        try await service.pair(host: host)
        XCTAssertTrue(service.isConnected)
        XCTAssertEqual(service.info["name"] as? String, "Hue Bridge Lab")
        let devices = try await service.devices()
        let lamp = try XCTUnwrap(devices.first { $0.name == "Hue color lamp" })
        XCTAssertEqual(lamp.capabilities, ["brightness", "temp", "color"])
        XCTAssertEqual(lamp.room, "Living room")
        XCTAssertEqual(devices.first { $0.name == "Hue smart plug" }?.capabilities, [])
        let sensor = try XCTUnwrap(devices.first { $0.kind == .sensor })

        let changed = expectation(description: "event stream")
        changed.assertForOverFulfill = false
        service.watch([lamp.id])
        service.onChange = { changed.fulfill() }
        try await Task.sleep(nanoseconds: 500_000_000) // let the stream connect
        try await service.send(kind: .light, id: lamp.id, patch: ["on": true, "brightness": 0.3, "color": "#0000ff"], state: [:])
        await fulfillment(of: [changed], timeout: 5)
        var readings = try await service.read([lamp.id, sensor.id])
        XCTAssertEqual(readings[lamp.id]?.light?["on"] as? Bool, true)
        XCTAssertEqual(readings[lamp.id]?.light?["brightness"] as? Double ?? 0, 0.3, accuracy: 0.001)
        let blue = ColorMath.rgb(readings[lamp.id]?.light?["color"] as? String ?? "")
        XCTAssertGreaterThan(blue?.b ?? 0, 0.9)
        XCTAssertNotNil(readings[sensor.id]?.temperature)
        try await service.send(kind: .light, id: lamp.id, patch: ["temp": 2700.0], state: [:])
        readings = try await service.read([lamp.id])
        XCTAssertEqual(readings[lamp.id]?.light?["temp"] as? Double ?? 0, 2700, accuracy: 20)

        // The key and the certificate travel to the iPhone together.
        let phone = HueService(vault: MemorySecretStore())
        phone.adopt(service.shareable)
        let onPhone = try await phone.devices()
        XCTAssertEqual(onPhone.count, devices.count)
        service.disconnect()
        phone.disconnect()
    }
}

/// A platform that answers from memory.
@MainActor
private final class FakeService: DeviceService, CameraSource {
    let id = "homekit"
    let title = "Fake"
    var onChange: (() -> Void)?
    var isConnected: Bool { true }
    var info: [String: Any] { ["connected": true] }
    var sent: [(kind: DeviceKind, id: String, patch: [String: Any])] = []
    var watched: Set<String> = []
    var failNext = false

    func devices() async throws -> [ServiceDevice] { [] }
    func read(_ ids: Set<String>) async throws -> [String: DeviceReading] {
        [
            "L1": DeviceReading(light: ["on": true, "brightness": 0.5]),
            "A1": DeviceReading(ac: ["on": true, "target": 23.0, "roomTemp": 26.0], features: ["modes": ["cool"]]),
            "S1": DeviceReading(temperature: 19.5),
            "C1": DeviceReading(camera: ["on": false, "online": true], cameraFeatures: ["privacy": true]),
        ].filter { ids.contains($0.key) }
    }
    func cameraSnapshot(_ id: String) async throws -> Data { Data([0xFF, 0xD8]) }
    func cameraStream(_ id: String) async throws -> CameraStream? { CameraStream(kind: "hls", url: "https://example.com/\(id).m3u8") }
    func send(kind: DeviceKind, id: String, patch: [String: Any], state: [String: Any]) async throws {
        if failNext { failNext = false; throw ServiceFailure("nope") }
        sent.append((kind, id, patch))
    }
    func watch(_ ids: Set<String>) { watched = ids }
    func disconnect() {}
}

@MainActor
private final class NonCameraHomeKitService: DeviceService {
    let id = "homekit"
    let title = "Apple Home"
    var onChange: (() -> Void)?
    var connected = true
    var isConnected: Bool { connected }
    var info: [String: Any] { ["connected": connected] }
    func devices() async throws -> [ServiceDevice] { [] }
    func read(_ ids: Set<String>) async throws -> [String: DeviceReading] { [:] }
    func send(kind: DeviceKind, id: String, patch: [String: Any], state: [String: Any]) async throws {}
    func watch(_ ids: Set<String>) {}
    func disconnect() {}
}
