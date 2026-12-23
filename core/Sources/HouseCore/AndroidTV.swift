import Foundation
import Network
import CryptoKit

// Android TV Remote, version 2: what the Google TV app on a phone speaks to Android TV and Google
// TV (TCL, Xiaomi, Sony, Philips, Hisense, Chromecast with Google TV…). The phone pairs once on
// port 6467: the TV shows a six-character code, and the code, mixed with both sides' certificates,
// proves the person can see the screen. From then on the TV trusts our certificate on port 6466,
// where keys go in and the TV reports whether it is on, its volume and the app on screen.
// Messages are protobuf, each preceded by its length as a varint.

/// The certificate House Control shows an Android TV, kept as the TV record's secrets.
struct AndroidTVIdentity {
    let tls: TLSIdentity

    var secrets: [String: String] {
        ["cert": tls.certificateDER.base64EncodedString(), "key": tls.keyDER.base64EncodedString()]
    }

    static func make() throws -> AndroidTVIdentity {
        AndroidTVIdentity(tls: try TLSIdentity.generate(commonName: "atvremote"))
    }

    init(tls: TLSIdentity) { self.tls = tls }

    init?(secrets: [String: String]) {
        guard let cert = secrets["cert"].flatMap({ Data(base64Encoded: $0) }),
              let key = secrets["key"].flatMap({ Data(base64Encoded: $0) }) else { return nil }
        tls = TLSIdentity(keyDER: key, certificateDER: cert)
    }
}

// MARK: - Protobuf

/// Just enough protobuf for these messages: varints, and length-delimited fields that are
/// strings, bytes or nested messages.
final class Proto {
    private(set) var data = Data()

    init() {}

    static func varint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    @discardableResult
    func int(_ field: Int, _ value: Int) -> Proto {
        data += Self.varint(UInt64(field << 3)) + Self.varint(UInt64(bitPattern: Int64(value)))
        return self
    }

    @discardableResult
    func bytes(_ field: Int, _ value: Data) -> Proto {
        data += Self.varint(UInt64(field << 3 | 2)) + Self.varint(UInt64(value.count)) + value
        return self
    }

    @discardableResult
    func string(_ field: Int, _ value: String) -> Proto { bytes(field, Data(value.utf8)) }

    @discardableResult
    func message(_ field: Int, _ build: (Proto) -> Void) -> Proto {
        let inner = Proto()
        build(inner)
        return bytes(field, inner.data)
    }

    /// A message with its varint length in front, as both ports want them.
    var framed: Data { Self.varint(UInt64(data.count)) + data }

    /// The fields of a message: varints as numbers, length-delimited ones as bytes.
    struct Fields {
        var ints: [Int: Int] = [:]
        var blobs: [Int: Data] = [:]

        func message(_ field: Int) -> Fields? { blobs[field].flatMap { Proto.parse($0) } }
        func string(_ field: Int) -> String? { blobs[field].flatMap { String(data: $0, encoding: .utf8) } }
        func has(_ field: Int) -> Bool { ints[field] != nil || blobs[field] != nil }
    }

    static func readVarint(_ bytes: [UInt8], _ i: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while i < bytes.count {
            let b = bytes[i]
            i += 1
            result |= UInt64(b & 0x7F) << shift
            if b & 0x80 == 0 { return result }
            shift += 7
            if shift > 63 { return nil }
        }
        return nil
    }

    static func parse(_ data: Data) -> Fields? {
        let bytes = [UInt8](data)
        var i = 0
        var out = Fields()
        while i < bytes.count {
            guard let key = readVarint(bytes, &i) else { return nil }
            let field = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let v = readVarint(bytes, &i) else { return nil }
                out.ints[field] = Int(truncatingIfNeeded: v)
            case 2:
                guard let n = readVarint(bytes, &i), i + Int(n) <= bytes.count else { return nil }
                out.blobs[field] = Data(bytes[i..<(i + Int(n))])
                i += Int(n)
            case 1: i += 8
            case 5: i += 4
            default: return nil
            }
        }
        return out
    }

    /// Takes every complete framed message off the front of `buffer`.
    static func unframe(_ buffer: inout Data) -> [Data] {
        var out: [Data] = []
        while !buffer.isEmpty {
            let bytes = [UInt8](buffer.prefix(10))
            var i = 0
            guard let n = readVarint(bytes, &i) else { break }
            guard buffer.count >= i + Int(n) else { break }
            out.append(Data(buffer.dropFirst(i).prefix(Int(n))))
            buffer = Data(buffer.dropFirst(i + Int(n)))
        }
        return out
    }
}

// MARK: - TLS socket

/// A TLS connection with our client certificate that hands over each framed message and keeps
/// the server's public key (pairing mixes it into the secret).
@MainActor
final class ProtoSocket {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "house.tv.socket")
    private var buffer = Data()
    private let serverKeyBox = LockedBox<SecKey?>(nil)
    var serverKey: SecKey? { serverKeyBox.value }
    var onMessage: ((Data) -> Void)?
    var onClose: (() -> Void)?
    private(set) var isOpen = false
    private var closed = false

    init(host: String, port: Int, identity: SecIdentity) {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        if let local = sec_identity_create(identity) { sec_protocol_options_set_local_identity(options, local) }
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        let box = serverKeyBox
        // The TV's certificate is its own, self-signed: trust it, and remember its key.
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            if let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate], let first = chain.first {
                box.value = SecCertificateCopyKey(first)
            }
            complete(true)
        }, DispatchQueue(label: "house.tv.verify"))
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 6
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(port)) ?? 6466,
                                  using: NWParameters(tls: tls, tcp: tcp))
    }

    func open(timeout: TimeInterval = 6) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { continuation.resume() }
                case .failed(let error), .waiting(let error):
                    once.run { continuation.resume(throwing: ServiceFailure("The TV did not let House Control in (\(error.localizedDescription))")) }
                case .cancelled: once.run { continuation.resume(throwing: ServiceFailure("The connection to the TV closed")) }
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                once.run { continuation.resume(throwing: ServiceFailure("The TV did not answer")) }
            }
        }
        isOpen = true
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: Task { @MainActor in self?.finish() }
            default: break
            }
        }
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    for message in Proto.unframe(&self.buffer) { self.onMessage?(message) }
                }
                if complete || error != nil { self.finish() } else if self.isOpen { self.receive() }
            }
        }
    }

    func send(_ message: Proto) {
        guard isOpen else { return }
        connection.send(content: message.framed, completion: .contentProcessed { _ in })
    }

    func close() {
        guard !closed else { return }
        closed = true
        isOpen = false
        onMessage = nil
        connection.cancel()
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        isOpen = false
        connection.cancel()
        onClose?()
    }
}

/// A value shared with a callback on another queue.
final class LockedBox<T>: @unchecked Sendable {
    private var stored: T
    private let lock = NSLock()
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// Runs a block once, whichever callback gets there first.
final class OnceFlag: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    func run(_ block: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { block() }
    }
}

/// Waits for the next message that matches, or fails after a while or when the socket closes.
@MainActor
private final class Inbox {
    private var queued: [Proto.Fields] = []
    private var waiter: (match: (Proto.Fields) -> Bool, continuation: CheckedContinuation<Proto.Fields, Error>)?

    func put(_ message: Proto.Fields) {
        if let w = waiter, w.match(message) {
            waiter = nil
            w.continuation.resume(returning: message)
        } else {
            queued.append(message)
        }
    }

    func fail(_ error: Error) {
        waiter?.continuation.resume(throwing: error)
        waiter = nil
    }

    func next(timeout: TimeInterval, where match: @escaping (Proto.Fields) -> Bool) async throws -> Proto.Fields {
        if let i = queued.firstIndex(where: match) { return queued.remove(at: i) }
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.fail(ServiceFailure("The TV did not answer"))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { waiter = (match, $0) }
    }
}

// MARK: - Pairing

/// Pairs with an Android TV: `start` makes the TV show a code, `finish` sends the secret made
/// from it. The TV then trusts the identity's certificate on its remote port.
@MainActor
final class AndroidTVPairing {
    private let host: String
    private let port: Int
    private let identity: AndroidTVIdentity
    private var socket: ProtoSocket?
    private let inbox = Inbox()

    /// Outer message fields: protocol_version 1, status 2, pairing_request 10, its ack 11,
    /// options 20, configuration 30, its ack 31, secret 40, its ack 41.
    private static let ok = 200

    init(host: String, port: Int, identity: AndroidTVIdentity) {
        self.host = host
        self.port = port
        self.identity = identity
    }

    private func outer(_ build: (Proto) -> Void) -> Proto {
        let p = Proto()
        p.int(1, 2).int(2, Self.ok)
        build(p)
        return p
    }

    private func answer(_ field: Int) async throws -> Proto.Fields {
        let message = try await inbox.next(timeout: 10) { $0.has(field) || ($0.ints[2] ?? Self.ok) != Self.ok }
        if let status = message.ints[2], status != Self.ok {
            throw ServiceFailure(status == 402 ? "That is not the code on the TV" : "The TV refused to pair (status \(status))")
        }
        return message
    }

    func start(clientName: String) async throws {
        let socket = ProtoSocket(host: host, port: port, identity: try identity.tls.secIdentity())
        self.socket = socket
        socket.onMessage = { [weak self] data in if let fields = Proto.parse(data) { self?.inbox.put(fields) } }
        socket.onClose = { [weak self] in self?.inbox.fail(ServiceFailure("The TV closed the pairing")) }
        try await socket.open()
        socket.send(outer { $0.message(10) { $0.string(1, "atvremote").string(2, clientName) } })
        _ = try await answer(11)
        // We type the code (input role), six hexadecimal symbols.
        socket.send(outer { $0.message(20) { $0.message(1) { $0.int(1, 3).int(2, 6) }.int(3, 1) } })
        _ = try await answer(20)
        socket.send(outer { $0.message(30) { $0.message(1) { $0.int(1, 3).int(2, 6) }.int(2, 1) } })
        _ = try await answer(31)
    }

    func finish(code: String) async throws {
        guard let socket, socket.isOpen else { throw ServiceFailure("Start pairing again: the TV closed the pairing") }
        let code = code.filter { !$0.isWhitespace }.uppercased()
        guard code.count == 6, let tail = Data(hex: String(code.dropFirst(2))), let check = UInt8(code.prefix(2), radix: 16) else {
            throw ServiceFailure("The code on the TV has six letters and digits")
        }
        guard let mine = identity.tls.publicNumbers, let key = socket.serverKey, let theirs = TLSIdentity.rsaNumbers(key) else {
            throw ServiceFailure("Could not read the TV's certificate")
        }
        var hash = SHA256()
        hash.update(data: mine.modulus)
        hash.update(data: mine.exponent)
        hash.update(data: theirs.modulus)
        hash.update(data: theirs.exponent)
        hash.update(data: tail)
        let secret = Data(hash.finalize())
        // The code's first byte is the hash's: a typo is caught here, before the TV gives up.
        guard secret.first == check else { throw ServiceFailure("That is not the code on the TV") }
        socket.send(outer { $0.message(40) { $0.bytes(1, secret) } })
        _ = try await answer(41)
        socket.close()
    }

    func cancel() {
        socket?.close()
        socket = nil
    }
}

extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        self = out
    }
}

// MARK: - Remote

/// The remote session on port 6466: kept open, it answers the TV's pings and hears what the TV
/// reports by itself (power, volume, the app on screen).
@MainActor
final class AndroidTVSession {
    /// Features both sides agree on: ping 1, keys 2, the keyboard 4 (it also reports the app on
    /// screen), power 32, volume 64, app links 512.
    static let features = 1 | 2 | 4 | 32 | 64 | 512

    private let socket: ProtoSocket
    private(set) var started = false
    private(set) var isOn: Bool?
    private(set) var volume: (level: Int, max: Int, muted: Bool)?
    private(set) var app: String?
    private(set) var model: String?
    private(set) var vendor: String?
    private var imeCounter = 0
    private var fieldCounter = 0
    private var lastHeard = Date()
    private var startWaiters: [CheckedContinuation<Void, Error>] = []
    var onUpdate: (() -> Void)?
    var onClose: (() -> Void)?
    var isAlive: Bool { socket.isOpen && Date().timeIntervalSince(lastHeard) < 20 }

    init(host: String, port: Int, identity: SecIdentity) {
        socket = ProtoSocket(host: host, port: port, identity: identity)
    }

    func open() async throws {
        socket.onMessage = { [weak self] data in self?.handle(data) }
        socket.onClose = { [weak self] in
            guard let self else { return }
            let waiting = self.startWaiters
            self.startWaiters = []
            for w in waiting { w.resume(throwing: ServiceFailure("The TV closed the connection. If it keeps doing so, pair it again.")) }
            self.onClose?()
        }
        try await socket.open()
        // The TV speaks first (its features), then tells whether it is on.
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled, let self, !self.started else { return }
            let waiting = self.startWaiters
            self.startWaiters = []
            for w in waiting { w.resume(throwing: ServiceFailure("The TV did not answer")) }
        }
        defer { timer.cancel() }
        if !started { try await withCheckedThrowingContinuation { startWaiters.append($0) } }
    }

    func close() {
        socket.close()
    }

    private func send(_ build: (Proto) -> Void) {
        let p = Proto()
        build(p)
        socket.send(p)
    }

    private func handle(_ data: Data) {
        lastHeard = Date()
        guard let m = Proto.parse(data) else { return }
        var changed = false
        if let configure = m.message(1) {
            let info = configure.message(2)
            model = info?.string(1)
            vendor = info?.string(2)
            let agreed = (configure.ints[1] ?? Self.features) & Self.features
            send { $0.message(1) { $0.int(1, agreed).message(2) { $0.int(3, 1).string(4, "1").string(5, "atvremote").string(6, "1.0.0") } } }
        } else if m.has(2) {
            send { $0.message(2) { $0.int(1, Self.features) } }
        } else if let ping = m.message(8) {
            send { $0.message(9) { $0.int(1, ping.ints[1] ?? 0) } }
        } else if let start = m.message(40) {
            isOn = (start.ints[1] ?? 0) != 0
            started = true
            changed = true
            let waiting = startWaiters
            startWaiters = []
            for w in waiting { w.resume() }
        } else if let v = m.message(50) {
            volume = (v.ints[7] ?? 0, max(1, v.ints[6] ?? 100), (v.ints[8] ?? 0) != 0)
            changed = true
        } else if let ime = m.message(20) {
            if let info = ime.message(1) {
                if let package = info.string(12), !package.isEmpty, package != app { app = package; changed = true }
                imeCounter = info.ints[1] ?? imeCounter
            }
            fieldCounter = ime.message(2)?.ints[1] ?? fieldCounter
        } else if let show = m.message(22), let field = show.message(2) {
            fieldCounter = field.ints[1] ?? fieldCounter
        } else if let batch = m.message(21) {
            imeCounter = batch.ints[1] ?? imeCounter
            fieldCounter = batch.ints[2] ?? fieldCounter
        }
        if changed { onUpdate?() }
    }

    /// A key press (`code` is Android's KeyEvent code).
    func key(_ code: Int, direction: Int = 3) {
        send { $0.message(10) { $0.int(1, code).int(2, direction) } }
    }

    /// Opens a link on the TV: a web address an app claims ("https://www.youtube.com") or
    /// "market://launch?id=<package>" for an app by its package.
    func link(_ url: String) {
        send { $0.message(90) { $0.string(1, url) } }
    }

    /// Types `text` into the field on screen.
    func text(_ text: String) {
        let n = text.utf16.count
        send { $0.message(21) { $0.int(1, imeCounter).int(2, fieldCounter).message(3) { $0.int(1, 1).message(2) { $0.int(1, n).int(2, n).string(3, text) } } } }
    }
}

// MARK: - Driver

@MainActor
final class AndroidTVDriver: TVDriver {
    var onChange: (() -> Void)?
    let record: TVRecord
    private var session: AndroidTVSession?
    private var opening: Task<AndroidTVSession, Error>?
    private var watching = false

    /// The panel's keys as Android key codes.
    static let keyCodes: [String: Int] = [
        "up": 19, "down": 20, "left": 21, "right": 22, "ok": 23, "back": 4, "home": 3, "menu": 82,
        "info": 165, "guide": 172, "settings": 176, "input": 178,
        "playpause": 85, "play": 126, "pause": 127, "stop": 86, "next": 87, "previous": 88, "rewind": 89, "forward": 90,
        "volumeUp": 24, "volumeDown": 25, "mute": 164, "channelUp": 166, "channelDown": 167, "power": 26,
        "0": 7, "1": 8, "2": 9, "3": 10, "4": 11, "5": 12, "6": 13, "7": 14, "8": 15, "9": 16,
    ]

    init(record: TVRecord) {
        self.record = record
    }

    var model: String? { session?.model }
    var vendor: String? { session?.vendor }

    /// The open session, or a new one.
    func connected() async throws -> AndroidTVSession {
        if let session, session.isAlive { return session }
        session?.close()
        session = nil
        if let opening { return try await opening.value }
        let task = Task { @MainActor [record] () throws -> AndroidTVSession in
            guard let identity = AndroidTVIdentity(secrets: record.secrets) else {
                throw ServiceFailure("Pair this TV again: House Control lost its certificate")
            }
            let made = AndroidTVSession(host: record.host, port: record.port ?? 6466, identity: try identity.tls.secIdentity())
            try await made.open()
            // Volume and the app on screen follow "started" by a moment: wait for them a little.
            for _ in 0..<10 where made.volume == nil {
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            return made
        }
        opening = task
        defer { opening = nil }
        let made = try await task.value
        made.onUpdate = { [weak self] in self?.onChange?() }
        made.onClose = { [weak self, weak made] in
            guard let self, self.session === made else { return }
            self.session = nil
            // A TV that dropped us while watched is asked again after a pause.
            if self.watching {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard let self, self.watching, self.session == nil else { return }
                    _ = try? await self.connected()
                    self.onChange?()
                }
            }
        }
        session = made
        return made
    }

    func read() async throws -> DeviceReading {
        let s = try await connected()
        var tv: [String: Any] = ["on": s.isOn ?? false]
        if let v = s.volume {
            tv["volume"] = Int((Double(v.level) / Double(v.max) * 100).rounded())
            tv["muted"] = v.muted
        }
        if let app = s.app {
            tv["appId"] = app
            tv["app"] = TVVocabulary.appName(app)
        }
        let features: [String: Any] = [
            "power": true, "volume": s.volume == nil ? "steps" : "level", "mute": true,
            "keys": TVVocabulary.keys, "apps": TVVocabulary.androidTVApps, "text": true,
        ]
        return DeviceReading(tv: tv, tvFeatures: features)
    }

    func send(_ patch: [String: Any]) async throws {
        let s = try await connected()
        if let on = patch["on"] as? Bool {
            if let isOn = s.isOn { if isOn != on { s.key(26) } } else { s.key(on ? 224 : 223) } // power, or wake / sleep
        }
        if let target = (patch["volume"] as? NSNumber)?.doubleValue, let v = s.volume {
            // There is no "set the volume": press up or down as many times as it takes.
            let want = Int((max(0, min(100, target)) / 100 * Double(v.max)).rounded())
            let steps = want - v.level
            for _ in 0..<min(abs(steps), 60) {
                s.key(steps > 0 ? 24 : 25)
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }
        if let muted = patch["muted"] as? Bool, muted != (s.volume?.muted ?? !muted) { s.key(164) }
        if let key = patch["key"] as? String {
            guard let code = Self.keyCodes[key] else { throw ServiceFailure("This TV has no \(key) key") }
            s.key(code)
        }
        if let app = patch["app"] as? String, !app.isEmpty {
            s.link(app.contains("://") ? app : "market://launch?id=\(app)")
        }
        if let text = patch["text"] as? String, !text.isEmpty { s.text(text) }
    }

    func watch(_ on: Bool) {
        watching = on
        if on, session == nil { Task { @MainActor [weak self] in _ = try? await self?.connected() } }
    }

    func close() {
        watching = false
        opening?.cancel()
        session?.close()
        session = nil
    }
}
