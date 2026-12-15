import Foundation

/// A smart home platform the plan's lamps and ACs can be linked to, besides Smart Life:
/// Home Assistant, Philips Hue, Apple Home. Each one speaks the panel's own vocabulary —
/// a light is `on` / `brightness` 0…1 / `temp` in kelvin / `color` "#rrggbb", an AC is
/// `on` / `target` / `mode` / `fan` / … — so the hub and the UI never see what is underneath.
@MainActor
public protocol DeviceService: AnyObject {
    /// "homeassistant", "hue", "homekit": what a plan's `link.service` says.
    var id: String { get }
    var title: String { get }
    var isConnected: Bool { get }
    /// What the editor may show about the connection. Never a token or key.
    var info: [String: Any] { get }
    /// Called when the platform says something changed (a lamp switched from its own app),
    /// so the hub can read the linked devices again without waiting for the next poll.
    var onChange: (() -> Void)? { get set }

    /// Every device the platform offers, as `ServiceDevice.dictionary`.
    func devices() async throws -> [ServiceDevice]
    /// The current state of the given devices. Devices the platform does not know are left out.
    func read(_ ids: Set<String>) async throws -> [String: DeviceReading]
    /// Applies a change made in the panel. `state` is the whole new state, for platforms
    /// that need more than the changed fields (a colour needs the brightness too).
    func send(kind: DeviceKind, id: String, patch: [String: Any], state: [String: Any]) async throws
    /// The devices linked in the plan, whose changes should reach `onChange`.
    func watch(_ ids: Set<String>)
    /// False for a catalog this device cannot act on (Apple Home on the Mac).
    var controlsDevices: Bool { get }
    /// Forgets the connection and its credentials.
    func disconnect()
}

public extension DeviceService {
    func watch(_ ids: Set<String>) {}
    var controlsDevices: Bool { true }
}

public enum DeviceKind: String {
    case light, ac, sensor, camera, vacuum, tv

    /// A lamp the panel shows as on, given a new brightness or colour, is switched on as well:
    /// the real one may be off (switched off elsewhere since the last read), and some
    /// platforms ignore a colour sent to a lamp that is off.
    static func withPower(_ patch: [String: Any], state: [String: Any]) -> [String: Any] {
        guard patch["on"] == nil, state["on"] as? Bool == true,
              ["brightness", "temp", "color"].contains(where: { patch[$0] != nil }) else { return patch }
        return patch.merging(["on": true]) { a, _ in a }
    }
}

/// One device as the editor lists it.
public struct ServiceDevice {
    public var id: String
    public var name: String
    public var kind: DeviceKind
    public var room: String?
    public var online = true
    /// For lights: which of "brightness", "temp", "color" it supports.
    public var capabilities: [String] = []
    /// For ACs: the set-point range it accepts.
    public var range: (min: Double, max: Double)?
    /// A short technical description ("light · color_temp, hs").
    public var detail = ""

    public init(id: String, name: String, kind: DeviceKind, room: String? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.room = room
    }

    public func dictionary(service: String) -> [String: Any] {
        var out: [String: Any] = ["service": service, "id": id, "name": name, "kind": kind.rawValue,
                                  "online": online, "capabilities": capabilities, "detail": detail]
        if let room { out["room"] = room }
        if let range { out["min"] = range.min; out["max"] = range.max }
        return out
    }
}

/// What one device reports, in the panel's terms.
public struct DeviceReading {
    public var light: [String: Any]?
    public var ac: [String: Any]?
    /// What an AC can do: `modes`, `fans`, `swing`, `sleep`, `eco` (see the store's acFeatures).
    public var features: [String: Any]?
    /// A temperature sensor's reading in °C.
    public var temperature: Double?
    /// A camera's switches in the panel's terms: `on` (false is privacy mode), `motion`, `record`,
    /// `night` ("auto", "on", "off"), `flip`, `led`.
    public var camera: [String: Any]?
    /// What a camera can do: `privacy`, `motion`, `record`, `night`, `flip`, `led`, `ptz`, `snapshot`.
    public var cameraFeatures: [String: Any]?
    /// A robot vacuum in the panel's terms (see `VacuumVocabulary`): `status`, `battery` 0…100,
    /// `fan`, `mop`, `area` (m² of the current or last clean), `time` (its minutes), `error`.
    public var vacuum: [String: Any]?
    /// What a robot vacuum can do: `fans` and `mops` (the panel's names it accepts, in order),
    /// `locate`, `stop`, `rooms` ([{"id", "name"}] it can be sent to clean one by one).
    public var vacuumFeatures: [String: Any]?
    /// A TV in the panel's terms (see `TVVocabulary`): `on`, `volume` 0…100, `muted`, `app`,
    /// `appId`, `source`, `playing`, `title`.
    public var tv: [String: Any]?
    /// What a TV can do (see `TVVocabulary.features`).
    public var tvFeatures: [String: Any]?
    public var online = true

    public init(light: [String: Any]? = nil, ac: [String: Any]? = nil, features: [String: Any]? = nil,
                temperature: Double? = nil, camera: [String: Any]? = nil, cameraFeatures: [String: Any]? = nil,
                vacuum: [String: Any]? = nil, vacuumFeatures: [String: Any]? = nil,
                tv: [String: Any]? = nil, tvFeatures: [String: Any]? = nil, online: Bool = true) {
        self.light = light
        self.ac = ac
        self.features = features
        self.temperature = temperature
        self.camera = camera
        self.cameraFeatures = cameraFeatures
        self.vacuum = vacuum
        self.vacuumFeatures = vacuumFeatures
        self.tv = tv
        self.tvFeatures = tvFeatures
        self.online = online
    }
}

/// Where a camera's live picture can be played from: an address the page loads itself.
public struct CameraStream {
    /// "hls" (a playlist for a <video>), "mjpeg" or "jpeg".
    public var kind: String
    public var url: String

    public init(kind: String, url: String) {
        self.kind = kind
        self.url = url
    }

    public var dictionary: [String: Any] { ["kind": kind, "url": url] }
}

/// A platform whose devices include cameras (Home Assistant). Snapshots come back as JPEG.
@MainActor
public protocol CameraSource: AnyObject {
    func cameraSnapshot(_ id: String) async throws -> Data
    /// A live stream the page can play, or nil when the camera has none.
    func cameraStream(_ id: String) async throws -> CameraStream?
}

public struct ServiceFailure: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

// MARK: - Colour

/// Conversions between the panel's "#rrggbb" and what the platforms take.
public enum ColorMath {
    public static func rgb(_ hex: String) -> (r: Double, g: Double, b: Double)? {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        return (Double((v >> 16) & 0xFF) / 255, Double((v >> 8) & 0xFF) / 255, Double(v & 0xFF) / 255)
    }

    public static func hex(r: Double, g: Double, b: Double) -> String {
        func byte(_ v: Double) -> Int { Int((max(0, min(1, v)) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", byte(r), byte(g), byte(b))
    }

    /// Hue in degrees 0…360, saturation and value 0…1.
    public static func hsv(_ hex: String) -> (h: Double, s: Double, v: Double)? {
        guard let (r, g, b) = rgb(hex) else { return nil }
        let hi = max(r, g, b), lo = min(r, g, b), d = hi - lo
        var h = 0.0
        if d > 0 {
            if hi == r { h = 60 * ((g - b) / d).truncatingRemainder(dividingBy: 6) }
            else if hi == g { h = 60 * ((b - r) / d + 2) }
            else { h = 60 * ((r - g) / d + 4) }
        }
        if h < 0 { h += 360 }
        return (h, hi == 0 ? 0 : d / hi, hi)
    }

    /// The colour of a hue and saturation at full value, as the panel shows it.
    public static func hex(hue: Double, saturation: Double) -> String {
        let h = (hue.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 60
        let s = max(0, min(1, saturation))
        let c = s, x = c * (1 - abs(h.truncatingRemainder(dividingBy: 2) - 1)), m = 1 - c
        let (r, g, b): (Double, Double, Double)
        switch Int(h) {
        case 0: (r, g, b) = (c, x, 0)
        case 1: (r, g, b) = (x, c, 0)
        case 2: (r, g, b) = (0, c, x)
        case 3: (r, g, b) = (0, x, c)
        case 4: (r, g, b) = (x, 0, c)
        default: (r, g, b) = (c, 0, x)
        }
        return hex(r: r + m, g: g + m, b: b + m)
    }

    /// CIE 1931 xy of an sRGB colour (Philips' "wide gamut" conversion).
    public static func xy(_ hex: String) -> (x: Double, y: Double)? {
        guard let (r, g, b) = rgb(hex) else { return nil }
        func linear(_ c: Double) -> Double { c > 0.04045 ? pow((c + 0.055) / 1.055, 2.4) : c / 12.92 }
        let (lr, lg, lb) = (linear(r), linear(g), linear(b))
        let X = lr * 0.4124 + lg * 0.3576 + lb * 0.1805
        let Y = lr * 0.2126 + lg * 0.7152 + lb * 0.0722
        let Z = lr * 0.0193 + lg * 0.1192 + lb * 0.9505
        let sum = X + Y + Z
        guard sum > 0 else { return (0.3127, 0.3290) } // black: the white point
        return ((X / sum * 10000).rounded() / 10000, (Y / sum * 10000).rounded() / 10000)
    }

    /// The sRGB colour of an xy chromaticity at full brightness.
    public static func hex(x: Double, y: Double) -> String {
        guard y > 0 else { return "#ffffff" }
        let Y = 1.0, X = Y / y * x, Z = Y / y * (1 - x - y)
        var r = X * 3.2406 - Y * 1.5372 - Z * 0.4986
        var g = -X * 0.9689 + Y * 1.8758 + Z * 0.0415
        var b = X * 0.0557 - Y * 0.2040 + Z * 1.0570
        let top = max(r, g, b, 1e-9)
        (r, g, b) = (max(0, r / top), max(0, g / top), max(0, b / top))
        func gamma(_ c: Double) -> Double { c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055 }
        return hex(r: gamma(r), g: gamma(g), b: gamma(b))
    }

    /// Kelvin ↔ mired (what Hue and HomeKit use for white temperature).
    public static func mired(kelvin: Double) -> Double { 1_000_000 / max(1000, kelvin) }
    public static func kelvin(mired: Double) -> Double { 1_000_000 / max(1, mired) }
}

// MARK: - Robot vacuum vocabulary

/// The panel's words for a robot vacuum, whatever platform it is on.
///
/// State (`DeviceReading.vacuum`): `status` is one of `statuses`; `battery` 0…100; `fan` one of
/// `fans`; `mop` one of `mops` (for a vacuum that mops); `area` in m² and `time` in minutes of
/// the clean under way or the last one; `error` a short text while `status` is "error".
///
/// Commands (`send(kind: .vacuum, …)`, patch): `action` is one of `actions`; "clean" with
/// `rooms` (the platform's own room ids from `vacuumFeatures.rooms`) cleans only those; `fan`
/// or `mop` set the suction power or the water flow, alone or with an action.
public enum VacuumVocabulary {
    public static let statuses = ["docked", "charging", "cleaning", "returning", "paused", "idle", "error"]
    public static let fans = ["quiet", "balanced", "turbo", "max"]
    public static let mops = ["off", "low", "medium", "high"]
    public static let actions = ["clean", "pause", "stop", "dock", "locate"]

    /// Maps whatever a platform calls a suction power onto the panel's four.
    public static func fan(_ name: String) -> String? {
        let n = name.lowercased()
        if ["max", "strong", "boost", "full", "power", "turbo+"].contains(where: n.contains) { return "max" }
        if n.contains("turbo") || n.contains("high") { return "turbo" }
        if ["balanced", "standard", "normal", "medium", "auto", "middle", "smart"].contains(where: n.contains) { return "balanced" }
        if ["quiet", "silent", "gentle", "low", "eco", "min"].contains(where: n.contains) { return "quiet" }
        return nil
    }

    /// For each panel suction power, the platform's own name for it (the first one that maps).
    public static func fanTable(_ names: [String]) -> [String: String] {
        var out: [String: String] = [:]
        for name in names where !["off", "custom"].contains(name.lowercased()) {
            if let p = fan(name), out[p] == nil { out[p] = name }
        }
        return out
    }
}

// MARK: - TV vocabulary

/// The panel's words for a TV, whatever it is (Android TV, Apple TV, Samsung, LG, Roku, Home Assistant…).
///
/// State (`DeviceReading.tv`): `on`; `volume` 0…100 and `muted` when the TV says; `app` the name
/// of what is on screen ("YouTube") and `appId` the platform's own id for it (a package, an app
/// id); `source` the input in use (an id from `sources`); `playing` "playing", "paused" or
/// "idle" when known; `title` what is playing, when known.
///
/// Features (`DeviceReading.tvFeatures`): `power` (it can be switched on from here, not only
/// off), `volume` "level" (a 0…100 level can be set), "steps" (only up and down) or "none";
/// `mute`; `keys` (the panel keys it takes, from `keys`); `apps` and `sources`, each
/// [{"id", "name"}]; `text` (it takes typed text).
///
/// Commands (`send(kind: .tv, …)`, patch): `on`; `volume` 0…100; `muted`; `key` one of `keys`;
/// `app` an id from `apps` (or a link the platform opens); `source` an id from `sources`;
/// `text` typed into the field on screen.
public enum TVVocabulary {
    public static let keys = [
        "up", "down", "left", "right", "ok", "back", "home", "menu", "info", "guide", "settings", "input",
        "playpause", "play", "pause", "stop", "next", "previous", "rewind", "forward",
        "volumeUp", "volumeDown", "mute", "channelUp", "channelDown", "power",
        "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
    ]
    /// The keys every remote has: what a TV that does not say otherwise is offered.
    public static let basicKeys = ["up", "down", "left", "right", "ok", "back", "home", "menu",
                                   "playpause", "volumeUp", "volumeDown", "mute"]
    public static let playing = ["playing", "paused", "idle"]

    /// A friendly name for an Android package or a similar app id, for the apps the panel offers
    /// and the ones a TV reports by id only.
    public static func appName(_ id: String) -> String {
        if let known = knownApps.first(where: { $0.ids.contains(id) }) { return known.name }
        let last = id.split(separator: ".").last.map(String.init) ?? id
        return last.prefix(1).uppercased() + last.dropFirst()
    }

    /// Apps a TV is likely to have, with their Android TV package and the ids other platforms use.
    public static let knownApps: [(name: String, ids: [String])] = [
        ("YouTube", ["com.google.android.youtube.tv", "com.google.android.youtube.tvkids", "youtube.leanback.v4", "837", "111299001912", "233637DE", "com.google.ios.youtube", "com.google.ios.youtubekids"]),
        ("Netflix", ["com.netflix.ninja", "netflix", "12", "3201907018807", "CA5E8412", "com.netflix.Netflix"]),
        ("Prime Video", ["com.amazon.amazonvideo.livingroom", "amazon", "13", "3201910019365", "com.amazon.aiv.AIVApp"]),
        ("Disney+", ["com.disney.disneyplus", "291097", "3201901017640"]),
        ("Apple TV", ["com.apple.atve.androidtv.appletv", "com.apple.appletv", "551012", "3201807016597", "com.apple.TVWatchList", "com.apple.TVMovies", "com.apple.TVShows"]),
        ("Apple Music", ["com.apple.TVMusic"]),
        ("Spotify", ["com.spotify.tv.android", "spotify-beehive", "22297", "3201606009684", "CC32E753", "com.spotify.client"]),
        ("Twitch", ["tv.twitch.android.app", "tv.twitch.android.viewer", "50539", "tv.twitch"]),
        ("Plex", ["com.plexapp.android", "cdm.plex", "13535", "3201512006963", "com.plexapp.plex"]),
        ("Kodi", ["org.xbmc.kodi"]),
        ("VLC", ["org.videolan.vlc", "org.videolan.vlc-ios"]),
        ("Infuse", ["com.firecore.infuse", "com.firecore.infuse.pro"]),
        ("Max", ["com.wbd.stream", "com.hbo.hbonow", "61322"]),
        ("YouTube Music", ["com.google.android.youtube.tvmusic"]),
        ("Kinopoisk", ["ru.kinopoisk.tv", "ru.kinopoisk", "ru.kinopoisk.appletv"]),
        ("Okko", ["ru.more.play", "tv.okko.androidtv", "com.okko.appletv"]),
        ("Ivi", ["ru.ivi.client"]),
        ("Wink", ["ru.rt.video.app.tv"]),
        ("VK Video", ["com.vk.tv", "com.vk.vkvideo"]),
        ("Google TV", ["com.google.android.tvlauncher", "com.google.android.apps.tv.launcherx"]),
        ("Home", ["com.google.android.leanbacklauncher", "com.mitv.tvhome", "com.tcl.home", "com.apple.HeadBoard"]),
        ("Live TV", ["com.google.android.tv", "com.android.tv", "com.tcl.tvinput", "com.tcl.tv", "com.mitv.livetv"]),
        ("Settings", ["com.android.tv.settings", "com.android.settings", "com.apple.TVSettings"]),
        ("Play Store", ["com.android.vending"]),
        ("App Store", ["com.apple.TVAppStore"]),
        ("Photos", ["com.apple.TVPhotos"]),
        ("Podcasts", ["com.apple.Podcasts", "com.apple.podcasts"]),
        ("Fitness+", ["com.apple.Fitness"]),
        ("Arcade", ["com.apple.Arcade"]),
    ]

    /// The apps the panel offers on an Android TV, which cannot list its own: the common ones.
    public static let androidTVApps: [[String: String]] = [
        ("YouTube", "com.google.android.youtube.tv"), ("Netflix", "com.netflix.ninja"),
        ("Prime Video", "com.amazon.amazonvideo.livingroom"), ("Disney+", "com.disney.disneyplus"),
        ("Apple TV", "com.apple.atve.androidtv.appletv"), ("Max", "com.wbd.stream"),
        ("Spotify", "com.spotify.tv.android"), ("YouTube Music", "com.google.android.youtube.tvmusic"),
        ("Twitch", "tv.twitch.android.app"), ("Plex", "com.plexapp.android"), ("Kodi", "org.xbmc.kodi"),
        ("Kinopoisk", "ru.kinopoisk.tv"), ("Okko", "ru.more.play"), ("Wink", "ru.rt.video.app.tv"),
        ("VK Video", "com.vk.tv"), ("Play Store", "com.android.vending"),
    ].map { ["id": $0.1, "name": $0.0] }
}

// MARK: - Air conditioner vocabulary

/// Maps whatever a platform calls its fan speeds onto the panel's five.
enum FanNames {
    static func panel(_ name: String) -> String? {
        let n = name.lowercased()
        if ["turbo", "max", "strong", "highest", "powerful", "boost", "very high"].contains(where: n.contains) { return "turbo" }
        if n.contains("high") { return "high" }
        if n.contains("med") || n.contains("mid") { return "medium" }
        if n.contains("low") || n.contains("quiet") || n.contains("silent") { return "low" }
        if n.contains("auto") { return "auto" }
        return nil
    }

    /// For each panel fan speed, the platform's own name for it (the first one that maps).
    static func table(_ names: [String]) -> [String: String] {
        var out: [String: String] = [:]
        for name in names where name.lowercased() != "off" {
            if let p = panel(name), out[p] == nil { out[p] = name }
        }
        return out
    }

    static let order = ["auto", "low", "medium", "high", "turbo"]
}

extension Dictionary where Key == String, Value == Any {
    func double(_ key: String) -> Double? {
        if let v = self[key] as? Double { return v }
        if let v = self[key] as? Int { return Double(v) }
        if let v = self[key] as? NSNumber { return v.doubleValue }
        if let v = self[key] as? String { return Double(v) }
        return nil
    }
}
