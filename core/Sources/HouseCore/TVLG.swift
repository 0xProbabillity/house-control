import Foundation

/// One SSAP connection to an LG webOS TV: JSON requests and answers over a WebSocket on port
/// 3001 (TLS with the TV's self-signed certificate) or 3000 on older sets, matched by `id`.
/// Subscriptions answer again and again under the id they were made with.
@MainActor
final class LGConnection {
    private let socket: TVWebSocket
    private var reader: Task<Void, Never>?
    private var waiters: [String: CheckedContinuation<[String: Any], Error>] = [:]
    /// Messages that came before anyone waited for them (a second answer to `register`).
    private var early: [String: [String: Any]] = [:]
    private var listeners: [String: ([String: Any]) -> Void] = [:]
    private var nextId = 1
    private(set) var isOpen = true
    /// After the socket ended, for any reason but `close()`.
    var onClose: (() -> Void)?

    private init(socket: TVWebSocket) {
        self.socket = socket
    }

    /// Connects to the TV, by TLS first.
    static func open(host: String) async throws -> LGConnection {
        var failure: Error = ServiceFailure("The LG TV did not answer")
        for base in [TVNet.base(host, 3001, scheme: "wss"), TVNet.base(host, 3000, scheme: "ws")] {
            guard let url = URL(string: base) else { continue }
            do {
                let connection = LGConnection(socket: try await TVWebSocket.open(url, timeout: 4))
                connection.start()
                return connection
            } catch {
                failure = error
            }
        }
        throw failure
    }

    private func start() {
        reader = Task { @MainActor [weak self, socket] in
            do {
                while true {
                    let text = try await socket.receive()
                    guard let self else { return }
                    if let message = TVNet.json(text) { self.handle(message) }
                }
            } catch {
                self?.lost()
            }
        }
    }

    private func handle(_ message: [String: Any]) {
        guard let id = message["id"] as? String ?? (message["id"] as? NSNumber)?.stringValue else { return }
        if let listener = listeners[id] {
            listener(message["payload"] as? [String: Any] ?? [:])
        } else if let waiter = waiters.removeValue(forKey: id) {
            waiter.resume(returning: message)
        } else {
            if early.count > 16 { early.removeAll() }
            early[id] = message
        }
    }

    private func lost() {
        guard isOpen else { return }
        isOpen = false
        failWaiters()
        onClose?()
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        reader?.cancel()
        socket.close()
        failWaiters()
    }

    private func failWaiters() {
        let waiting = waiters
        waiters = [:]
        for (_, waiter) in waiting { waiter.resume(throwing: ServiceFailure("The connection to the LG TV closed")) }
    }

    private func makeId(_ prefix: String) -> String {
        defer { nextId += 1 }
        return "\(prefix)_\(nextId)"
    }

    /// Sends `message` (when given) and waits for the next message with `id`, whatever its type.
    private func next(_ id: String, sending message: [String: Any]?, timeout: TimeInterval) async throws -> [String: Any] {
        guard isOpen else { throw ServiceFailure("The connection to the LG TV closed") }
        if message == nil, let ready = early.removeValue(forKey: id) { return ready }
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let waiter = self?.waiters.removeValue(forKey: id) else { return }
            waiter.resume(throwing: ServiceFailure("The LG TV did not answer"))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters[id] = continuation
                guard let message else { return }
                let socket = self.socket
                Task { @MainActor [weak self] in
                    do {
                        try await socket.send(TVNet.text(message))
                    } catch {
                        self?.waiters.removeValue(forKey: id)?.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
    }

    /// One SSAP request; its payload, or the TV's error.
    func request(_ uri: String, _ payload: [String: Any] = [:], timeout: TimeInterval = 4) async throws -> [String: Any] {
        let id = makeId("request")
        let answer = try await next(id, sending: ["type": "request", "id": id, "uri": uri, "payload": payload], timeout: timeout)
        return try Self.payload(answer)
    }

    /// The payload of an answer; throws the TV's error ("401 insufficient permissions"…).
    static func payload(_ answer: [String: Any]) throws -> [String: Any] {
        let payload = answer["payload"] as? [String: Any] ?? [:]
        if answer["type"] as? String == "error" {
            throw ServiceFailure("The LG TV said: \(answer["error"] as? String ?? "error")")
        }
        if payload["returnValue"] as? Bool == false {
            throw ServiceFailure("The LG TV said: \(payload["errorText"] as? String ?? "it could not")")
        }
        return payload
    }

    /// Asks for `uri`'s answers whenever it changes; `handler` hears each one, the first included.
    func subscribe(_ uri: String, id: String, _ handler: @escaping ([String: Any]) -> Void) async throws {
        listeners[id] = handler
        try await socket.send(TVNet.text(["type": "subscribe", "id": id, "uri": uri, "payload": [:] as [String: Any]]))
    }

    func unsubscribe(_ uri: String, id: String) {
        guard listeners.removeValue(forKey: id) != nil, isOpen else { return }
        let socket = self.socket
        Task { @MainActor in try? await socket.send(TVNet.text(["type": "unsubscribe", "id": id, "uri": uri])) }
    }

    /// Registers House Control. With a `clientKey` the TV lets it straight in; without one (or
    /// with a key it forgot) it asks the owner, and the answer may take up to `promptTimeout`.
    /// Returns the key to keep.
    func register(clientKey: String?, promptTimeout: TimeInterval) async throws -> String {
        // Newer webOS wants to be asked this before registering; older ones may refuse it.
        _ = try? await request("ssap://system/getSystemInfo", timeout: 2)
        var failure = "The LG TV turned House Control down"
        // Newer firmware turns the signed manifest down; the unsigned one is tried next.
        for signed in [true, false] {
            let id = makeId("register")
            var answer = try await next(id, sending: ["type": "register", "id": id,
                                                      "payload": LGTVDriver.registration(clientKey: clientKey, signed: signed)],
                                        timeout: 6)
            if answer["type"] as? String == "response", (answer["payload"] as? [String: Any])?["pairingType"] as? String == "PROMPT" {
                do {
                    answer = try await next(id, sending: nil, timeout: promptTimeout)
                } catch {
                    throw ServiceFailure(clientKey == nil ? "Nobody allowed House Control on the TV in time"
                                                          : "The LG TV no longer knows House Control: pair it again")
                }
            }
            switch answer["type"] as? String {
            case "registered":
                let key = (answer["payload"] as? [String: Any])?["client-key"] as? String ?? clientKey
                guard let key, !key.isEmpty else { throw ServiceFailure("The LG TV gave no key") }
                return key
            case "error":
                failure = "The LG TV said: \(answer["error"] as? String ?? "no")"
                continue
            default:
                failure = "The LG TV answered something unexpected"
            }
        }
        throw ServiceFailure(failure)
    }
}

/// LG's webOS TVs, over SSAP (the protocol of LG's own remote app). Pairing asks the owner to
/// allow House Control on the TV and leaves a client key. Volume, mute, apps, inputs, power off
/// and typed text are requests; navigation keys go through a second "pointer" socket the TV
/// opens on request, as LG's remote app does. While the plan watches it, the TV reports volume
/// and app changes by itself.
@MainActor
final class LGTVDriver: TVDriver {
    var onChange: (() -> Void)?
    private var record: TVRecord
    private let save: (TVRecord) -> Void
    private var connection: LGConnection?
    private var pointer: TVWebSocket?
    private var pointerReader: Task<Void, Never>?
    /// The TV's apps and inputs, read once per driver.
    private var launchPoints: [[String: String]]?
    private var inputs: [(id: String, name: String, appId: String?)]?
    private var watching = false
    private var reconnecting: Task<Void, Never>?
    private var loadingLists: Task<Void, Never>?
    /// webOS has separate play and pause; this is which one "playpause" sends next.
    private var paused = false

    init(record: TVRecord, save: @escaping (TVRecord) -> Void) {
        self.record = record
        self.save = save
    }

    // MARK: - What LG understands

    /// Keys sent as buttons through the pointer socket.
    static let buttons: [String: String] = [
        "up": "UP", "down": "DOWN", "left": "LEFT", "right": "RIGHT", "ok": "ENTER", "back": "BACK",
        "home": "HOME", "menu": "MENU", "info": "INFO", "guide": "GUIDE", "settings": "QMENU", "mute": "MUTE",
        "0": "0", "1": "1", "2": "2", "3": "3", "4": "4", "5": "5", "6": "6", "7": "7", "8": "8", "9": "9",
    ]

    /// Keys sent as SSAP requests.
    static let requests: [String: String] = [
        "play": "ssap://media.controls/play", "pause": "ssap://media.controls/pause",
        "stop": "ssap://media.controls/stop", "rewind": "ssap://media.controls/rewind",
        "forward": "ssap://media.controls/fastForward", "channelUp": "ssap://tv/channelUp",
        "channelDown": "ssap://tv/channelDown", "volumeUp": "ssap://audio/volumeUp",
        "volumeDown": "ssap://audio/volumeDown",
    ]

    static var keys: [String] {
        TVVocabulary.keys.filter { buttons[$0] != nil || requests[$0] != nil || $0 == "playpause" || $0 == "power" }
    }

    static func buttonMessage(_ name: String) -> String { "type:button\nname:\(name)\n\n" }

    /// The volume and mute in a `getVolume` answer: newer webOS nests them under "volumeStatus"
    /// (with "muteStatus"), older webOS has "volume" and "muted" at the top.
    static func volume(_ payload: [String: Any]) -> (volume: Int?, muted: Bool?) {
        let status = payload["volumeStatus"] as? [String: Any] ?? payload
        let volume = TVNet.number(status["volume"]).map { Int(max(0, min(100, $0)).rounded()) }
        let muted = (status["muteStatus"] as? Bool) ?? (status["muted"] as? Bool) ?? (status["mute"] as? Bool)
        return (volume, muted)
    }

    /// Whether a `getPowerState` state means the TV is on (its screen may still be off).
    static func isOn(powerState state: String) -> Bool {
        !["Power Off", "Suspend", "Active Standby"].contains(state)
    }

    /// The MAC address of the interface the TV is using, from `connectionmanager/getinfo`.
    static func macAddress(_ payload: [String: Any]) -> String? {
        let wired = payload["wiredInfo"] as? [String: Any], wifi = payload["wifiInfo"] as? [String: Any]
        let ordered = [wired, wifi].compactMap { $0 }
        let connected = ordered.first { ($0["state"] as? String) == "connected" }
        for interface in [connected].compactMap({ $0 }) + ordered {
            if let mac = interface["macAddress"] as? String, WakeOnLAN.packet(mac: mac) != nil, mac != "00:00:00:00:00:00" {
                return mac
            }
        }
        return nil
    }

    /// `listLaunchPoints` as the panel's apps.
    static func launchPoints(_ payload: [String: Any]) -> [[String: String]] {
        (payload["launchPoints"] as? [[String: Any]] ?? []).compactMap { point in
            guard let id = point["id"] as? String else { return nil }
            return ["id": id, "name": point["title"] as? String ?? TVVocabulary.appName(id)]
        }
    }

    /// `getExternalInputList` as inputs, with the app each one shows as.
    static func inputs(_ payload: [String: Any]) -> [(id: String, name: String, appId: String?)] {
        (payload["devices"] as? [[String: Any]] ?? []).compactMap { device in
            guard let id = device["id"] as? String else { return nil }
            return (id, device["label"] as? String ?? id, device["appId"] as? String)
        }
    }

    /// The registration request's payload, with LG's own signed manifest for its remote app
    /// (the one every SSAP client sends); unsigned, its permissions are merged into one list.
    static func registration(clientKey: String?, signed: Bool) -> [String: Any] {
        let signature = "eyJhbGdvcml0aG0iOiJSU0EtU0hBMjU2Iiwia2V5SWQiOiJ0ZXN0LXNpZ25pbmctY2VydCIsInNpZ25hdHVyZVZlcnNpb24iOjF9"
            + ".hrVRgjCwXVvE2OOSpDZ58hR+59aFNwYDyjQgKk3auukd7pcegmE2CzPCa0bJ0ZsRAcKkCTJrWo5iDzNhMBWRyaMOv5zWSrthlf7G128q"
            + "vIlpMT0YNY+n/FaOHE73uLrS/g7swl3/qH/BGFG2Hu4RlL48eb3lLKqTt2xKHdCs6Cd4RMfJPYnzgvI4BNrFUKsjkcu+WD4OO2A27Pq1n"
            + "50cMchmcaXadJhGrOqH5YmHdOCj5NSHzJYrsW0HPlpuAx/ECMeIZYDh6RMqaFM2DXzdKX9NmmyqzJ3o/0lkk/N97gfVRLW5hA29yeAwaCV"
            + "iZNCP8iC9aO0q9fQojoa7NQnAtw=="
        let permissions = [
            "LAUNCH", "LAUNCH_WEBAPP", "APP_TO_APP", "CLOSE", "TEST_OPEN", "TEST_PROTECTED", "CONTROL_AUDIO",
            "CONTROL_DISPLAY", "CONTROL_INPUT_JOYSTICK", "CONTROL_INPUT_MEDIA_RECORDING", "CONTROL_INPUT_MEDIA_PLAYBACK",
            "CONTROL_INPUT_TV", "CONTROL_POWER", "CONTROL_TV_SCREEN", "READ_APP_STATUS", "READ_CURRENT_CHANNEL",
            "READ_INPUT_DEVICE_LIST", "READ_NETWORK_STATE", "READ_RUNNING_APPS", "READ_TV_CHANNEL_LIST",
            "WRITE_NOTIFICATION_TOAST", "READ_POWER_STATE", "READ_COUNTRY_INFO", "CONTROL_INPUT_TEXT",
            "CONTROL_MOUSE_AND_KEYBOARD", "READ_INSTALLED_APPS", "READ_SETTINGS",
        ]
        let signedPermissions = [
            "TEST_SECURE", "CONTROL_INPUT_TEXT", "CONTROL_MOUSE_AND_KEYBOARD", "READ_INSTALLED_APPS", "READ_LGE_SDX",
            "READ_NOTIFICATIONS", "SEARCH", "WRITE_SETTINGS", "WRITE_NOTIFICATION_ALERT", "CONTROL_POWER",
            "READ_CURRENT_CHANNEL", "READ_RUNNING_APPS", "READ_UPDATE_INFO", "UPDATE_FROM_REMOTE_APP",
            "READ_LGE_TV_INPUT_EVENTS", "READ_TV_CURRENT_TIME",
        ]
        var manifest: [String: Any] = ["appVersion": "1.1", "manifestVersion": 1]
        if signed {
            manifest["permissions"] = permissions
            manifest["signatures"] = [["signature": signature, "signatureVersion": 1] as [String: Any]]
            manifest["signed"] = [
                "appId": "com.lge.test",
                "created": "20140509",
                "localizedAppNames": ["": "LG Remote App", "ko-KR": "리모컨 앱", "zxx-XX": "ЛГ Rэмotэ AПП"],
                "localizedVendorNames": ["": "LG Electronics"],
                "permissions": signedPermissions,
                "serial": "2f930e2d2cfe083771f68e4fe7bb07",
                "vendorId": "com.lge",
            ] as [String: Any]
        } else {
            manifest["permissions"] = Array(Set(permissions + signedPermissions)).sorted()
        }
        var payload: [String: Any] = ["forcePairing": false, "pairingType": "PROMPT", "manifest": manifest]
        if let clientKey { payload["client-key"] = clientKey }
        return payload
    }

    // MARK: - Pairing

    static func pair(_ record: TVRecord) async throws -> TVRecord {
        var out = record
        out.maker = "LG"
        let connection = try await LGConnection.open(host: record.host)
        defer { connection.close() }
        out.secrets["clientKey"] = try await connection.register(clientKey: nil, promptTimeout: 60)
        if let info = try? await connection.request("ssap://com.webos.service.connectionmanager/getinfo") {
            out.mac = macAddress(info) ?? out.mac
        }
        if let system = try? await connection.request("ssap://system/getSystemInfo"),
           let model = system["modelName"] as? String, !model.isEmpty {
            out.model = model
        } else if let software = try? await connection.request("ssap://com.webos.service.update/getCurrentSWInformation"),
                  let model = (software["product_name"] as? String) ?? (software["model_name"] as? String) {
            out.model = model
        }
        if out.name.isEmpty || out.name == TVService.kindTitle("lg") {
            out.name = out.model.map { "LG \($0)" } ?? "LG TV"
        }
        return out
    }

    // MARK: - Connection

    private func open() async throws -> LGConnection {
        if let connection, connection.isOpen { return connection }
        connection?.close()
        connection = nil
        guard let key = record.secrets["clientKey"] else { throw ServiceFailure("Pair this LG TV again") }
        let fresh = try await LGConnection.open(host: record.host)
        do {
            let kept = try await fresh.register(clientKey: key, promptTimeout: 8)
            if kept != key {
                record.secrets["clientKey"] = kept
                save(record)
            }
        } catch {
            fresh.close()
            throw error
        }
        fresh.onClose = { [weak self, weak fresh] in
            guard let self, self.connection === fresh else { return }
            self.connection = nil
            self.dropPointer()
            if self.watching { self.reconnectLater() }
        }
        connection = fresh
        if watching { await subscribe(fresh) }
        return fresh
    }

    /// Runs `work` on the connection, once more on a fresh one if the kept one went stale.
    private func withConnection<T>(_ work: (LGConnection) async throws -> T) async throws -> T {
        let reused = connection?.isOpen == true
        do {
            return try await work(try await open())
        } catch {
            guard reused, !Task.isCancelled, connection?.isOpen != true else { throw error }
            return try await work(try await open())
        }
    }

    private func subscribe(_ connection: LGConnection) async {
        // The first answer of each is the state as it is; only later ones are changes.
        var heard: Set<String> = []
        for (uri, id) in [("ssap://audio/getVolume", "watch_volume"),
                          ("ssap://com.webos.applicationManager/getForegroundAppInfo", "watch_app")] {
            try? await connection.subscribe(uri, id: id) { [weak self] _ in
                if heard.insert(id).inserted { return }
                self?.onChange?()
            }
        }
    }

    private func reconnectLater() {
        reconnecting?.cancel()
        reconnecting = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self, self.watching, self.connection == nil else { return }
            if (try? await self.open()) == nil { self.reconnectLater() }
        }
    }

    private func pointerSocket() async throws -> TVWebSocket {
        if let pointer, pointer.isOpen { return pointer }
        dropPointer()
        let answer = try await withConnection { try await $0.request("ssap://com.webos.service.networkinput/getPointerInputSocket") }
        guard let path = answer["socketPath"] as? String, let url = URL(string: path) else {
            throw ServiceFailure("The LG TV gave no remote-control socket")
        }
        let socket = try await TVWebSocket.open(url, timeout: 4)
        pointer = socket
        pointerReader = Task { @MainActor [weak self] in
            do {
                while true { _ = try await socket.receive() }
            } catch {
                if self?.pointer === socket { self?.pointer = nil }
            }
        }
        return socket
    }

    private func dropPointer() {
        pointerReader?.cancel()
        pointerReader = nil
        pointer?.close()
        pointer = nil
    }

    private func button(_ name: String) async throws {
        let reused = pointer?.isOpen == true
        do {
            try await pointerSocket().send(Self.buttonMessage(name))
        } catch {
            dropPointer()
            guard reused, !Task.isCancelled else { throw error }
            try await pointerSocket().send(Self.buttonMessage(name))
        }
    }

    // MARK: - TVDriver

    func read() async throws -> DeviceReading {
        try await withConnection { connection in
            var tv: [String: Any] = ["on": true]
            if let power = try? await connection.request("ssap://com.webos.service.tvpower/power/getPowerState", timeout: 2),
               let state = power["state"] as? String {
                tv["on"] = Self.isOn(powerState: state)
            }
            guard tv["on"] as? Bool == true else { return DeviceReading(tv: tv, tvFeatures: features) }
            if let answer = try? await connection.request("ssap://audio/getVolume") {
                let (volume, muted) = Self.volume(answer)
                if let volume { tv["volume"] = volume }
                if let muted { tv["muted"] = muted }
            }
            loadLists(connection)
            if let answer = try? await connection.request("ssap://com.webos.applicationManager/getForegroundAppInfo"),
               let appId = answer["appId"] as? String, !appId.isEmpty {
                tv["appId"] = appId
                tv["app"] = launchPoints?.first(where: { $0["id"] == appId })?["name"]
                    ?? inputs?.first(where: { $0.appId == appId })?.name ?? TVVocabulary.appName(appId)
                if let input = inputs?.first(where: { $0.appId == appId }) { tv["source"] = input.id }
            }
            return DeviceReading(tv: tv, tvFeatures: features)
        }
    }

    /// Reads the apps and inputs once, beside the first reading rather than in it (the list of
    /// apps is long and slow), and says so when they are in.
    private func loadLists(_ connection: LGConnection) {
        guard launchPoints == nil || inputs == nil, loadingLists == nil else { return }
        loadingLists = Task { @MainActor [weak self] in
            if let answer = try? await connection.request("ssap://com.webos.applicationManager/listLaunchPoints", timeout: 8) {
                self?.launchPoints = Self.launchPoints(answer)
            }
            if let answer = try? await connection.request("ssap://tv/getExternalInputList") {
                self?.inputs = Self.inputs(answer)
            }
            self?.loadingLists = nil
            if self?.launchPoints != nil { self?.onChange?() }
        }
    }

    private var features: [String: Any] {
        var out: [String: Any] = ["power": record.mac != nil, "volume": "level", "mute": true, "keys": Self.keys, "text": true]
        if let launchPoints { out["apps"] = launchPoints }
        if let inputs, !inputs.isEmpty { out["sources"] = inputs.map { ["id": $0.id, "name": $0.name] } }
        return out
    }

    func send(_ patch: [String: Any]) async throws {
        if let on = patch["on"] as? Bool {
            if on {
                // Wake-on-LAN went out already; a TV that answers with its screen off gets it back.
                if let power = try? await withConnection({ try await $0.request("ssap://com.webos.service.tvpower/power/getPowerState", timeout: 2) }),
                   power["state"] as? String == "Screen Off" {
                    _ = try await withConnection { try await $0.request("ssap://com.webos.service.tvpower/power/turnOnScreen") }
                }
            } else {
                _ = try await withConnection { try await $0.request("ssap://system/turnOff") }
            }
        }
        if let level = TVNet.number(patch["volume"]) {
            let volume = Int(max(0, min(100, level)).rounded())
            _ = try await withConnection { try await $0.request("ssap://audio/setVolume", ["volume": volume]) }
        }
        if let muted = patch["muted"] as? Bool {
            _ = try await withConnection { try await $0.request("ssap://audio/setMute", ["mute": muted]) }
        }
        if let key = patch["key"] as? String {
            try await press(key)
        }
        if let app = patch["app"] as? String, !app.isEmpty {
            _ = try await withConnection { try await $0.request("ssap://system.launcher/launch", ["id": app]) }
        }
        if let source = patch["source"] as? String, !source.isEmpty {
            _ = try await withConnection { try await $0.request("ssap://tv/switchInput", ["inputId": source]) }
        }
        if let text = patch["text"] as? String, !text.isEmpty {
            _ = try await withConnection { try await $0.request("ssap://com.webos.service.ime/insertText", ["text": text, "replace": 0]) }
        }
    }

    private func press(_ key: String) async throws {
        if key == "power" {
            _ = try await withConnection { try await $0.request("ssap://system/turnOff") }
        } else if key == "playpause" {
            try await press(paused ? "play" : "pause")
        } else if let uri = Self.requests[key] {
            _ = try await withConnection { try await $0.request(uri) }
            if key == "play" { paused = false }
            if key == "pause" { paused = true }
        } else if let name = Self.buttons[key] {
            try await button(name)
        } else {
            throw ServiceFailure("An LG TV has no \(key) key")
        }
    }

    func watch(_ on: Bool) {
        guard on != watching else { return }
        watching = on
        if on {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let connection = self.connection, connection.isOpen {
                    await self.subscribe(connection)
                } else if (try? await self.open()) == nil {
                    self.reconnectLater()
                }
            }
        } else {
            reconnecting?.cancel()
            connection?.unsubscribe("ssap://audio/getVolume", id: "watch_volume")
            connection?.unsubscribe("ssap://com.webos.applicationManager/getForegroundAppInfo", id: "watch_app")
        }
    }

    func close() {
        watching = false
        reconnecting?.cancel()
        loadingLists?.cancel()
        dropPointer()
        connection?.close()
        connection = nil
    }
}
