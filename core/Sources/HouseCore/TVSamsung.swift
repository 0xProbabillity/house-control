import Foundation

/// Samsung's Tizen TVs (2016 on), through the remote-control channel their own phone app uses:
/// a WebSocket on port 8002 (TLS, the TV's self-signed certificate) or 8001 on older sets. The
/// first time, the TV asks the owner to allow "House Control" and hands back a token that lets
/// it in without asking again. Keys go through that socket; whether the TV is on and what it is
/// comes from its REST device info on 8001; the volume level, when the TV offers it, from UPnP's
/// RenderingControl on 9197. Tizen does not say which app is in front.
@MainActor
final class SamsungTVDriver: TVDriver {
    var onChange: (() -> Void)?
    private var record: TVRecord
    private let save: (TVRecord) -> Void
    private var socket: TVWebSocket?
    private var reader: Task<Void, Never>?
    /// Whether UPnP answered the last time it was asked: a level can be set, not just steps.
    private var upnpWorks = false
    /// Tizen has separate play and pause keys; this is which one "playpause" sends next.
    private var paused = false

    init(record: TVRecord, save: @escaping (TVRecord) -> Void) {
        self.record = record
        self.save = save
    }

    /// The name the TV shows when asking to allow House Control.
    static let clientName = "House Control"

    /// Samsung's key codes for every key of the panel.
    static let keyCodes: [String: String] = [
        "up": "KEY_UP", "down": "KEY_DOWN", "left": "KEY_LEFT", "right": "KEY_RIGHT", "ok": "KEY_ENTER",
        "back": "KEY_RETURN", "home": "KEY_HOME", "menu": "KEY_MENU", "info": "KEY_INFO", "guide": "KEY_GUIDE",
        "settings": "KEY_MENU", "input": "KEY_SOURCE", "playpause": "KEY_PLAY", "play": "KEY_PLAY",
        "pause": "KEY_PAUSE", "stop": "KEY_STOP", "next": "KEY_FF_", "previous": "KEY_REWIND_",
        "rewind": "KEY_REWIND", "forward": "KEY_FF", "volumeUp": "KEY_VOLUP", "volumeDown": "KEY_VOLDOWN",
        "mute": "KEY_MUTE", "channelUp": "KEY_CHUP", "channelDown": "KEY_CHDOWN", "power": "KEY_POWER",
        "0": "KEY_0", "1": "KEY_1", "2": "KEY_2", "3": "KEY_3", "4": "KEY_4",
        "5": "KEY_5", "6": "KEY_6", "7": "KEY_7", "8": "KEY_8", "9": "KEY_9",
    ]

    /// Common Tizen apps: Tizen cannot list what is installed to a remote.
    static let apps: [[String: String]] = [
        ("YouTube", "111299001912"), ("Netflix", "3201907018807"), ("Prime Video", "3201910019365"),
        ("Disney+", "3201901017640"), ("Apple TV", "3201807016597"), ("Spotify", "3201606009684"),
        ("Plex", "3201512006963"),
    ].map { ["id": $0.1, "name": $0.0] }

    // MARK: - Messages

    /// The socket addresses to try, newest first: TLS with the token, then the old plain port.
    static func socketURLs(host: String, token: String?) -> [URL] {
        // Written out by hand: Samsung's own apps send the base64 name as it is, "==" and all.
        let name = "name=" + Data(clientName.utf8).base64EncodedString()
        let path = "/api/v2/channels/samsung.remote.control?"
        var secure = TVNet.base(host, 8002, scheme: "wss") + path + name
        if let token, let escaped = token.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            secure += "&token=" + escaped
        }
        return [secure, TVNet.base(host, 8001, scheme: "ws") + path + name].compactMap { URL(string: $0) }
    }

    static func keyMessage(_ code: String) -> String {
        TVNet.text(["method": "ms.remote.control",
                    "params": ["Cmd": "Click", "DataOfCmd": code, "Option": "false", "TypeOfRemote": "SendRemoteKey"]])
    }

    static func textMessage(_ text: String) -> String {
        TVNet.text(["method": "ms.remote.control",
                    "params": ["Cmd": Data(text.utf8).base64EncodedString(), "DataOfCmd": "base64", "TypeOfRemote": "SendInputString"]])
    }

    static func launchMessage(_ appId: String) -> String {
        TVNet.text(["method": "ms.channel.emit",
                    "params": ["event": "ed.apps.launch", "to": "host", "data": ["appId": appId, "action_type": "DEEP_LINK"]]])
    }

    enum Event: Equatable {
        /// The TV let us in, with a token when it uses them.
        case connected(token: String?)
        /// The owner turned House Control down on the TV.
        case refused
        /// Nobody answered the TV's question.
        case timedOut
        case other
    }

    static func event(_ message: [String: Any]) -> Event {
        switch message["event"] as? String {
        case "ms.channel.connect":
            let data = message["data"] as? [String: Any]
            let token = (data?["token"] as? String) ?? (data?["token"] as? NSNumber)?.stringValue
            return .connected(token: token)
        case "ms.channel.unauthorized": return .refused
        case "ms.channel.timeOut": return .timedOut
        default: return .other
        }
    }

    /// What the TV's REST device info says.
    struct Info: Equatable {
        var name: String?
        var model: String?
        var mac: String?
        /// "on", "standby"…; nil on TVs too old to say (they only answer while on).
        var power: String?
    }

    nonisolated static func info(_ data: Data) -> Info? {
        guard let json = TVNet.json(data), let device = json["device"] as? [String: Any] else { return nil }
        let type = (device["type"] as? String) ?? (json["type"] as? String) ?? ""
        guard type.contains("Samsung") || (device["OS"] as? String) == "Tizen" else { return nil }
        var name = (device["name"] as? String) ?? (json["name"] as? String)
        if let n = name, n.hasPrefix("[TV] ") { name = String(n.dropFirst(5)) }
        let mac = (device["wifiMac"] as? String).flatMap { WakeOnLAN.packet(mac: $0) == nil ? nil : $0 }
        return Info(name: name?.isEmpty == false ? name : nil, model: device["modelName"] as? String, mac: mac,
                    power: (device["PowerState"] as? String)?.lowercased())
    }

    /// The device info, from the plain port or, on sets that only serve it there, the TLS one.
    nonisolated static func info(_ host: String, timeout: TimeInterval) async throws -> Info {
        for base in [TVNet.base(host, 8001), TVNet.base(host, 8002, scheme: "https")] {
            if let data = await TVNet.get(base + "/api/v2/", timeout: timeout), let info = info(data) {
                return info
            }
        }
        throw ServiceFailure("No Samsung TV answered at \(host)")
    }

    static func soap(_ action: String, _ arguments: String) -> Data {
        Data(("<?xml version=\"1.0\" encoding=\"utf-8\"?>"
            + "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">"
            + "<s:Body><u:\(action) xmlns:u=\"urn:schemas-upnp-org:service:RenderingControl:1\">"
            + "<InstanceID>0</InstanceID>\(arguments)</u:\(action)></s:Body></s:Envelope>").utf8)
    }

    // MARK: - The remote channel

    /// Opens the remote channel and waits up to `wait` seconds for the TV to let us in (which,
    /// without a token, takes the owner pressing Allow on the TV).
    private static func connect(_ host: String, token: String?, wait: TimeInterval) async throws -> (TVWebSocket, String?) {
        var failure: Error = ServiceFailure("The Samsung TV did not answer")
        for url in socketURLs(host: host, token: token) {
            let socket: TVWebSocket
            do {
                socket = try await TVWebSocket.open(url, timeout: 4)
            } catch {
                failure = error
                continue
            }
            let started = Date()
            // Closing the socket is what ends a receive that waits too long.
            let timer = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                if !Task.isCancelled { socket.close() }
            }
            defer { timer.cancel() }
            do {
                while true {
                    guard let message = TVNet.json(try await socket.receive()) else { continue }
                    switch event(message) {
                    case .connected(let token):
                        return (socket, token)
                    case .refused:
                        socket.close()
                        throw ServiceFailure("The TV did not allow House Control. Allow it under Settings › General › External Device Manager › Device Connection Manager, then pair again.")
                    case .timedOut:
                        socket.close()
                        throw ServiceFailure("Nobody allowed House Control on the TV in time")
                    case .other:
                        continue
                    }
                }
            } catch let refusal as ServiceFailure {
                throw refusal
            } catch {
                socket.close()
                if Date().timeIntervalSince(started) >= wait - 0.5 {
                    throw ServiceFailure("Nobody allowed House Control on the TV in time")
                }
                failure = error
            }
        }
        throw failure
    }

    private func open() async throws -> TVWebSocket {
        if let socket, socket.isOpen { return socket }
        socket?.close()
        let (fresh, token) = try await Self.connect(record.host, token: record.secrets["token"], wait: 10)
        if let token, token != record.secrets["token"] {
            record.secrets["token"] = token
            save(record)
        }
        socket = fresh
        reader?.cancel()
        // The TV's events are not needed, but reading them is how a dropped socket is noticed.
        reader = Task { @MainActor [weak self] in
            do {
                while true { _ = try await fresh.receive() }
            } catch {
                if self?.socket === fresh { self?.socket = nil }
            }
        }
        return fresh
    }

    /// Sends one message, once more on a fresh socket if the kept one went stale.
    private func post(_ text: String) async throws {
        let reused = socket?.isOpen == true
        do {
            try await open().send(text)
        } catch {
            socket?.close()
            socket = nil
            guard reused, !Task.isCancelled else { throw error }
            try await open().send(text)
        }
    }

    private func press(_ code: String) async throws {
        try await post(Self.keyMessage(code))
    }

    // MARK: - UPnP volume

    private func upnp(_ action: String, _ arguments: String) async throws -> [String: String] {
        let (data, status) = try await TVNet.fetch(
            TVNet.base(record.host, 9197) + "/upnp/control/RenderingControl1", method: "POST", body: Self.soap(action, arguments),
            headers: ["Content-Type": "text/xml; charset=\"utf-8\"",
                      "SOAPACTION": "\"urn:schemas-upnp-org:service:RenderingControl:1#\(action)\""],
            timeout: 2)
        guard status == 200 else { throw ServiceFailure("The TV's UPnP turned \(action) down (\(status))") }
        return TVXML.values(data)
    }

    // MARK: - Pairing

    static func pair(_ record: TVRecord) async throws -> TVRecord {
        var out = record
        out.maker = "Samsung"
        if let info = try? await info(record.host, timeout: 4) {
            if out.name.isEmpty || out.name == TVService.kindTitle("samsung"), let name = info.name { out.name = name }
            out.model = info.model ?? out.model
            out.mac = info.mac ?? out.mac
        }
        let (socket, token) = try await connect(record.host, token: nil, wait: 30)
        socket.close()
        if let token { out.secrets["token"] = token }
        return out
    }

    // MARK: - TVDriver

    func read() async throws -> DeviceReading {
        let info = try await Self.info(record.host, timeout: 3)
        let on = info.power == nil || info.power == "on"
        var tv: [String: Any] = ["on": on]
        if on {
            if let answer = try? await upnp("GetVolume", "<Channel>Master</Channel>"),
               let volume = answer["CurrentVolume"].flatMap({ Int($0) }) {
                upnpWorks = true
                tv["volume"] = max(0, min(100, volume))
                if let mute = try? await upnp("GetMute", "<Channel>Master</Channel>"), let muted = mute["CurrentMute"] {
                    tv["muted"] = muted == "1" || muted.lowercased() == "true"
                }
            } else {
                upnpWorks = false
            }
        }
        let keys = TVVocabulary.keys.filter { Self.keyCodes[$0] != nil }
        let features: [String: Any] = [
            "power": record.mac != nil, "volume": upnpWorks ? "level" : "steps", "mute": true,
            "keys": keys, "apps": Self.apps, "text": true,
        ]
        return DeviceReading(tv: tv, tvFeatures: features)
    }

    func send(_ patch: [String: Any]) async throws {
        if let on = patch["on"] as? Bool {
            // Wake-on-LAN went out already; a TV asleep with its network up wakes with its power key.
            let info = try? await Self.info(record.host, timeout: 2)
            if on {
                if info?.power == "standby" { try await press("KEY_POWER") }
            } else if let info, info.power == nil || info.power == "on" {
                try await press("KEY_POWER")
            }
        }
        if let level = TVNet.number(patch["volume"]) {
            let volume = Int(max(0, min(100, level)).rounded())
            do {
                _ = try await upnp("SetVolume", "<Channel>Master</Channel><DesiredVolume>\(volume)</DesiredVolume>")
            } catch {
                throw ServiceFailure("This TV takes volume up and down only")
            }
        }
        if let muted = patch["muted"] as? Bool {
            if (try? await upnp("SetMute", "<Channel>Master</Channel><DesiredMute>\(muted ? 1 : 0)</DesiredMute>")) == nil {
                try await press("KEY_MUTE")
            }
        }
        if let key = patch["key"] as? String {
            guard var code = Self.keyCodes[key] else { throw ServiceFailure("A Samsung TV has no \(key) key") }
            if key == "playpause" { code = paused ? "KEY_PLAY" : "KEY_PAUSE" }
            try await press(code)
            if code == "KEY_PLAY" { paused = false }
            if code == "KEY_PAUSE" { paused = true }
        }
        if let app = patch["app"] as? String, !app.isEmpty {
            let path = "/api/v2/applications/" + (app.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? app)
            let launched = try? await TVNet.fetch(TVNet.base(record.host, 8001) + path, method: "POST", body: Data(), timeout: 3)
            if launched.map({ (200..<300).contains($0.1) }) != true {
                try await post(Self.launchMessage(app))
            }
        }
        if let text = patch["text"] as? String, !text.isEmpty {
            try await post(Self.textMessage(text))
        }
    }

    func close() {
        reader?.cancel()
        reader = nil
        socket?.close()
        socket = nil
    }
}
