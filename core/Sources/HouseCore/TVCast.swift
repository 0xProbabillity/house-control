import Foundation
import Network

/// One Google Cast v2 message: the protobuf `CastMessage` with just the fields Cast uses, and
/// its framing on the wire (a 4-byte big-endian length, then the message). Building and reading
/// are kept apart from the socket so they can be checked byte by byte.
struct CastMessage: Equatable {
    var source: String
    var destination: String
    var namespace: String
    /// The JSON text of a string message; nil for a binary one.
    var payload: String?
    var binary: Data?

    init(source: String, destination: String, namespace: String, payload: String? = nil, binary: Data? = nil) {
        self.source = source
        self.destination = destination
        self.namespace = namespace
        self.payload = payload
        self.binary = binary
    }

    enum DecodeError: Error { case malformed, tooLong }

    /// Cast's own limit for one message is 64 KiB; anything far beyond is not Cast.
    static let maxLength = 1 << 20

    // Field numbers: protocol_version 1 (enum, CASTV2_1_0 = 0), source_id 2, destination_id 3,
    // namespace 4, payload_type 5 (enum, STRING = 0, BINARY = 1), payload_utf8 6, payload_binary 7.

    func encoded() -> Data {
        var out = Data()
        func varint(_ value: Int) {
            var n = UInt64(value)
            repeat {
                var byte = UInt8(n & 0x7F)
                n >>= 7
                if n > 0 { byte |= 0x80 }
                out.append(byte)
            } while n > 0
        }
        func bytes(_ field: Int, _ data: Data) {
            varint(field << 3 | 2)
            varint(data.count)
            out.append(data)
        }
        varint(1 << 3)
        varint(0)
        bytes(2, Data(source.utf8))
        bytes(3, Data(destination.utf8))
        bytes(4, Data(namespace.utf8))
        varint(5 << 3)
        if let binary {
            varint(1)
            bytes(7, binary)
        } else {
            varint(0)
            bytes(6, Data((payload ?? "").utf8))
        }
        return out
    }

    static func decode(_ data: Data) throws -> CastMessage {
        let bytes = [UInt8](data)
        var at = 0
        func varint() throws -> UInt64 {
            var value: UInt64 = 0, shift: UInt64 = 0
            while true {
                guard at < bytes.count, shift < 64 else { throw DecodeError.malformed }
                let byte = bytes[at]
                at += 1
                value |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
            }
        }
        func chunk(_ length: UInt64) throws -> Data {
            guard length <= UInt64(bytes.count - at) else { throw DecodeError.malformed }
            defer { at += Int(length) }
            return Data(bytes[at..<at + Int(length)])
        }
        var message = CastMessage(source: "", destination: "", namespace: "")
        var isBinary = false
        var text: String?
        while at < bytes.count {
            let key = try varint()
            let field = key >> 3
            switch key & 7 {
            case 0:
                let value = try varint()
                if field == 5 { isBinary = value == 1 }
            case 1:
                _ = try chunk(8)
            case 2:
                let data = try chunk(try varint())
                switch field {
                case 2: message.source = String(decoding: data, as: UTF8.self)
                case 3: message.destination = String(decoding: data, as: UTF8.self)
                case 4: message.namespace = String(decoding: data, as: UTF8.self)
                case 6: text = String(decoding: data, as: UTF8.self)
                case 7: message.binary = data
                default: break
                }
            case 5:
                _ = try chunk(4)
            default:
                throw DecodeError.malformed
            }
        }
        if !isBinary {
            message.payload = text ?? ""
            message.binary = nil
        }
        return message
    }

    func framed() -> Data {
        let body = encoded()
        var out = Data()
        out.appendBE(UInt32(body.count))
        out.append(body)
        return out
    }

    /// Takes one whole message off the front of `buffer`; nil while it has not all arrived.
    static func unframe(_ buffer: inout Data) throws -> CastMessage? {
        guard buffer.count >= 4 else { return nil }
        let head = [UInt8](buffer.prefix(4))
        let length = Int(head[0]) << 24 | Int(head[1]) << 16 | Int(head[2]) << 8 | Int(head[3])
        guard length <= maxLength else { throw DecodeError.tooLong }
        guard buffer.count >= 4 + length else { return nil }
        let body = Data(buffer.dropFirst(4).prefix(length))
        buffer = Data(buffer.dropFirst(4 + length))
        return try decode(body)
    }

    /// The JSON payload as a dictionary.
    var json: [String: Any]? { payload.flatMap { TVNet.json($0) } }
}

/// A Cast v2 connection to one receiver: TLS on port 8009 (the receiver's certificate is its
/// own, which nobody vouches for), virtual connections to the receiver and to each app's
/// transport, heartbeats both ways, and requests matched to answers by `requestId`.
@MainActor
final class CastChannel {
    nonisolated static let connectionNS = "urn:x-cast:com.google.cast.tp.connection"
    nonisolated static let heartbeatNS = "urn:x-cast:com.google.cast.tp.heartbeat"
    nonisolated static let receiverNS = "urn:x-cast:com.google.cast.receiver"
    nonisolated static let mediaNS = "urn:x-cast:com.google.cast.media"
    nonisolated static let sender = "sender-0"
    nonisolated static let receiver = "receiver-0"

    struct Closed: LocalizedError {
        var errorDescription: String? { "The Cast connection closed" }
    }

    let host: String
    let port: UInt16
    /// Messages nobody asked for: status the receiver or an app reports by itself.
    var onMessage: ((CastMessage, [String: Any]) -> Void)?
    /// After the connection ended, for any reason but `close()`.
    var onClose: (() -> Void)?

    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "house.tv.cast")
    private var buffer = Data()
    private var waiters: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var nextId = 1
    /// The destinations a virtual connection was opened to.
    private var joined: Set<String> = []
    private var reader: Task<Void, Never>?
    private var pinger: Task<Void, Never>?
    private var lastHeard = Date()
    private(set) var isOpen = false

    init(host: String, port: UInt16 = 8009) {
        self.host = host
        self.port = port
    }

    func connect(timeout: TimeInterval = 5) async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw Closed() }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in complete(true) }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = Int(timeout)
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let connection = NWConnection(host: NWEndpoint.Host(bare), port: nwPort, using: NWParameters(tls: tls, tcp: tcp))
        self.connection = connection
        do {
            try await ready(connection, timeout: timeout)
        } catch {
            if self.connection === connection { self.connection = nil }
            connection.cancel()
            throw error
        }
        isOpen = true
        lastHeard = Date()
        reader = Task { @MainActor [weak self] in await self?.readLoop(connection) }
        try join(Self.receiver)
        pinger = Task { @MainActor [weak self] in await self?.pingLoop() }
    }

    /// Opens a virtual connection to `destination` (the receiver, or an app's transport) once.
    func join(_ destination: String) throws {
        guard !joined.contains(destination) else { return }
        try post(Self.connectionNS, to: destination, ["type": "CONNECT", "origin": [:] as [String: Any],
                                                       "userAgent": "House Control"])
        joined.insert(destination)
    }

    /// Sends a message that expects no answer.
    func post(_ namespace: String, to destination: String = receiver, _ payload: [String: Any]) throws {
        guard let connection, isOpen else { throw Closed() }
        let message = CastMessage(source: Self.sender, destination: destination, namespace: namespace, payload: TVNet.text(payload))
        connection.send(content: message.framed(), completion: .contentProcessed { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in self?.lost(connection) }
        })
    }

    /// Sends a request and waits for the answer with the same `requestId`.
    func request(_ namespace: String, to destination: String = receiver, _ payload: [String: Any],
                 timeout: TimeInterval = 4) async throws -> [String: Any] {
        guard isOpen else { throw Closed() }
        let id = nextId
        nextId += 1
        var body = payload
        body["requestId"] = id
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let waiter = self?.waiters.removeValue(forKey: id) else { return }
            waiter.resume(throwing: ServiceFailure("The Cast receiver did not answer"))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Waiting before sending, so an answer can never arrive with nobody to take it.
                waiters[id] = continuation
                do {
                    try post(namespace, to: destination, body)
                } catch {
                    waiters.removeValue(forKey: id)?.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
    }

    func close() {
        guard let connection else { return }
        self.connection = nil
        isOpen = false
        joined = []
        connection.cancel()
        reader?.cancel()
        pinger?.cancel()
        failWaiters()
    }

    // MARK: - Socket

    private func ready(_ connection: NWConnection, timeout: TimeInterval) async throws {
        let once = TVOnce()
        let host = self.host
        // Cancelling the task (a caller's timeout) cancels the connection, which ends the wait.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: once.run { continuation.resume() }
                    case .failed(let error), .waiting(let error): once.run { continuation.resume(throwing: error) }
                    case .cancelled: once.run { continuation.resume(throwing: Closed()) }
                    default: break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    once.run { continuation.resume(throwing: ServiceFailure("No Cast receiver answered at \(host)")) }
                }
            }
        } onCancel: {
            connection.cancel()
        }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed, .cancelled:
                Task { @MainActor in if let connection { self?.lost(connection) } }
            default: break
            }
        }
    }

    private func receive(_ connection: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, !data.isEmpty { continuation.resume(returning: data) }
                else { continuation.resume(returning: complete ? nil : Data()) }
            }
        }
    }

    private func readLoop(_ connection: NWConnection) async {
        do {
            while connection === self.connection, let chunk = try await receive(connection) {
                buffer.append(chunk)
                lastHeard = Date()
                while let message = try CastMessage.unframe(&buffer) { handle(message) }
            }
        } catch {}
        lost(connection)
    }

    private func handle(_ message: CastMessage) {
        guard let json = message.json else { return }
        let type = json["type"] as? String
        if message.namespace == Self.heartbeatNS {
            if type == "PING" { try? post(Self.heartbeatNS, to: message.source, ["type": "PONG"]) }
            return
        }
        if message.namespace == Self.connectionNS, type == "CLOSE" {
            // The receiver or an app ended our virtual connection: the app stopped, or the TV slept.
            joined.remove(message.source)
            if message.source == Self.receiver, let connection { lost(connection) }
            return
        }
        if let id = (json["requestId"] as? NSNumber)?.intValue, id != 0, let waiter = waiters.removeValue(forKey: id) {
            waiter.resume(returning: json)
            return
        }
        onMessage?(message, json)
    }

    /// Pings every five seconds, as Cast senders do; a receiver silent for twenty is gone.
    private func pingLoop() async {
        while isOpen, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard isOpen, !Task.isCancelled, let connection else { return }
            if Date().timeIntervalSince(lastHeard) > 20 { lost(connection); return }
            try? post(Self.heartbeatNS, ["type": "PING"])
        }
    }

    private func lost(_ connection: NWConnection) {
        guard connection === self.connection else { return }
        close()
        onClose?()
    }

    private func failWaiters() {
        let waiting = waiters
        waiters = [:]
        for (_, waiter) in waiting { waiter.resume(throwing: Closed()) }
    }
}

/// A Google Cast receiver: a Chromecast, a Google TV's built-in one, a Cast speaker or a TV with
/// Cast inside. Cast knows the volume, the app in front and, when that app plays media, what
/// plays and whether it is paused; it cannot switch the TV on or off, nor press arrow keys. The
/// same driver reads the Cast side of an Android TV for `TVService`.
@MainActor
final class CastTVDriver: TVDriver {
    var onChange: (() -> Void)?
    let record: TVRecord
    private var channel: CastChannel?
    private var watching = false
    private var reconnecting: Task<Void, Never>?

    init(record: TVRecord) {
        self.record = record
    }

    static let mediaKeys = ["playpause", "play", "pause", "stop"]

    /// Cast apps worth offering (a Cast receiver cannot list what it could launch).
    static let apps: [[String: String]] = [
        ["id": "233637DE", "name": "YouTube"], ["id": "CA5E8412", "name": "Netflix"], ["id": "CC32E753", "name": "Spotify"],
    ]

    static let features: [String: Any] = ["power": false, "volume": "level", "mute": true, "keys": mediaKeys, "apps": apps]

    private var port: UInt16 {
        record.kind == "cast" ? record.port.flatMap { UInt16(exactly: $0) } ?? 8009 : 8009
    }

    // MARK: - Reading Cast's answers

    /// The app in front, as a RECEIVER_STATUS describes it.
    struct App: Equatable {
        var appId: String
        var name: String?
        var transportId: String?
        /// It speaks the media namespace: it can say what plays and take play / pause.
        var hasMedia: Bool
        /// The idle screen (Backdrop / ambient mode), which is no app to the owner.
        var isIdle: Bool
    }

    /// A RECEIVER_STATUS in the panel's words, and the app in front.
    static func receiverState(_ answer: [String: Any]) -> (tv: [String: Any], app: App?) {
        let status = answer["status"] as? [String: Any] ?? [:]
        var tv: [String: Any] = ["on": status["isStandBy"] as? Bool != true]
        if let volume = status["volume"] as? [String: Any] {
            if let level = TVNet.number(volume["level"]) { tv["volume"] = Int((max(0, min(1, level)) * 100).rounded()) }
            if let muted = volume["muted"] as? Bool { tv["muted"] = muted }
        }
        let first = (status["applications"] as? [[String: Any]])?.first
        guard let first, let appId = first["appId"] as? String else { return (tv, nil) }
        let namespaces = (first["namespaces"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        let app = App(appId: appId, name: first["displayName"] as? String, transportId: first["transportId"] as? String,
                      hasMedia: namespaces.contains(CastChannel.mediaNS), isIdle: first["isIdleScreen"] as? Bool == true)
        if !app.isIdle {
            tv["appId"] = appId
            tv["app"] = app.name.flatMap { $0.isEmpty ? nil : $0 } ?? TVVocabulary.appName(appId)
        }
        return (tv, app)
    }

    /// The media session a MEDIA_STATUS describes: the panel's `playing`, the title, its id.
    struct Media: Equatable {
        var playing: String
        var title: String?
        var sessionId: Int
    }

    static func mediaState(_ answer: [String: Any]) -> Media? {
        guard let status = (answer["status"] as? [[String: Any]])?.first,
              let sessionId = (status["mediaSessionId"] as? NSNumber)?.intValue else { return nil }
        let playing: String
        switch status["playerState"] as? String {
        case "PLAYING", "BUFFERING": playing = "playing"
        case "PAUSED": playing = "paused"
        default: playing = "idle"
        }
        let metadata = (status["media"] as? [String: Any])?["metadata"] as? [String: Any]
        let title = (metadata?["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Media(playing: playing, title: title, sessionId: sessionId)
    }

    /// What `/setup/eureka_info` says: the name the owner gave and, when it says, the model.
    static func eureka(_ data: Data) -> (name: String?, model: String?, maker: String?)? {
        guard let json = TVNet.json(data) else { return nil }
        let device = json["device_info"] as? [String: Any]
        let name = (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let model = (device?["model_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let maker = (device?["manufacturer"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard name != nil || model != nil else { return nil }
        return (name, model, maker)
    }

    // MARK: - Pairing

    static func probe(_ record: TVRecord) async throws -> TVRecord {
        var out = record
        let url = TVNet.base(record.host, 8008) + "/setup/eureka_info?params=name,device_info"
        if let data = await TVNet.get(url, timeout: 3), let info = eureka(data) {
            if out.name.isEmpty || out.name == TVService.kindTitle("cast"), let name = info.name { out.name = name }
            out.model = info.model ?? out.model
            out.maker = info.maker ?? out.maker
            return out
        }
        // Newer receivers keep their setup API to themselves: the Cast port itself must answer.
        let channel = CastChannel(host: record.host, port: record.port.flatMap { UInt16(exactly: $0) } ?? 8009)
        defer { channel.close() }
        do {
            try await channel.connect(timeout: 4)
            _ = try await channel.request(CastChannel.receiverNS, ["type": "GET_STATUS"])
        } catch {
            throw ServiceFailure("No Google Cast receiver answered at \(record.host)")
        }
        return out
    }

    // MARK: - Connection

    private func open() async throws -> CastChannel {
        if let channel, channel.isOpen { return channel }
        channel?.close()
        channel = nil
        let fresh = CastChannel(host: record.host, port: port)
        fresh.onMessage = { [weak self] message, json in self?.heard(message, json) }
        fresh.onClose = { [weak self, weak fresh] in
            guard let self, self.channel === fresh else { return }
            self.channel = nil
            if self.watching { self.reconnectLater() }
        }
        try await fresh.connect()
        channel = fresh
        return fresh
    }

    /// Runs `work` on the channel, once more on a fresh one if the kept one went stale.
    private func withChannel<T>(_ work: (CastChannel) async throws -> T) async throws -> T {
        let reused = channel?.isOpen == true
        do {
            return try await work(try await open())
        } catch {
            guard reused, !Task.isCancelled else { throw error }
            channel?.close()
            channel = nil
            return try await work(try await open())
        }
    }

    /// Status the receiver or the app sent by itself: something changed on the TV.
    private func heard(_ message: CastMessage, _ json: [String: Any]) {
        guard watching, ["RECEIVER_STATUS", "MEDIA_STATUS"].contains(json["type"] as? String ?? "") else { return }
        onChange?()
    }

    private func reconnectLater() {
        reconnecting?.cancel()
        reconnecting = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self, self.watching, self.channel == nil else { return }
            if (try? await self.open()) == nil { self.reconnectLater() }
        }
    }

    private func receiverStatus(_ channel: CastChannel) async throws -> [String: Any] {
        let answer = try await channel.request(CastChannel.receiverNS, ["type": "GET_STATUS"])
        guard answer["type"] as? String == "RECEIVER_STATUS" else {
            throw ServiceFailure("The Cast receiver answered \(answer["type"] as? String ?? "something else")")
        }
        return answer
    }

    /// The app's media session, if the app in front has one.
    private func media(_ channel: CastChannel, _ app: App?) async throws -> (transport: String, media: Media)? {
        guard let app, app.hasMedia, !app.isIdle, let transport = app.transportId else { return nil }
        try channel.join(transport)
        let answer = try await channel.request(CastChannel.mediaNS, to: transport, ["type": "GET_STATUS"], timeout: 3)
        guard let media = Self.mediaState(answer) else { return nil }
        return (transport, media)
    }

    // MARK: - TVDriver

    func read() async throws -> DeviceReading {
        try await withChannel { channel in
            var (tv, app) = Self.receiverState(try await receiverStatus(channel))
            if let found = try? await self.media(channel, app) {
                let media = found.media
                tv["playing"] = media.playing
                if let title = media.title { tv["title"] = title }
            } else if app == nil || app?.isIdle == true {
                tv["playing"] = "idle"
            }
            return DeviceReading(tv: tv, tvFeatures: Self.features)
        }
    }

    func send(_ patch: [String: Any]) async throws {
        if patch["on"] != nil {
            throw ServiceFailure("Google Cast cannot switch this TV on or off")
        }
        if let level = TVNet.number(patch["volume"]) {
            let value = max(0, min(100, level)) / 100
            _ = try await withChannel { try await $0.request(CastChannel.receiverNS, ["type": "SET_VOLUME", "volume": ["level": value]]) }
        }
        if let muted = patch["muted"] as? Bool {
            _ = try await withChannel { try await $0.request(CastChannel.receiverNS, ["type": "SET_VOLUME", "volume": ["muted": muted]]) }
        }
        if let key = patch["key"] as? String {
            guard Self.mediaKeys.contains(key) else { throw ServiceFailure("Google Cast has no \(key) key") }
            guard try await sendMedia(key) else { throw ServiceFailure("Nothing is playing through Cast") }
        }
        if let app = patch["app"] as? String, !app.isEmpty {
            let answer = try await withChannel { try await $0.request(CastChannel.receiverNS, ["type": "LAUNCH", "appId": app], timeout: 10) }
            if answer["type"] as? String == "LAUNCH_ERROR" {
                throw ServiceFailure("The Cast receiver could not open that app (\(answer["reason"] as? String ?? "no reason given"))")
            }
        }
    }

    /// Play / pause / stop through Cast's media channel; false when nothing is casting.
    func sendMedia(_ key: String) async throws -> Bool {
        try await withChannel { channel in
            let (_, app) = Self.receiverState(try await receiverStatus(channel))
            guard let (transport, media) = try await self.media(channel, app).map({ ($0.transport, $0.media) }) else { return false }
            let type: String
            switch key {
            case "play": type = "PLAY"
            case "pause": type = "PAUSE"
            case "stop": type = "STOP"
            case "playpause": type = media.playing == "playing" ? "PAUSE" : "PLAY"
            default: return false
            }
            _ = try await channel.request(CastChannel.mediaNS, to: transport, ["type": type, "mediaSessionId": media.sessionId])
            return true
        }
    }

    func watch(_ on: Bool) {
        guard on != watching else { return }
        watching = on
        if on, channel == nil {
            Task { @MainActor [weak self] in
                guard let self, self.watching, self.channel == nil else { return }
                if (try? await self.open()) == nil { self.reconnectLater() }
            }
        }
        if !on { reconnecting?.cancel() }
    }

    func close() {
        watching = false
        reconnecting?.cancel()
        channel?.close()
        channel = nil
    }
}
