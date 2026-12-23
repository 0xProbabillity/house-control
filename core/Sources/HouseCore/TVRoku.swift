import Foundation

/// One element of a small XML document, as Roku's ECP and UPnP answers are read.
struct TVXMLElement: Equatable {
    /// The name without its namespace prefix ("GetVolumeResponse", not "u:GetVolumeResponse").
    var name: String
    var attributes: [String: String]
    var text: String
    /// 0 for the root.
    var depth: Int
}

/// Reads a small XML document into its elements, in document order.
enum TVXML {
    static func elements(_ data: Data) -> [TVXMLElement]? {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse() else { return nil }
        return reader.out
    }

    /// The text of each element that has no children, by name (the first of each name).
    static func values(_ data: Data) -> [String: String] {
        var out: [String: String] = [:]
        for element in elements(data) ?? [] where out[element.name] == nil && !element.text.isEmpty {
            out[element.name] = element.text
        }
        return out
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var out: [TVXMLElement] = []
        private var open: [Int] = [] // indexes into `out` of the elements not yet ended

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
            out.append(TVXMLElement(name: name, attributes: attributeDict, text: "", depth: open.count))
            open.append(out.count - 1)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard let current = open.last else { return }
            out[current].text += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            guard let current = open.popLast() else { return }
            out[current].text = out[current].text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

/// Roku players and Roku TVs, through Roku's External Control Protocol: plain HTTP on port
/// 8060, no pairing. Everything a Roku remote does is a key press; apps and a Roku TV's inputs
/// are "launched". It says whether it is on, which app is in front and whether it plays, but
/// not its volume, so volume is up and down only.
@MainActor
final class RokuTVDriver: TVDriver {
    var onChange: (() -> Void)?
    private let record: TVRecord
    /// The installed apps and (on a Roku TV) inputs, read once.
    private var apps: [[String: String]]?
    private var sources: [[String: String]]?
    private var isTV = false
    /// What the media player said last, so "play" and "pause" do not toggle the wrong way.
    private var playing: String?

    init(record: TVRecord) {
        self.record = record
    }

    private var port: Int { record.port ?? 8060 }
    private var base: String { TVNet.base(record.host, port) }

    /// Roku's names for the panel's keys. Play and pause are the same key on a Roku.
    static let keys: [String: String] = [
        "up": "Up", "down": "Down", "left": "Left", "right": "Right", "ok": "Select", "back": "Back",
        "home": "Home", "info": "Info", "menu": "Info", "playpause": "Play", "play": "Play", "pause": "Play",
        "rewind": "Rev", "forward": "Fwd", "next": "Fwd", "previous": "Rev", "volumeUp": "VolumeUp",
        "volumeDown": "VolumeDown", "mute": "VolumeMute", "channelUp": "ChannelUp", "channelDown": "ChannelDown",
        "power": "Power",
    ]

    // MARK: - Reading Roku's answers

    /// `/query/device-info` as name → text; nil when it is not a Roku's answer.
    nonisolated static func deviceInfo(_ data: Data) -> [String: String]? {
        guard let elements = TVXML.elements(data), elements.first?.name == "device-info" else { return nil }
        var out: [String: String] = [:]
        for element in elements where element.depth == 1 { out[element.name] = element.text }
        return out
    }

    nonisolated static func deviceInfo(host: String, port: Int, timeout: TimeInterval) async throws -> [String: String] {
        let (data, status) = try await TVNet.fetch(TVNet.base(host, port) + "/query/device-info", timeout: timeout)
        guard status == 200, let info = deviceInfo(data) else { throw ServiceFailure("No Roku answered at \(host)") }
        return info
    }

    /// The name the owner gave the Roku, or its model's.
    nonisolated static func name(_ info: [String: String]) -> String? {
        for key in ["user-device-name", "friendly-device-name", "default-device-name", "model-name"] {
            if let value = info[key], !value.isEmpty { return value }
        }
        return nil
    }

    /// `/query/active-app`: the app in front (the home screen has no id).
    static func activeApp(_ data: Data) -> (id: String?, name: String)? {
        guard let app = TVXML.elements(data)?.first(where: { $0.name == "app" }) else { return nil }
        return (app.attributes["id"], app.text)
    }

    /// `/query/apps`: every installed app and, on a Roku TV, every input ("tvin").
    static func apps(_ data: Data) -> [(id: String, name: String, type: String)] {
        (TVXML.elements(data) ?? []).compactMap { element in
            guard element.name == "app", let id = element.attributes["id"] else { return nil }
            return (id, element.text, element.attributes["type"] ?? "appl")
        }
    }

    /// `/query/media-player`'s state in the panel's words.
    static func playing(_ data: Data) -> String? {
        guard let player = TVXML.elements(data)?.first(where: { $0.name == "player" }),
              let state = player.attributes["state"] else { return nil }
        switch state {
        case "play", "buffer", "startup", "open": return "playing"
        case "pause": return "paused"
        case "close", "stop", "none": return "idle"
        default: return nil
        }
    }

    // MARK: - Pairing

    static func probe(_ record: TVRecord) async throws -> TVRecord {
        let info = try await deviceInfo(host: record.host, port: record.port ?? 8060, timeout: 4)
        var out = record
        if out.name.isEmpty || out.name == TVService.kindTitle("roku"), let name = name(info) { out.name = name }
        out.model = info["model-name"] ?? out.model
        out.maker = info["vendor-name"].flatMap { $0.isEmpty ? nil : $0 } ?? "Roku"
        // A Roku TV with fast start wakes by Wake-on-LAN when ECP itself sleeps.
        for key in ["ethernet-mac", "wifi-mac"] {
            if let mac = info[key], WakeOnLAN.packet(mac: mac) != nil, mac != "00:00:00:00:00:00" {
                out.mac = out.mac ?? mac
                break
            }
        }
        return out
    }

    // MARK: - TVDriver

    func read() async throws -> DeviceReading {
        let info = try await Self.deviceInfo(host: record.host, port: port, timeout: 3)
        isTV = info["is-tv"] == "true"
        // A Roku TV in standby says "Ready" or "DisplayOff"; a player is always "PowerOn".
        let on = (info["power-mode"] ?? "PowerOn") == "PowerOn"
        var tv: [String: Any] = ["on": on]
        if on {
            if let data = await TVNet.get(base + "/query/active-app", timeout: 3),
               let app = Self.activeApp(data) {
                if let id = app.id {
                    tv["appId"] = id
                    tv["app"] = app.name
                    if id.hasPrefix("tvinput.") { tv["source"] = id }
                } else {
                    tv["app"] = "Home"
                }
            }
            if let data = await TVNet.get(base + "/query/media-player", timeout: 3) {
                playing = Self.playing(data)
                if let playing { tv["playing"] = playing }
            }
        }
        if apps == nil, let data = await TVNet.get(base + "/query/apps", timeout: 3) {
            let all = Self.apps(data)
            apps = all.filter { $0.type != "tvin" }.map { ["id": $0.id, "name": $0.name] }
            sources = all.filter { $0.type == "tvin" }.map { ["id": $0.id, "name": $0.name] }
        }
        var keys = TVVocabulary.keys.filter { Self.keys[$0] != nil }
        if !isTV { keys.removeAll { ["channelUp", "channelDown"].contains($0) } }
        var features: [String: Any] = ["power": true, "volume": "steps", "mute": false, "keys": keys, "text": true]
        if let apps { features["apps"] = apps }
        if isTV, let sources, !sources.isEmpty { features["sources"] = sources }
        return DeviceReading(tv: tv, tvFeatures: features)
    }

    func send(_ patch: [String: Any]) async throws {
        if let on = patch["on"] as? Bool {
            try await press(on ? "PowerOn" : "PowerOff")
        }
        if patch["volume"] != nil {
            throw ServiceFailure("A Roku takes volume up and down only")
        }
        if patch["muted"] != nil {
            try await press("VolumeMute")
        }
        if let key = patch["key"] as? String {
            guard let code = Self.keys[key] else { throw ServiceFailure("A Roku has no \(key) key") }
            // Play and pause share one key: skip it when it would do the opposite.
            if key == "play", playing == "playing" { return }
            if key == "pause", playing != "playing" { return }
            try await press(code)
            if code == "Play" { playing = playing == "playing" ? "paused" : "playing" }
        }
        if let app = patch["app"] as? String, !app.isEmpty {
            try await post("/launch/" + Self.pathPart(app))
        }
        if let source = patch["source"] as? String, !source.isEmpty {
            try await post("/launch/" + Self.pathPart(source))
        }
        if let text = patch["text"] as? String {
            for character in text {
                try await press("Lit_" + Self.pathPart(String(character)))
            }
        }
    }

    func close() {}

    // MARK: - Commands

    static func pathPart(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text
    }

    private func press(_ key: String) async throws {
        try await post("/keypress/" + key)
    }

    private func post(_ path: String) async throws {
        let (_, status) = try await TVNet.fetch(base + path, method: "POST", body: Data(), timeout: 4)
        if status == 403 {
            throw ServiceFailure("The Roku refuses remote control: turn on Settings › System › Advanced system settings › Control by mobile apps")
        }
        guard (200..<300).contains(status) else { throw ServiceFailure("The Roku turned the command down (\(status))") }
    }
}
