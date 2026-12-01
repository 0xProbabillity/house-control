import Foundation

/// Translates between HomeKit characteristics and the panel's vocabulary. Kept apart from
/// HomeKit itself (which only exists on iOS) so it can be tested anywhere. Values are keyed
/// by short names: "on", "brightness", "colorTemperature", "hue", "saturation", "active",
/// "targetState", "coolingThreshold", "heatingThreshold", "rotationSpeed", "swing",
/// "currentTemperature", "targetTemperature"; for a TV "activeIdentifier", "remoteKey",
/// "configuredName", "powerModeSelection", "mute", "volume", "volumeSelector",
/// "volumeControlType", "identifier", "isConfigured", "currentVisibilityState".
public enum HomeKitMapper {
    public enum Kind: String {
        case light, outlet, heaterCooler, thermostat, sensor, television

        public var device: DeviceKind {
            switch self {
            case .light, .outlet: return .light
            case .heaterCooler, .thermostat: return .ac
            case .sensor: return .sensor
            case .television: return .tv
            }
        }
    }

    /// HomeKit's service and characteristic type UUIDs, as HMServiceType… / HMCharacteristicType… hold them.
    public static let serviceKinds: [String: Kind] = [
        "00000043-0000-1000-8000-0026BB765291": .light,        // Lightbulb
        "00000047-0000-1000-8000-0026BB765291": .outlet,       // Outlet
        "00000049-0000-1000-8000-0026BB765291": .outlet,       // Switch
        "000000BC-0000-1000-8000-0026BB765291": .heaterCooler, // Heater Cooler (most ACs)
        "0000004A-0000-1000-8000-0026BB765291": .thermostat,   // Thermostat
        "0000008A-0000-1000-8000-0026BB765291": .sensor,       // Temperature Sensor
        "000000D8-0000-1000-8000-0026BB765291": .television,   // Television
    ]

    /// The services a Television links to: its speaker and its inputs. Not devices of their own.
    public static let televisionSpeaker = "00000113-0000-1000-8000-0026BB765291"
    public static let inputSource = "000000D9-0000-1000-8000-0026BB765291"

    public static let characteristicNames: [String: String] = [
        "00000025-0000-1000-8000-0026BB765291": "on",
        "00000008-0000-1000-8000-0026BB765291": "brightness",
        "000000CE-0000-1000-8000-0026BB765291": "colorTemperature",
        "00000013-0000-1000-8000-0026BB765291": "hue",
        "0000002F-0000-1000-8000-0026BB765291": "saturation",
        "000000B0-0000-1000-8000-0026BB765291": "active",
        "000000B2-0000-1000-8000-0026BB765291": "targetState",        // heater cooler: 0 auto, 1 heat, 2 cool
        "00000033-0000-1000-8000-0026BB765291": "targetHeatingCooling", // thermostat: 0 off, 1 heat, 2 cool, 3 auto
        "0000000D-0000-1000-8000-0026BB765291": "coolingThreshold",
        "00000012-0000-1000-8000-0026BB765291": "heatingThreshold",
        "00000029-0000-1000-8000-0026BB765291": "rotationSpeed",
        "000000B6-0000-1000-8000-0026BB765291": "swing",
        "00000011-0000-1000-8000-0026BB765291": "currentTemperature",
        "00000035-0000-1000-8000-0026BB765291": "targetTemperature",
        // Television
        "000000E7-0000-1000-8000-0026BB765291": "activeIdentifier",   // the shown input's Identifier
        "000000E1-0000-1000-8000-0026BB765291": "remoteKey",          // write-only
        "000000E3-0000-1000-8000-0026BB765291": "configuredName",
        "000000DF-0000-1000-8000-0026BB765291": "powerModeSelection", // 0 shows the TV's settings
        // Television Speaker
        "0000011A-0000-1000-8000-0026BB765291": "mute",
        "00000119-0000-1000-8000-0026BB765291": "volume",
        "000000EA-0000-1000-8000-0026BB765291": "volumeSelector",     // 0 up, 1 down
        "000000E9-0000-1000-8000-0026BB765291": "volumeControlType",  // 0 none, 1 relative, 2 relative with current, 3 absolute
        // Input Source
        "000000E6-0000-1000-8000-0026BB765291": "identifier",
        "00000200-0000-1000-8000-0026BB765291": "isConfigured",
        "00000135-0000-1000-8000-0026BB765291": "currentVisibilityState", // 0 shown
    ]

    public static func kind(ofService type: String) -> Kind? { serviceKinds[type.uppercased()] }
    public static func name(ofCharacteristic type: String) -> String? { characteristicNames[type.uppercased()] }

    // MARK: - Lights

    public static func capabilities(_ names: Set<String>) -> [String] {
        var caps: [String] = []
        if names.contains("brightness") { caps.append("brightness") }
        if names.contains("colorTemperature") { caps.append("temp") }
        if names.contains("hue") && names.contains("saturation") { caps.append("color") }
        return caps
    }

    /// `whiteMode`: the lamp was last set to a white temperature (HomeKit does not say which
    /// of its colour and white settings is the one in effect).
    public static func lightState(_ v: [String: Any], whiteMode: Bool? = nil) -> [String: Any] {
        var out: [String: Any] = [:]
        if let on = v["on"] as? Bool ?? (v.double("on").map { $0 != 0 }) { out["on"] = on }
        if let b = v.double("brightness") { out["brightness"] = max(0.05, min(1, b / 100)) }
        let hasWhite = v.double("colorTemperature") != nil
        let hasColour = v.double("hue") != nil && v.double("saturation") != nil
        let white = whiteMode ?? (hasWhite && (!hasColour || (v.double("saturation") ?? 0) < 15))
        if white, let mired = v.double("colorTemperature") {
            out["temp"] = max(2200, min(6500, ColorMath.kelvin(mired: mired).rounded()))
            out["color"] = NSNull()
        } else if hasColour, let h = v.double("hue"), let s = v.double("saturation") {
            out["color"] = ColorMath.hex(hue: h, saturation: s / 100)
        }
        return out
    }

    /// The characteristic writes for a change to a lamp, in order. `limits` holds each
    /// characteristic's (min, max) where HomeKit reported them.
    public static func lightWrites(_ patch: [String: Any], kind: Kind, has: Set<String>,
                                   limits: [String: (Double, Double)] = [:]) -> [(String, Any)] {
        var out: [(String, Any)] = []
        func clamp(_ name: String, _ value: Double) -> Double {
            guard let (lo, hi) = limits[name] else { return value }
            return max(lo, min(hi, value))
        }
        if let on = patch["on"] as? Bool { out.append(("on", on)) }
        guard kind == .light else { return out }
        if let b = patch["brightness"] as? Double, has.contains("brightness") {
            out.append(("brightness", Int(clamp("brightness", (b * 100).rounded()))))
        }
        if let k = patch["temp"] as? Double, has.contains("colorTemperature") {
            out.append(("colorTemperature", Int(clamp("colorTemperature", ColorMath.mired(kelvin: k).rounded()))))
        }
        if let hex = patch["color"] as? String, has.contains("hue"), let (h, s, _) = ColorMath.hsv(hex) {
            out.append(("hue", (h * 10).rounded() / 10))
            out.append(("saturation", (s * 1000).rounded() / 10))
        }
        return out
    }

    // MARK: - Air conditioners

    static let heaterCoolerModes: [Int: String] = [0: "auto", 1: "heat", 2: "cool"]
    static let thermostatModes: [Int: String] = [1: "heat", 2: "cool", 3: "auto"]

    public static func acState(_ v: [String: Any], kind: Kind) -> [String: Any] {
        var out: [String: Any] = [:]
        if let room = v.double("currentTemperature") { out["roomTemp"] = (room * 10).rounded() / 10 }
        if kind == .thermostat {
            let mode = Int(v.double("targetHeatingCooling") ?? 0)
            out["on"] = mode != 0
            if let m = thermostatModes[mode] { out["mode"] = m }
            if let t = v.double("targetTemperature") { out["target"] = t.rounded() }
            return out
        }
        if let active = v.double("active") ?? (v["active"] as? Bool).map({ $0 ? 1 : 0 }) { out["on"] = active == 1 }
        let mode = heaterCoolerModes[Int(v.double("targetState") ?? 2)] ?? "cool"
        out["mode"] = mode
        let cool = v.double("coolingThreshold"), heat = v.double("heatingThreshold")
        switch mode {
        case "heat": if let t = heat ?? cool { out["target"] = t.rounded() }
        case "auto":
            if let c = cool, let h = heat { out["target"] = ((c + h) / 2).rounded() } else if let t = cool ?? heat { out["target"] = t.rounded() }
        default: if let t = cool ?? heat { out["target"] = t.rounded() }
        }
        if let speed = v.double("rotationSpeed") { out["fan"] = speed <= 34 ? "low" : speed <= 67 ? "medium" : "high" }
        if let swing = v.double("swing") { out["swing"] = swing == 1 ? "swing" : "off" }
        return out
    }

    /// `validModes`: the target-state values the accessory accepts, when it says.
    public static func acFeatures(kind: Kind, has: Set<String>, validModes: [Int]? = nil) -> [String: Any] {
        let table = kind == .thermostat ? thermostatModes : heaterCoolerModes
        let accepted = validModes.map(Set.init) ?? Set(table.keys)
        let modes = ["cool", "heat", "auto"].filter { m in table.contains { $0.value == m && accepted.contains($0.key) } }
        return [
            "modes": modes,
            "fans": has.contains("rotationSpeed") ? ["low", "medium", "high"] : [],
            "swing": has.contains("swing"), "sleep": false, "eco": false,
        ]
    }

    public static func acWrites(_ patch: [String: Any], state: [String: Any], kind: Kind, has: Set<String>,
                                limits: [String: (Double, Double)] = [:]) -> [(String, Any)] {
        var out: [(String, Any)] = []
        func clamp(_ name: String, _ value: Double) -> Double {
            guard let (lo, hi) = limits[name] else { return value }
            return max(lo, min(hi, value))
        }
        let mode = (patch["mode"] as? String) ?? (state["mode"] as? String) ?? "cool"
        if kind == .thermostat {
            if patch["on"] as? Bool == false { return [("targetHeatingCooling", 0)] }
            if patch["on"] as? Bool == true || patch["mode"] != nil,
               let value = thermostatModes.first(where: { $0.value == mode })?.key {
                out.append(("targetHeatingCooling", value))
            }
            if let t = patch["target"] as? Double { out.append(("targetTemperature", clamp("targetTemperature", t))) }
            return out
        }
        if let on = patch["on"] as? Bool { out.append(("active", on ? 1 : 0)) }
        if patch["mode"] != nil, let value = heaterCoolerModes.first(where: { $0.value == mode })?.key {
            out.append(("targetState", value))
        }
        if let t = (patch["target"] as? Double) ?? (patch["mode"] != nil ? state["target"] as? Double : nil) {
            switch mode {
            case "heat": out.append(("heatingThreshold", clamp("heatingThreshold", t)))
            case "auto":
                if has.contains("heatingThreshold") { out.append(("heatingThreshold", clamp("heatingThreshold", t - 1))) }
                if has.contains("coolingThreshold") { out.append(("coolingThreshold", clamp("coolingThreshold", t + 1))) }
            default: out.append(("coolingThreshold", clamp("coolingThreshold", t)))
            }
        }
        if let fan = patch["fan"] as? String, has.contains("rotationSpeed") {
            let speed: Double = ["low": 33, "medium": 66, "high": 100, "turbo": 100][fan] ?? 66
            out.append(("rotationSpeed", clamp("rotationSpeed", speed)))
        }
        if let swing = patch["swing"] as? String, has.contains("swing") { out.append(("swing", swing == "off" ? 0 : 1)) }
        return out
    }

    // MARK: - TVs

    /// RemoteKey values for the panel's keys. Home is Exit (most TV plugins send it as their
    /// home button); there is no menu key.
    public static let remoteKeys: [String: Int] = [
        "rewind": 0, "forward": 1, "next": 2, "previous": 3, "up": 4, "down": 5, "left": 6, "right": 7,
        "ok": 8, "back": 9, "home": 10, "playpause": 11, "info": 15,
    ]

    /// The part of a TV accessory a value belongs to.
    public enum TVPart { case television, speaker }

    /// An input as the panel lists it, from an Input Source service's values; nil for one the
    /// user hid or that is not configured. `name`: the service's own name, when ConfiguredName is empty.
    public static func tvInput(_ v: [String: Any], name: String? = nil) -> [String: String]? {
        guard let id = v.double("identifier") else { return nil }
        if let configured = v.double("isConfigured"), configured != 1 { return nil }
        if let hidden = v.double("currentVisibilityState"), hidden != 0 { return nil }
        let label = (v["configuredName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name ?? "Input \(Int(id))"
        return ["id": String(Int(id)), "name": label]
    }

    /// `tv`: the Television service's values; `speaker`: its Television Speaker's, if it has one.
    public static func tvState(_ tv: [String: Any], speaker: [String: Any]?) -> [String: Any] {
        var out: [String: Any] = [:]
        if let active = tv.double("active") ?? (tv["active"] as? Bool).map({ $0 ? 1 : 0 }) { out["on"] = active == 1 }
        if let input = tv.double("activeIdentifier") { out["source"] = String(Int(input)) }
        if let speaker {
            if let volume = speaker.double("volume") { out["volume"] = Int(max(0, min(100, volume)).rounded()) }
            if let mute = speaker["mute"] as? Bool ?? speaker.double("mute").map({ $0 != 0 }) { out["muted"] = mute }
        }
        return out
    }

    /// `has`: the Television's characteristics; `speakerHas`: its speaker's (nil without one).
    public static func tvFeatures(has: Set<String>, speakerHas: Set<String>?, speaker: [String: Any] = [:],
                                  inputs: [[String: String]]) -> [String: Any] {
        let speakerHas = speakerHas ?? []
        // A Volume characteristic can be set (plugins often leave VolumeControlType at relative
        // while having one); without it, only the selector's up and down.
        let level = speakerHas.contains("volume") && speaker.double("volumeControlType") != 0
        let volume = level ? "level" : speakerHas.contains("volumeSelector") ? "steps" : "none"
        var keys: [String] = []
        for key in TVVocabulary.keys {
            switch key {
            case "volumeUp", "volumeDown": if volume != "none" { keys.append(key) }
            case "mute": if speakerHas.contains("mute") { keys.append(key) }
            case "power": if has.contains("active") { keys.append(key) }
            case "settings": if has.contains("powerModeSelection") { keys.append(key) }
            default: if has.contains("remoteKey"), remoteKeys[key] != nil { keys.append(key) }
            }
        }
        return [
            "power": has.contains("active"), "volume": volume, "mute": speakerHas.contains("mute"),
            "keys": keys, "apps": [[String: String]](), "sources": inputs, "text": false,
        ]
    }

    /// The characteristic writes for a change to a TV, in order, each with the part it goes to.
    /// `inputs` as `tvInput` lists them (an app is picked by its input's name).
    public static func tvWrites(_ patch: [String: Any], state: [String: Any], has: Set<String>, speakerHas: Set<String>?,
                                inputs: [[String: String]] = []) -> [(TVPart, String, Any)] {
        let speakerHas = speakerHas ?? []
        var out: [(TVPart, String, Any)] = []
        func step(up: Bool) {
            if speakerHas.contains("volumeSelector") {
                out.append((.speaker, "volumeSelector", up ? 0 : 1))
            } else if speakerHas.contains("volume"), let current = state.double("volume") {
                out.append((.speaker, "volume", Int(max(0, min(100, current + (up ? 5 : -5))))))
            }
        }
        if let on = patch["on"] as? Bool { out.append((.television, "active", on ? 1 : 0)) }
        if let source = patch["source"] as? String, let id = Int(source) { out.append((.television, "activeIdentifier", id)) }
        if let app = patch["app"] as? String {
            let name = TVVocabulary.appName(app)
            if let input = inputs.first(where: { $0["id"] == app })
                ?? inputs.first(where: { ($0["name"] ?? "").caseInsensitiveCompare(app) == .orderedSame
                    || ($0["name"] ?? "").caseInsensitiveCompare(name) == .orderedSame }),
               let id = input["id"].flatMap(Int.init) {
                out.append((.television, "activeIdentifier", id))
            }
        }
        if let volume = patch["volume"] as? NSNumber {
            let level = max(0, min(100, volume.doubleValue))
            if speakerHas.contains("volume") {
                out.append((.speaker, "volume", Int(level.rounded())))
            } else if let current = state.double("volume"), level != current {
                step(up: level > current)
            }
        }
        if let muted = patch["muted"] as? Bool, speakerHas.contains("mute") { out.append((.speaker, "mute", muted)) }
        if let key = patch["key"] as? String {
            switch key {
            case "volumeUp": step(up: true)
            case "volumeDown": step(up: false)
            case "mute": if speakerHas.contains("mute") { out.append((.speaker, "mute", !(state["muted"] as? Bool ?? false))) }
            case "power": out.append((.television, "active", state["on"] as? Bool == true ? 0 : 1))
            case "settings": if has.contains("powerModeSelection") { out.append((.television, "powerModeSelection", 0)) }
            default: if has.contains("remoteKey"), let value = remoteKeys[key] { out.append((.television, "remoteKey", value)) }
            }
        }
        return out
    }
}
