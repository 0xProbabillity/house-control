import Foundation
import Network
import CryptoKit
import OSLog

// Apple TV over the local network (tvOS 15–18+):
// - AirPlay 2 + MRP tunnel on port 7000 (`_airplay._tcp`): 4-digit PIN pairing (HAP SRP-6a),
//   RTSP + HAP encrypted Event/DataStream channels carrying Media Remote Protocol protobufs for
//   power state, wake/sleep, navigation & media keys, volume/mute, foreground app, and now-playing.
// - Companion Link (`_companion-link._tcp`, ephemeral port): second 4-digit PIN pairing for
//   listing/launching installed apps, typing text into focused fields (RTI), native sleep/wake,
//   and channel/guide keys.

// MARK: - Device Info

enum AppleTVInfo {
    static let models: [String: String] = [
        "AppleTV2,1": "Apple TV (2nd gen)",
        "AppleTV3,1": "Apple TV (3rd gen)",
        "AppleTV3,2": "Apple TV (3rd gen)",
        "AppleTV5,3": "Apple TV HD",
        "AppleTV6,2": "Apple TV 4K",
        "AppleTV11,1": "Apple TV 4K (2nd gen)",
        "AppleTV14,1": "Apple TV 4K (3rd gen)",
    ]

    static func modelName(_ raw: String) -> String {
        models[raw] ?? raw
    }

    static func isAppleTVModel(_ raw: String?) -> Bool {
        raw?.hasPrefix("AppleTV") == true
    }

    static func parse(_ data: Data) -> (name: String?, model: String?, rawModel: String?, mac: String?)? {
        guard let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            return nil
        }
        let rawModel = plist["model"] as? String
        guard isAppleTVModel(rawModel) else { return nil }
        let name = (plist["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let model = rawModel.map(modelName)
        let mac = (plist["macAddress"] as? String).flatMap { WakeOnLAN.packet(mac: $0) == nil ? nil : $0 }
        return (name, model, rawModel, mac)
    }

    static func fetch(host: String, port: Int = 7000, timeout: TimeInterval = 3) async -> (name: String?, model: String?, rawModel: String?, mac: String?)? {
        guard let data = await TVNet.get(TVNet.base(host, port) + "/info", timeout: timeout) else { return nil }
        return parse(data)
    }
}

// MARK: - AirPlay HTTP / RTSP TCP connection

/// Persistent HTTP/RTSP connection over TCP with optional HAPSession encryption and serialized requests.
@MainActor
final class AirPlayHTTP {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "house.tv.airplay")
    private var buffer = Data()
    private var session = HAPSession()
    private(set) var isOpen = false
    private var closed = false
    private var busy = false
    private var turnWaiters: [CheckedContinuation<Void, Never>] = []
    private var responseWaiter: CheckedContinuation<(status: Int, headers: [String: String], body: Data), Error>?

    var onClose: (() -> Void)?

    init(host: String, port: Int = 7000) {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 6
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? 7000
        connection = NWConnection(host: NWEndpoint.Host(bare), port: nwPort, using: NWParameters(tls: nil, tcp: tcp))
    }

    var localIP: String {
        if case .hostPort(let host, _) = connection.currentPath?.localEndpoint {
            var s = "\(host)"
            if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
            if !s.isEmpty { return s }
        }
        return "127.0.0.1"
    }

    func open(timeout: TimeInterval = 6) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let once = OnceFlag()
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        once.run { continuation.resume() }
                    case .failed(let error), .waiting(let error):
                        once.run { continuation.resume(throwing: ServiceFailure("Apple TV did not answer (\(error.localizedDescription))")) }
                    case .cancelled:
                        once.run { continuation.resume(throwing: ServiceFailure("Apple TV connection closed")) }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    once.run { continuation.resume(throwing: ServiceFailure("Apple TV did not answer")) }
                }
            }
        } onCancel: {
            connection.cancel()
        }
        isOpen = true
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task { @MainActor in self?.finish() }
            default:
                break
            }
        }
        receive()
    }

    func enableEncryption(outputKey: Data, inputKey: Data) {
        session.enable(outputKey: outputKey, inputKey: inputKey)
    }

    static func formatRequest(method: String, uri: String, protocolVersion: String = "HTTP/1.1",
                              headers: [(String, String)], body: Data? = nil) -> Data {
        var lines = ["\(method) \(uri) \(protocolVersion)"]
        let lowerNames = Set(headers.map { $0.0.lowercased() })
        if !lowerNames.contains("user-agent") {
            lines.append("User-Agent: AirPlay/550.10")
        }
        if let body, !body.isEmpty, !lowerNames.contains("content-length") {
            lines.append("Content-Length: \(body.count)")
        }
        for (name, value) in headers {
            lines.append("\(name): \(value)")
        }
        var out = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if let body, !body.isEmpty { out.append(body) }
        return out
    }

    static func parseResponse(_ buffer: inout Data) -> (status: Int, headers: [String: String], body: Data)? {
        let separator = Data("\r\n\r\n".utf8)
        guard let range = buffer.range(of: separator) else { return nil }
        let headData = buffer[buffer.startIndex..<range.lowerBound]
        let headText = String(decoding: headData, as: UTF8.self)
        let lines = headText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, let status = Int(parts[1]) else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }
        let bodyStart = range.upperBound
        let contentLength = headers["content-length"].flatMap(Int.init) ?? 0
        guard buffer.distance(from: bodyStart, to: buffer.endIndex) >= contentLength else { return nil }
        let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
        let body = Data(buffer[bodyStart..<bodyEnd])
        buffer = Data(buffer[bodyEnd...])
        return (status, headers, body)
    }

    private func acquireTurn() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { turnWaiters.append($0) }
    }

    private func releaseTurn() {
        if turnWaiters.isEmpty {
            busy = false
        } else {
            let next = turnWaiters.removeFirst()
            next.resume()
        }
    }

    func request(method: String, uri: String, protocolVersion: String = "HTTP/1.1",
                 headers: [(String, String)] = [], body: Data? = nil, timeout: TimeInterval = 6) async throws -> (status: Int, headers: [String: String], body: Data) {
        await acquireTurn()
        defer { releaseTurn() }
        guard isOpen else { throw ServiceFailure("Apple TV connection closed") }

        let raw = Self.formatRequest(method: method, uri: uri, protocolVersion: protocolVersion, headers: headers, body: body)
        let wire = try session.encrypt(raw)
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let waiter = self?.responseWaiter else { return }
            self?.responseWaiter = nil
            waiter.resume(throwing: ServiceFailure("Apple TV did not answer"))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                responseWaiter = continuation
                connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                    guard error != nil else { return }
                    Task { @MainActor in self?.finish() }
                })
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                let waiter = self?.responseWaiter
                self?.responseWaiter = nil
                waiter?.resume(throwing: CancellationError())
            }
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self else { return }
                if let data, !data.isEmpty {
                    do {
                        let plain = try self.session.decrypt(data)
                        self.buffer.append(plain)
                        if let parsed = Self.parseResponse(&self.buffer) {
                            let waiter = self.responseWaiter
                            self.responseWaiter = nil
                            waiter?.resume(returning: parsed)
                        }
                    } catch {
                        self.finish()
                        return
                    }
                }
                if complete || error != nil {
                    self.finish()
                } else if self.isOpen {
                    self.receive()
                }
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        isOpen = false
        onClose = nil
        let waiter = responseWaiter
        responseWaiter = nil
        waiter?.resume(throwing: ServiceFailure("Apple TV connection closed"))
        connection.cancel()
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        isOpen = false
        let waiter = responseWaiter
        responseWaiter = nil
        waiter?.resume(throwing: ServiceFailure("Apple TV connection closed"))
        connection.cancel()
        onClose?()
    }
}

// MARK: - AirPlay 2 Event & DataStream channels

/// Event channel (`eventPort`) opened by AirPlay 2 SETUP #1; replies 200 OK to Apple TV event requests.
@MainActor
final class AirPlayEventChannel {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "house.tv.airplay.events")
    private let session = HAPSession()
    private var buffer = Data()
    private var closed = false

    init(host: String, port: Int, outputKey: Data, inputKey: Data) {
        session.enable(outputKey: outputKey, inputKey: inputKey)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 5
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        connection = NWConnection(host: NWEndpoint.Host(bare), port: NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? 7000, using: NWParameters(tls: nil, tcp: tcp))
    }

    func open(timeout: TimeInterval = 5) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { continuation.resume() }
                case .failed(let error), .waiting(let error): once.run { continuation.resume(throwing: error) }
                case .cancelled: once.run { continuation.resume(throwing: ServiceFailure("AirPlay event channel closed")) }
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                once.run { continuation.resume(throwing: ServiceFailure("AirPlay event channel timed out")) }
            }
        }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: Task { @MainActor in self?.close() }
            default: break
            }
        }
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, !self.closed else { return }
                if let data, !data.isEmpty {
                    do {
                        self.buffer.append(try self.session.decrypt(data))
                        while let reply = self.consumeRequest() {
                            if let wire = try? self.session.encrypt(reply) {
                                self.connection.send(content: wire, completion: .contentProcessed { _ in })
                            }
                        }
                    } catch {
                        self.close()
                        return
                    }
                }
                if complete || error != nil { self.close() } else { self.receive() }
            }
        }
    }

    private func consumeRequest() -> Data? {
        let separator = Data("\r\n\r\n".utf8)
        guard let range = buffer.range(of: separator) else { return nil }
        let head = String(decoding: buffer[buffer.startIndex..<range.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            if let colon = line.firstIndex(of: ":") {
                headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let bodyLen = headers["content-length"].flatMap(Int.init) ?? 0
        guard buffer.distance(from: range.upperBound, to: buffer.endIndex) >= bodyLen else { return nil }
        buffer = Data(buffer[buffer.index(range.upperBound, offsetBy: bodyLen)...])

        let proto = lines.first?.split(separator: " ").last.map(String.init) ?? "RTSP/1.0"
        var reply = ["\(proto) 200 OK", "Content-Length: 0", "Audio-Latency: 0"]
        if let server = headers["server"] { reply.append("Server: \(server)") }
        if let cseq = headers["cseq"] { reply.append("CSeq: \(cseq)") }
        return Data((reply.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    func close() {
        guard !closed else { return }
        closed = true
        connection.cancel()
    }
}

/// DataStream channel (`dataPort`) opened by AirPlay 2 SETUP #2; transports MRP protobufs inside binary plists.
@MainActor
final class AirPlayDataStreamChannel {
    static let headerLength = 32

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "house.tv.airplay.data")
    private let session = HAPSession()
    private var buffer = Data()
    private var sendSeqNo = UInt64.random(in: 0x1_0000_0000...0x1_FFFF_FFFF)
    private var closed = false

    var onProtobuf: ((Data) -> Void)?
    var onClose: (() -> Void)?

    init(host: String, port: Int, outputKey: Data, inputKey: Data) {
        session.enable(outputKey: outputKey, inputKey: inputKey)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 5
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        connection = NWConnection(host: NWEndpoint.Host(bare), port: NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? 7000, using: NWParameters(tls: nil, tcp: tcp))
    }

    static func encodeFrame(type: String, command: String, seqno: UInt64, payload: Data) -> Data {
        var out = Data(capacity: headerLength + payload.count)
        var sizeBE = UInt32(headerLength + payload.count).bigEndian
        out.append(withUnsafeBytes(of: &sizeBE) { Data($0) })
        let typeBytes = Array(type.utf8.prefix(12))
        out.append(contentsOf: typeBytes)
        if typeBytes.count < 12 { out.append(contentsOf: [UInt8](repeating: 0, count: 12 - typeBytes.count)) }
        let cmdBytes = Array(command.utf8.prefix(4))
        out.append(contentsOf: cmdBytes)
        if cmdBytes.count < 4 { out.append(contentsOf: [UInt8](repeating: 0, count: 4 - cmdBytes.count)) }
        var seqBE = seqno.bigEndian
        out.append(withUnsafeBytes(of: &seqBE) { Data($0) })
        out.append(contentsOf: [0, 0, 0, 0])
        out.append(payload)
        return out
    }

    static func decodeFrame(_ buffer: inout Data) -> (type: String, command: String, seqno: UInt64, payload: Data)? {
        guard buffer.count >= headerLength else { return nil }
        let b = [UInt8](buffer.prefix(headerLength))
        let size = (Int(b[0]) << 24) | (Int(b[1]) << 16) | (Int(b[2]) << 8) | Int(b[3])
        guard size >= headerLength else { return nil }
        guard buffer.count >= size else { return nil }

        let typeEnd = b[4..<16].firstIndex(of: 0) ?? 16
        let cmdEnd = b[16..<20].firstIndex(of: 0) ?? 20
        let type = String(decoding: b[4..<typeEnd], as: UTF8.self)
        let command = String(decoding: b[16..<cmdEnd], as: UTF8.self)
        var seqno: UInt64 = 0
        for i in 20..<28 { seqno = (seqno << 8) | UInt64(b[i]) }
        let payload = Data(buffer.dropFirst(headerLength).prefix(size - headerLength))
        buffer = Data(buffer.dropFirst(size))
        return (type, command, seqno, payload)
    }

    static func encodeMRPData(_ messages: [Data]) -> Data {
        var out = Data()
        for message in messages {
            out.append(Proto.varint(UInt64(message.count)))
            out.append(message)
        }
        return out
    }

    static func decodeMRPData(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var out: [Data] = []
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x08 {
                out.append(Data(bytes[i...]))
                break
            }
            guard let len = Proto.readVarint(bytes, &i), i + Int(len) <= bytes.count else { break }
            out.append(Data(bytes[i..<(i + Int(len))]))
            i += Int(len)
        }
        return out
    }

    func open(timeout: TimeInterval = 5) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { continuation.resume() }
                case .failed(let error), .waiting(let error): once.run { continuation.resume(throwing: error) }
                case .cancelled: once.run { continuation.resume(throwing: ServiceFailure("AirPlay data channel closed")) }
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                once.run { continuation.resume(throwing: ServiceFailure("AirPlay data channel timed out")) }
            }
        }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: Task { @MainActor in self?.finish() }
            default: break
            }
        }
        receive()
    }

    func sendProtobuf(_ raw: Data) throws {
        guard !closed else { throw ServiceFailure("Apple TV connection closed") }
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["params": ["data": Self.encodeMRPData([raw])]],
            format: .binary,
            options: 0
        )
        let frame = Self.encodeFrame(type: "sync", command: "comm", seqno: sendSeqNo, payload: plist)
        let wire = try session.encrypt(frame)
        connection.send(content: wire, completion: .contentProcessed { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in self?.finish() }
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, !self.closed else { return }
                if let data, !data.isEmpty {
                    do {
                        self.buffer.append(try self.session.decrypt(data))
                        while let frame = Self.decodeFrame(&self.buffer) {
                            if let plist = (try? PropertyListSerialization.propertyList(from: frame.payload, format: nil)) as? [String: Any],
                               let params = plist["params"] as? [String: Any],
                               let mrpBytes = params["data"] as? Data {
                                for msg in Self.decodeMRPData(mrpBytes) {
                                    self.onProtobuf?(msg)
                                }
                            }
                            if frame.type.hasPrefix("sync") {
                                let reply = Self.encodeFrame(type: "rply", command: "", seqno: frame.seqno, payload: Data())
                                if let wire = try? self.session.encrypt(reply) {
                                    self.connection.send(content: wire, completion: .contentProcessed { _ in })
                                }
                            }
                        }
                    } catch {
                        self.finish()
                        return
                    }
                }
                if complete || error != nil { self.finish() } else { self.receive() }
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        onProtobuf = nil
        onClose = nil
        connection.cancel()
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        onClose?()
    }
}

// MARK: - MRP protobuf codec & state

/// Wire-level protobuf builder/reader supporting repeated length-delimited fields and 32/64-bit floats.
final class MRPWire {
    private(set) var data = Data()

    @discardableResult
    func int(_ field: Int, _ value: Int) -> MRPWire {
        data += Proto.varint(UInt64(field << 3)) + Proto.varint(UInt64(bitPattern: Int64(value)))
        return self
    }

    @discardableResult
    func bool(_ field: Int, _ value: Bool) -> MRPWire {
        int(field, value ? 1 : 0)
    }

    @discardableResult
    func float(_ field: Int, _ value: Float) -> MRPWire {
        data += Proto.varint(UInt64((field << 3) | 5))
        var le = value.bitPattern.littleEndian
        data += withUnsafeBytes(of: &le) { Data($0) }
        return self
    }

    @discardableResult
    func double(_ field: Int, _ value: Double) -> MRPWire {
        data += Proto.varint(UInt64((field << 3) | 1))
        var le = value.bitPattern.littleEndian
        data += withUnsafeBytes(of: &le) { Data($0) }
        return self
    }

    @discardableResult
    func bytes(_ field: Int, _ value: Data) -> MRPWire {
        data += Proto.varint(UInt64((field << 3) | 2)) + Proto.varint(UInt64(value.count)) + value
        return self
    }

    @discardableResult
    func string(_ field: Int, _ value: String) -> MRPWire {
        bytes(field, Data(value.utf8))
    }

    @discardableResult
    func message(_ field: Int, _ build: (MRPWire) -> Void) -> MRPWire {
        let inner = MRPWire()
        build(inner)
        return bytes(field, inner.data)
    }

    struct Fields {
        var ints: [Int: Int] = [:]
        var floats: [Int: Float] = [:]
        var doubles: [Int: Double] = [:]
        var blobs: [Int: [Data]] = [:]

        func message(_ field: Int) -> Fields? { blobs[field]?.last.flatMap { MRPWire.parse($0) } }
        func messages(_ field: Int) -> [Fields] { (blobs[field] ?? []).compactMap { MRPWire.parse($0) } }
        func string(_ field: Int) -> String? { blobs[field]?.last.flatMap { String(data: $0, encoding: .utf8) } }
        func bool(_ field: Int) -> Bool? { ints[field].map { $0 != 0 } }
    }

    static func parse(_ data: Data) -> Fields? {
        let bytes = [UInt8](data)
        var i = 0
        var out = Fields()
        while i < bytes.count {
            guard let key = Proto.readVarint(bytes, &i) else { return nil }
            let field = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let v = Proto.readVarint(bytes, &i) else { return nil }
                out.ints[field] = Int(truncatingIfNeeded: v)
            case 1:
                guard i + 8 <= bytes.count else { return nil }
                var raw: UInt64 = 0
                for j in 0..<8 { raw |= UInt64(bytes[i + j]) << (8 * j) }
                out.doubles[field] = Double(bitPattern: raw)
                i += 8
            case 2:
                guard let n = Proto.readVarint(bytes, &i), n <= UInt64(bytes.count - i) else { return nil }
                out.blobs[field, default: []].append(Data(bytes[i..<(i + Int(n))]))
                i += Int(n)
            case 5:
                guard i + 4 <= bytes.count else { return nil }
                var raw: UInt32 = 0
                for j in 0..<4 { raw |= UInt32(bytes[i + j]) << (8 * j) }
                out.floats[field] = Float(bitPattern: raw)
                i += 4
            default:
                return nil
            }
        }
        return out
    }
}

enum MRPCodec {
    // ProtocolMessage.Type values
    static let msgSendCommand = 1
    static let msgSendCommandResult = 2
    static let msgSetState = 4
    static let msgSendHIDEvent = 8
    static let msgDeviceInfo = 15
    static let msgClientUpdatesConfig = 16
    static let msgVolumeControlAvailability = 17
    static let msgGetKeyboardSession = 24
    static let msgDeviceInfoUpdate = 37
    static let msgSetConnectionState = 38
    static let msgWakeDevice = 41
    static let msgGeneric = 42
    static let msgSetNowPlayingClient = 46
    static let msgSetNowPlayingPlayer = 47
    static let msgSetVolume = 51
    static let msgVolumeDidChange = 52
    static let msgRemoveClient = 53
    static let msgRemovePlayer = 54
    static let msgUpdateClient = 55
    static let msgUpdateContentItem = 56
    static let msgUpdatePlayer = 58
    static let msgVolumeCapabilitiesDidChange = 64
    static let msgSetDefaultSupportedCommands = 72
    static let msgPlayerClientProperties = 104

    // ProtocolMessage extension field tags
    static let extSendCommand = 6
    static let extSendCommandResult = 7
    static let extSetState = 9
    static let extSendHIDEvent = 13
    static let extDeviceInfo = 20
    static let extClientUpdatesConfig = 21
    static let extVolumeControlAvailability = 22
    static let extGetKeyboardSession = 29
    static let extSetConnectionState = 42
    static let extWakeDevice = 45
    static let extGeneric = 46
    static let extSetNowPlayingClient = 50
    static let extSetNowPlayingPlayer = 51
    static let extSetVolume = 55
    static let extVolumeDidChange = 56
    static let extRemoveClient = 57
    static let extRemovePlayer = 58
    static let extUpdateClient = 59
    static let extUpdateContentItem = 60
    static let extUpdatePlayer = 62
    static let extVolumeCapabilitiesDidChange = 68
    static let extSetDefaultSupportedCommands = 75
    static let extPlayerClientProperties = 86

    // CommandInfo_pb2.Command
    static let cmdPlay = 1
    static let cmdPause = 2
    static let cmdTogglePlayPause = 3
    static let cmdStop = 4
    static let cmdNextTrack = 5
    static let cmdPreviousTrack = 6
    static let cmdSkipForward = 18
    static let cmdSkipBackward = 19

    static let hidKeys: [String: (page: UInt16, usage: UInt16)] = [
        "up": (1, 0x8C),
        "down": (1, 0x8D),
        "left": (1, 0x8B),
        "right": (1, 0x8A),
        "ok": (1, 0x89),
        "back": (1, 0x86),
        "home": (12, 0x40),
        "menu": (12, 0x60),
        "stop": (12, 0xB7),
        "next": (12, 0xB5),
        "previous": (12, 0xB6),
        "volumeUp": (12, 0xE9),
        "volumeDown": (12, 0xEA),
    ]

    static func envelope(type: Int, identifier: String? = nil, extField: Int? = nil,
                         buildExt: ((MRPWire) -> Void)? = nil) -> Data {
        let w = MRPWire()
        w.int(1, type)
        if let identifier { w.string(2, identifier) }
        w.int(4, 0) // errorCode = NoError
        if let extField, let buildExt, extField < 85 {
            w.message(extField, buildExt)
        }
        w.string(85, UUID().uuidString.uppercased())
        if let extField, let buildExt, extField >= 85 {
            w.message(extField, buildExt)
        }
        return w.data
    }

    static func deviceInfo(identifier: String, clientId: String, name: String = "House Control") -> Data {
        envelope(type: msgDeviceInfo, identifier: identifier, extField: extDeviceInfo) { info in
            info.string(1, clientId)
            info.string(2, name)
            info.string(3, "iPhone")
            info.string(4, "21A329")
            info.string(5, "com.apple.TVRemote")
            info.string(6, "344.28")
            info.int(7, 1)
            info.int(8, 108)
            info.bool(9, true)
            info.bool(10, true)
            info.string(12, "com.apple.TVMusic")
            info.bool(13, true)
            info.bool(14, true)
            info.bool(15, true)
            info.int(17, 2)
            info.int(21, 1) // iPhone
            info.int(22, 1) // logicalDeviceCount
        }
    }

    static func setConnectionStateConnected() -> Data {
        envelope(type: msgSetConnectionState, extField: extSetConnectionState) { $0.int(1, 2) }
    }

    static func clientUpdatesConfig(identifier: String) -> Data {
        envelope(type: msgClientUpdatesConfig, identifier: identifier, extField: extClientUpdatesConfig) {
            $0.bool(1, true).bool(2, false).bool(3, true).bool(4, true).bool(5, true)
        }
    }

    static func getKeyboardSession(identifier: String) -> Data {
        envelope(type: msgGetKeyboardSession, identifier: identifier)
    }

    static func wakeDevice() -> Data {
        envelope(type: msgWakeDevice, extField: extWakeDevice) { _ in }
    }

    static func generic(identifier: String) -> Data {
        envelope(type: msgGeneric, identifier: identifier, extField: extGeneric) { _ in }
    }

    static func hidEventData(usagePage: UInt16, usage: UInt16, down: Bool) -> Data {
        var out = Data(hex: "438922cf08020000"
            + "0000000000000000010000000000000002000000200000000300000001000000000000")!
        let downFlag: UInt16 = down ? 1 : 0
        for value in [usagePage, usage, downFlag] {
            var be = value.bigEndian
            out.append(withUnsafeBytes(of: &be) { Data($0) })
        }
        out.append(Data(hex: "0000000000000001000000")!)
        return out
    }

    static func sendHIDEvent(usagePage: UInt16, usage: UInt16, down: Bool) -> Data {
        envelope(type: msgSendHIDEvent, extField: extSendHIDEvent) {
            $0.bytes(1, hidEventData(usagePage: usagePage, usage: usage, down: down))
        }
    }

    static func sendCommand(_ command: Int, identifier: String, skipInterval: Float? = nil) -> Data {
        envelope(type: msgSendCommand, identifier: identifier, extField: extSendCommand) { msg in
            msg.int(1, command)
            if let skipInterval {
                msg.message(2) { $0.float(5, skipInterval) }
            }
        }
    }

    static func setVolume(_ volume: Float, deviceUID: String) -> Data {
        envelope(type: msgSetVolume, extField: extSetVolume) {
            $0.float(1, volume).string(2, deviceUID)
        }
    }
}

/// Tracks MRP power, now-playing client/player, metadata, and volume state from incoming protobufs.
struct MRPState {
    struct Item {
        var identifier: String
        var title: String?
        var artist: String?
        var seriesName: String?
        var playbackRate: Float?
    }

    struct Player {
        var identifier: String
        var playbackState: Int?
        var playbackStateTimestamp: Double?
        var items: [Item] = []
        var location: Int = 0
        var enabledCommands: Set<Int> = []
    }

    struct Client {
        var bundleId: String
        var displayName: String?
        var activePlayerId: String?
        var players: [String: Player] = [:]
        var defaultCommands: Set<Int> = []
        var lastPlayingTimestamp: Double?
    }

    private(set) var isOn: Bool?
    private(set) var deviceUID: String?
    private(set) var modelID: String?
    private(set) var deviceName: String?
    private(set) var volumeAvailable = false
    private(set) var volumeAbsolute = false
    private(set) var volumeRelative = false
    private(set) var volume: Int?

    private var clients: [String: Client] = [:]
    private var activeClientId: String?
    private var nowPlayingClientReceived = false
    private(set) var clientGeneration = 0

    private struct Snapshot: Equatable {
        var isOn: Bool?
        var appId: String?
        var appName: String?
        var playing: String
        var title: String?
        var volume: Int?
        var volumeAbsolute: Bool
        var volumeAvailable: Bool
    }

    private var snapshot: Snapshot {
        Snapshot(isOn: isOn, appId: appId, appName: appName, playing: playing, title: title,
                 volume: volume, volumeAbsolute: volumeAbsolute, volumeAvailable: volumeAvailable)
    }

    private static func clientBundleId(_ msg: MRPWire.Fields) -> String? {
        if let b = msg.string(2), !b.isEmpty { return b }
        if let parent = msg.string(3), !parent.isEmpty { return parent }
        return nil
    }

    var appId: String? {
        guard let activeClientId, !activeClientId.isEmpty else { return nil }
        return activeClientId
    }

    var clientDisplayName: String? {
        guard let id = appId, let display = clients[id]?.displayName, !display.isEmpty else { return nil }
        return display
    }

    var appName: String? {
        clientDisplayName ?? appId.map(TVVocabulary.appName)
    }

    private var activePlayer: Player? {
        guard let id = activeClientId, let client = clients[id] else { return nil }
        let playerId = client.activePlayerId ?? "MediaRemote-DefaultPlayer"
        return client.players[playerId]
    }

    private var activeItem: Item? {
        guard let p = activePlayer, p.location >= 0, p.location < p.items.count else { return nil }
        return p.items[p.location]
    }

    var playing: String {
        guard let p = activePlayer, let raw = p.playbackState else { return "idle" }
        switch raw {
        case 1, 5, 4: return "playing" // Playing, Seeking, Interrupted
        case 2: return activeItem != nil ? "paused" : "idle"
        default: return "idle"
        }
    }

    var title: String? {
        guard let item = activeItem, let t = item.title, !t.isEmpty else { return nil }
        let by = [item.seriesName, item.artist].compactMap { $0 }.first { !$0.isEmpty && $0 != t }
        return by.map { "\($0) · \(t)" } ?? t
    }

    var supportsTogglePlayPause: Bool {
        if let p = activePlayer, p.enabledCommands.contains(MRPCodec.cmdTogglePlayPause) { return true }
        if let id = activeClientId, clients[id]?.defaultCommands.contains(MRPCodec.cmdTogglePlayPause) == true { return true }
        return false
    }

    /// Drops an idle `activeClientId` when returning to the Apple TV Home Screen via remote control.
    mutating func clearIdleActiveClient() -> Bool {
        guard playing == "idle", activeClientId != nil else { return false }
        activeClientId = nil
        clientGeneration += 1
        return true
    }

    /// Applies one `ProtocolMessage` and returns `true` when user-visible TV state changed.
    @discardableResult
    mutating func apply(_ fields: MRPWire.Fields) -> Bool {
        let before = snapshot
        guard let type = fields.ints[1] else { return false }

        switch type {
        case MRPCodec.msgDeviceInfo, MRPCodec.msgDeviceInfoUpdate:
            if let info = fields.message(MRPCodec.extDeviceInfo) {
                if let name = info.string(2), !name.isEmpty { deviceName = name }
                let cluster = info.string(35).flatMap { $0.isEmpty ? nil : $0 }
                let uid = info.string(19).flatMap { $0.isEmpty ? nil : $0 }
                if let resolved = cluster ?? uid { deviceUID = resolved }
                if let model = info.string(39), !model.isEmpty { modelID = model }
                if let count = info.ints[22] { isOn = count >= 1 }
            }

        case MRPCodec.msgVolumeControlAvailability:
            if let v = fields.message(MRPCodec.extVolumeControlAvailability) {
                updateVolumeCapabilities(v)
            }

        case MRPCodec.msgVolumeCapabilitiesDidChange:
            if let v = fields.message(MRPCodec.extVolumeCapabilitiesDidChange) {
                let targetUID = v.string(4)
                if targetUID == nil || targetUID == deviceUID, let cap = v.message(1) {
                    updateVolumeCapabilities(cap)
                }
            }

        case MRPCodec.msgVolumeDidChange:
            if let v = fields.message(MRPCodec.extVolumeDidChange) {
                let targetUID = v.string(3)
                if (targetUID == nil || targetUID == deviceUID), let level = v.floats[1] {
                    volume = Int((max(0, min(1, Double(level))) * 100).rounded())
                }
            }

        case MRPCodec.msgSetNowPlayingClient:
            if let msg = fields.message(MRPCodec.extSetNowPlayingClient), let client = msg.message(1) {
                if let bundle = Self.clientBundleId(client) {
                    nowPlayingClientReceived = true
                    upsertClient(client)
                    activeClientId = bundle
                } else {
                    activeClientId = nil
                }
                clientGeneration += 1
            }

        case MRPCodec.msgUpdateClient:
            if let msg = fields.message(MRPCodec.extUpdateClient), let client = msg.message(1) {
                upsertClient(client)
            }

        case MRPCodec.msgRemoveClient:
            if let msg = fields.message(MRPCodec.extRemoveClient), let client = msg.message(1),
               let bundle = Self.clientBundleId(client) {
                clients.removeValue(forKey: bundle)
                if activeClientId == bundle {
                    activeClientId = nil
                    clientGeneration += 1
                }
            }

        case MRPCodec.msgSetNowPlayingPlayer:
            if let msg = fields.message(MRPCodec.extSetNowPlayingPlayer), let path = msg.message(1),
               let clientMsg = path.message(2), let bundle = Self.clientBundleId(clientMsg) {
                upsertClient(clientMsg)
                let pid = path.message(3)?.string(1) ?? ""
                clients[bundle]?.activePlayerId = pid.isEmpty ? nil : pid
                if !pid.isEmpty, clients[bundle]?.players[pid] == nil {
                    clients[bundle]?.players[pid] = Player(identifier: pid)
                }
                // tvOS 27.2+ omits SetNowPlayingClient and only sends SetNowPlayingPlayer / SetState.
                // Guard against idle system clients overwriting an app with a recorded lastPlayingTimestamp.
                if !nowPlayingClientReceived
                    && (activeClientId == nil || activeClientId.flatMap { clients[$0]?.lastPlayingTimestamp } == nil) {
                    activeClientId = bundle
                    clientGeneration += 1
                }
            }

        case MRPCodec.msgRemovePlayer:
            if let msg = fields.message(MRPCodec.extRemovePlayer), let path = msg.message(1),
               let bundle = path.message(2).flatMap(Self.clientBundleId),
               let pid = path.message(3)?.string(1) {
                clients[bundle]?.players.removeValue(forKey: pid)
                if clients[bundle]?.activePlayerId == pid {
                    clients[bundle]?.activePlayerId = nil
                }
            }

        case MRPCodec.msgSetState:
            if let state = fields.message(MRPCodec.extSetState) {
                applySetState(state)
            }

        case MRPCodec.msgSetDefaultSupportedCommands:
            if let msg = fields.message(MRPCodec.extSetDefaultSupportedCommands) {
                let path = msg.message(9)
                let clientMsg = path?.message(2)
                let bundle = clientMsg.flatMap(Self.clientBundleId) ?? msg.string(4).flatMap { $0.isEmpty ? nil : $0 }
                if let bundle {
                    if let clientMsg { upsertClient(clientMsg) }
                    if clients[bundle] == nil { clients[bundle] = Client(bundleId: bundle) }
                    let name = clientMsg?.string(7).flatMap { $0.isEmpty ? nil : $0 }
                        ?? msg.string(5).flatMap { $0.isEmpty ? nil : $0 }
                    if let name, (clients[bundle]?.displayName?.isEmpty ?? true) {
                        clients[bundle]?.displayName = name
                    }
                    let parsed = parseSupportedCommands(msg.message(2))
                    clients[bundle]?.defaultCommands = parsed
                }
            }

        case MRPCodec.msgUpdatePlayer:
            if let msg = fields.message(MRPCodec.extUpdatePlayer), let path = msg.message(1) {
                upsertPlayerPath(path)
            }

        case MRPCodec.msgPlayerClientProperties:
            if let msg = fields.message(MRPCodec.extPlayerClientProperties), let path = msg.message(1) {
                upsertPlayerPath(path)
                if let clientMsg = path.message(2), let bundle = Self.clientBundleId(clientMsg),
                   let ts = msg.doubles[2], ts > 0 {
                    let prevTs = clients[bundle]?.lastPlayingTimestamp ?? 0
                    clients[bundle]?.lastPlayingTimestamp = max(prevTs, ts)
                    let pid = path.message(3)?.string(1).flatMap { $0.isEmpty ? nil : $0 }
                    if self.playing != "playing" {
                        if activeClientId == nil {
                            activeClientId = bundle
                            if let pid { clients[bundle]?.activePlayerId = pid }
                            clientGeneration += 1
                        } else if activeClientId != bundle,
                                  let activeTs = activeClientId.flatMap({ clients[$0]?.lastPlayingTimestamp }),
                                  ts > activeTs {
                            activeClientId = bundle
                            if let pid { clients[bundle]?.activePlayerId = pid }
                            clientGeneration += 1
                        } else if activeClientId == bundle,
                                  let best = clients.values
                                      .filter({ $0.bundleId != bundle && ($0.lastPlayingTimestamp ?? 0) > ts })
                                      .max(by: { ($0.lastPlayingTimestamp ?? 0) < ($1.lastPlayingTimestamp ?? 0) }) {
                            activeClientId = best.bundleId
                            if clients[best.bundleId]?.activePlayerId == nil, best.players.count == 1 {
                                clients[best.bundleId]?.activePlayerId = best.players.keys.first
                            }
                            clientGeneration += 1
                        }
                    }
                }
            }

        case MRPCodec.msgUpdateContentItem:
            if let msg = fields.message(MRPCodec.extUpdateContentItem),
               let path = msg.message(2), let bundle = path.message(2).flatMap(Self.clientBundleId),
               let pid = path.message(3)?.string(1) {
                let updated = msg.messages(1).compactMap(parseContentItem)
                if var player = clients[bundle]?.players[pid] {
                    for u in updated {
                        if let idx = player.items.firstIndex(where: { $0.identifier == u.identifier }) {
                            if let t = u.title { player.items[idx].title = t }
                            if let a = u.artist { player.items[idx].artist = a }
                            if let s = u.seriesName { player.items[idx].seriesName = s }
                            if let r = u.playbackRate { player.items[idx].playbackRate = r }
                        }
                    }
                    clients[bundle]?.players[pid] = player
                }
            }

        default:
            break
        }

        return snapshot != before
    }

    private mutating func updateVolumeCapabilities(_ msg: MRPWire.Fields) {
        volumeAvailable = msg.bool(1) ?? false
        let cap = msg.ints[2] ?? 0
        volumeAbsolute = (cap == 2 || cap == 3)
        volumeRelative = (cap == 1 || cap == 3)
    }

    private mutating func upsertPlayerPath(_ path: MRPWire.Fields) {
        guard let clientMsg = path.message(2), let bundle = Self.clientBundleId(clientMsg) else { return }
        upsertClient(clientMsg)
        if let pid = path.message(3)?.string(1), !pid.isEmpty, clients[bundle]?.players[pid] == nil {
            clients[bundle]?.players[pid] = Player(identifier: pid)
        }
    }

    private mutating func upsertClient(_ msg: MRPWire.Fields) {
        guard let bundle = Self.clientBundleId(msg) else { return }
        var client = clients[bundle] ?? Client(bundleId: bundle)
        if let name = msg.string(7), !name.isEmpty { client.displayName = name }
        clients[bundle] = client
    }

    private mutating func applySetState(_ msg: MRPWire.Fields) {
        let primaryPath = msg.message(9)
        let resolvedPath = msg.message(3)?.message(5)
        let primaryClient = primaryPath?.message(2)
        let resolvedClient = resolvedPath?.message(2)
        let pathBundle = primaryClient.flatMap(Self.clientBundleId) ?? resolvedClient.flatMap(Self.clientBundleId)
        let displayID = msg.string(4).flatMap { $0.isEmpty ? nil : $0 }
        guard let bundle = pathBundle ?? displayID else { return }
        if let primaryClient { upsertClient(primaryClient) }
        if let resolvedClient { upsertClient(resolvedClient) }
        if clients[bundle] == nil {
            clients[bundle] = Client(bundleId: bundle)
        }
        let fallbackName = primaryClient?.string(7).flatMap { $0.isEmpty ? nil : $0 }
            ?? resolvedClient?.string(7).flatMap { $0.isEmpty ? nil : $0 }
            ?? msg.string(5).flatMap { $0.isEmpty ? nil : $0 }
        if let fallbackName, (clients[bundle]?.displayName?.isEmpty ?? true) {
            clients[bundle]?.displayName = fallbackName
        }
        let pid = primaryPath?.message(3)?.string(1).flatMap { $0.isEmpty ? nil : $0 }
            ?? resolvedPath?.message(3)?.string(1).flatMap { $0.isEmpty ? nil : $0 }
            ?? "MediaRemote-DefaultPlayer"
        var player = clients[bundle]?.players[pid] ?? Player(identifier: pid)
        if let ps = msg.ints[6] { player.playbackState = ps }
        if let ts = msg.doubles[11], ts > 0 { player.playbackStateTimestamp = ts }
        if let cmds = msg.message(2) { player.enabledCommands = parseSupportedCommands(cmds) }
        if let queue = msg.message(3) {
            player.location = queue.ints[1] ?? 0
            player.items = queue.messages(2).compactMap(parseContentItem)
        } else if let np = msg.message(1) {
            let item = Item(
                identifier: "nowplaying",
                title: np.string(9).flatMap { $0.isEmpty ? nil : $0 },
                artist: np.string(2).flatMap { $0.isEmpty ? nil : $0 },
                seriesName: nil,
                playbackRate: np.floats[5]
            )
            if item.title != nil || item.artist != nil {
                player.location = 0
                player.items = [item]
            }
        }
        clients[bundle]?.players[pid] = player

        let ps = player.playbackState
        let isPlayingNow = (ps == 1 || ps == 4 || ps == 5)
        let isActivePlayback = isPlayingNow || ps == 2
        let hasContent = !player.items.isEmpty
        let currentPlaying = self.playing
        if activeClientId == nil {
            if isPlayingNow || (!nowPlayingClientReceived && (isActivePlayback || hasContent)) {
                activeClientId = bundle
                clientGeneration += 1
                if clients[bundle]?.activePlayerId == nil {
                    clients[bundle]?.activePlayerId = pid
                }
            }
        } else if activeClientId != bundle {
            let activeTs = activePlayer?.playbackStateTimestamp
            let newerPlayingTimestamp: Bool = {
                guard isPlayingNow, let newTs = player.playbackStateTimestamp, let activeTs else { return false }
                return newTs > activeTs
            }()
            if (isPlayingNow && (currentPlaying != "playing" || newerPlayingTimestamp))
                || (!nowPlayingClientReceived && currentPlaying == "idle" && (isActivePlayback || hasContent))
                || (currentPlaying == "idle" && ps == 2 && hasContent && activeItem == nil) {
                activeClientId = bundle
                clients[bundle]?.activePlayerId = pid
                clientGeneration += 1
            }
        } else if clients[bundle]?.activePlayerId == nil && (isActivePlayback || hasContent) {
            clients[bundle]?.activePlayerId = pid
        }
    }

    private func parseSupportedCommands(_ msg: MRPWire.Fields?) -> Set<Int> {
        guard let msg else { return [] }
        var out: Set<Int> = []
        for info in msg.messages(1) {
            if let cmd = info.ints[1], info.bool(2) != false {
                out.insert(cmd)
            }
        }
        return out
    }

    private func parseContentItem(_ msg: MRPWire.Fields) -> Item? {
        let id = msg.string(1) ?? ""
        guard let meta = msg.message(2) else { return nil }
        return Item(
            identifier: id,
            title: meta.string(1).flatMap { $0.isEmpty ? nil : $0 },
            artist: meta.string(7).flatMap { $0.isEmpty ? nil : $0 },
            seriesName: meta.string(63).flatMap { $0.isEmpty ? nil : $0 },
            playbackRate: meta.floats[39]
        )
    }
}

// MARK: - MRP-over-AirPlay 2 Session

@MainActor
final class MRPSession {
    #if DEBUG
    private static let mrpLog = Logger(subsystem: "HouseCore", category: "AppleTV-MRP")
    #endif
    private let host: String
    private let port: Int
    private let http: AirPlayHTTP
    private var eventChannel: AirPlayEventChannel?
    private var dataChannel: AirPlayDataStreamChannel?
    private var feedbackTask: Task<Void, Never>?
    private var waiters: [String: CheckedContinuation<MRPWire.Fields, Error>] = [:]
    private var cseq = 0
    private let sessionId = UInt32.random(in: 1...UInt32.max)
    private let dacpId = String(format: "%016llX", UInt64.random(in: 1...UInt64.max))
    private let activeRemote = UInt32.random(in: 1...UInt32.max)
    private(set) var state = MRPState()
    private(set) var isOpen = false

    var onUpdate: (() -> Void)?
    var onClose: (() -> Void)?

    init(host: String, port: Int = 7000) {
        self.host = host
        self.port = port
        self.http = AirPlayHTTP(host: host, port: port)
    }

    func open(credentials: HAPCredentials, deviceId: String) async throws {
        do {
            try await openSession(credentials: credentials, deviceId: deviceId)
        } catch {
            close()
            throw error
        }
    }

    private func openSession(credentials: HAPCredentials, deviceId: String) async throws {
        http.onClose = { [weak self] in self?.handleClose() }
        try await http.open(timeout: 5)

        // AirPlay HAP Pair-Verify (M1..M4)
        let ephPrivate = Curve25519.KeyAgreement.PrivateKey()
        let headers: [(String, String)] = [
            ("User-Agent", "AirPlay/320.20"),
            ("Connection", "keep-alive"),
            ("X-Apple-HKP", "3"),
            ("Content-Type", "application/octet-stream"),
        ]
        let m1 = HAPTLV8.encode([(HAPTLV8.seqNo, Data([1])), (HAPTLV8.publicKey, ephPrivate.publicKey.rawRepresentation)])
        let r2 = try await http.request(method: "POST", uri: "/pair-verify", headers: headers, body: m1)
        if r2.status == 403 || r2.status == 470 {
            throw ServiceFailure("Apple TV rejected saved credentials: pair this Apple TV again")
        }
        guard r2.status == 200 else {
            throw ServiceFailure("Apple TV verification failed (HTTP \(r2.status))")
        }
        let tlv2 = HAPTLV8.decode(r2.body)
        if let err = tlv2[HAPTLV8.error]?.first {
            throw ServiceFailure(err == HAPTLV8.errAuthentication
                ? "Apple TV rejected saved credentials: pair this Apple TV again"
                : HAPTLV8.errorMessage(err))
        }
        guard let serverPub = tlv2[HAPTLV8.publicKey], let encrypted = tlv2[HAPTLV8.encryptedData] else {
            throw ServiceFailure("Apple TV returned an unexpected verification answer")
        }
        let (encryptedM3, sharedSecret) = try HAPSRP.verify1(
            credentials: credentials,
            ephemeralPrivate: ephPrivate,
            serverPublic: serverPub,
            encrypted: encrypted
        )
        let m3 = HAPTLV8.encode([(HAPTLV8.seqNo, Data([3])), (HAPTLV8.encryptedData, encryptedM3)])
        let r4 = try await http.request(method: "POST", uri: "/pair-verify", headers: headers, body: m3)
        guard r4.status == 200 else {
            throw ServiceFailure("Apple TV rejected saved credentials: pair this Apple TV again")
        }

        let controlKeys = HAPSRP.deriveKeys(
            sharedSecret: sharedSecret,
            salt: "Control-Salt",
            outputInfo: "Control-Write-Encryption-Key",
            inputInfo: "Control-Read-Encryption-Key"
        )
        http.enableEncryption(outputKey: controlKeys.output, inputKey: controlKeys.input)

        // RTSP SETUP #1 -> EventChannel (read/write keys reversed because Apple TV initiates requests)
        let setup1: [String: Any] = [
            "isRemoteControlOnly": true,
            "osName": "iPhone OS",
            "sourceVersion": "550.10",
            "timingProtocol": "None",
            "model": "iPhone14,3",
            "deviceID": deviceId,
            "osVersion": "17.0",
            "osBuildVersion": "21A329",
            "macAddress": deviceId,
            "sessionUUID": UUID().uuidString.uppercased(),
            "name": "House Control",
        ]
        let s1Plist = try await rtspPlist("SETUP", body: setup1)
        guard let eventPort = (s1Plist["eventPort"] as? NSNumber)?.intValue else {
            throw ServiceFailure("Apple TV gave no AirPlay event port")
        }
        let eventKeys = HAPSRP.deriveKeys(
            sharedSecret: sharedSecret,
            salt: "Events-Salt",
            outputInfo: "Events-Read-Encryption-Key",
            inputInfo: "Events-Write-Encryption-Key"
        )
        let evChannel = AirPlayEventChannel(host: host, port: eventPort, outputKey: eventKeys.output, inputKey: eventKeys.input)
        try await evChannel.open(timeout: 5)
        self.eventChannel = evChannel

        // RTSP RECORD
        _ = try await rtsp("RECORD")

        // RTSP SETUP #2 -> DataStreamChannel (type 130 remote control tunnel)
        let seed = UInt64.random(in: 1...UInt64(Int64.max))
        let setup2: [String: Any] = [
            "streams": [[
                "controlType": 2,
                "channelID": UUID().uuidString.uppercased(),
                "seed": NSNumber(value: seed),
                "clientUUID": UUID().uuidString.uppercased(),
                "type": 130,
                "wantsDedicatedSocket": true,
                "clientTypeUUID": "1910A70F-DBC0-4242-AF95-115DB30604E1",
            ] as [String: Any]],
        ]
        let s2Plist = try await rtspPlist("SETUP", body: setup2)
        guard let streams = s2Plist["streams"] as? [[String: Any]],
              let dataPort = (streams.first?["dataPort"] as? NSNumber)?.intValue else {
            throw ServiceFailure("Apple TV gave no remote-control channel")
        }
        let dsKeys = HAPSRP.deriveKeys(
            sharedSecret: sharedSecret,
            salt: "DataStream-Salt\(seed)",
            outputInfo: "DataStream-Output-Encryption-Key",
            inputInfo: "DataStream-Input-Encryption-Key"
        )
        let dsChannel = AirPlayDataStreamChannel(host: host, port: dataPort, outputKey: dsKeys.output, inputKey: dsKeys.input)
        dsChannel.onProtobuf = { [weak self] data in self?.handleMRP(data) }
        dsChannel.onClose = { [weak self] in self?.handleClose() }
        try await dsChannel.open(timeout: 5)
        self.dataChannel = dsChannel
        isOpen = true

        feedbackTask = Task { @MainActor [weak self] in
            while let self, self.isOpen, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard self.isOpen, !Task.isCancelled else { break }
                if (try? await self.rtsp("POST", uri: "/feedback")) == nil {
                    self.handleClose()
                    break
                }
            }
        }

        // MRP handshake
        let clientId = String(data: credentials.clientId, encoding: .utf8) ?? UUID().uuidString
        let infoId = UUID().uuidString.uppercased()
        let devReply = try await sendMRPAndWait(MRPCodec.deviceInfo(identifier: infoId, clientId: clientId), identifier: infoId)
        _ = state.apply(devReply)
        try sendMRP(MRPCodec.setConnectionStateConnected())
        let cfgId = UUID().uuidString.uppercased()
        _ = try? await sendMRPAndWait(MRPCodec.clientUpdatesConfig(identifier: cfgId), identifier: cfgId, timeout: 3)
        let kbId = UUID().uuidString.uppercased()
        _ = try? await sendMRPAndWait(MRPCodec.getKeyboardSession(identifier: kbId), identifier: kbId, timeout: 2)
    }

    func wake() async throws {
        try sendMRP(MRPCodec.wakeDevice())
    }

    func sleep() async throws {
        try await pressHID("home", hold: true)
        try? await Task.sleep(nanoseconds: 150_000_000)
        try await pressHID("ok", hold: false)
    }

    func clearIdleActiveClient() {
        if state.clearIdleActiveClient() {
            onUpdate?()
        }
    }

    func pressHID(_ key: String, hold: Bool = false) async throws {
        guard let code = MRPCodec.hidKeys[key] else {
            throw ServiceFailure("Apple TV has no \(key) key")
        }
        try sendMRP(MRPCodec.sendHIDEvent(usagePage: code.page, usage: code.usage, down: true))
        if hold {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        try sendMRP(MRPCodec.sendHIDEvent(usagePage: code.page, usage: code.usage, down: false))
        let flushId = UUID().uuidString.uppercased()
        _ = try? await sendMRPAndWait(MRPCodec.generic(identifier: flushId), identifier: flushId, timeout: 2)
    }

    func sendMediaCommand(_ command: Int, skipInterval: Float? = nil) async throws {
        let id = UUID().uuidString.uppercased()
        let reply = try await sendMRPAndWait(MRPCodec.sendCommand(command, identifier: id, skipInterval: skipInterval), identifier: id)
        if let err = reply.message(MRPCodec.extSendCommandResult)?.ints[1], err != 0 {
            throw ServiceFailure("Apple TV could not run that playback command (error \(err))")
        }
    }

    func setVolume(_ percent: Double) async throws {
        guard let uid = state.deviceUID else {
            throw ServiceFailure("This Apple TV takes volume up and down only")
        }
        let clamped = Float(max(0, min(100, percent)) / 100.0)
        try sendMRP(MRPCodec.setVolume(clamped, deviceUID: uid))
    }

    func close() {
        isOpen = false
        feedbackTask?.cancel()
        feedbackTask = nil
        failWaiters(ServiceFailure("Apple TV connection closed"))
        dataChannel?.close()
        dataChannel = nil
        eventChannel?.close()
        eventChannel = nil
        http.close()
    }

    // MARK: - Helpers

    private func rtsp(_ method: String, uri: String? = nil, body: Data? = nil, contentType: String? = nil) async throws -> Data {
        let seq = cseq
        cseq += 1
        var headers: [(String, String)] = [
            ("CSeq", "\(seq)"),
            ("DACP-ID", dacpId),
            ("Active-Remote", "\(activeRemote)"),
            ("Client-Instance", dacpId),
            ("User-Agent", "AirPlay/550.10"),
        ]
        if let contentType { headers.append(("Content-Type", contentType)) }
        let target = uri ?? "rtsp://\(http.localIP)/\(sessionId)"
        let (status, _, respBody) = try await http.request(method: method, uri: target, protocolVersion: "RTSP/1.0", headers: headers, body: body)
        if status == 403 || status == 470 {
            throw ServiceFailure("Apple TV rejected saved credentials: pair this Apple TV again")
        }
        guard (200..<300).contains(status) else {
            throw ServiceFailure("Apple TV turned \(method) down (HTTP \(status))")
        }
        return respBody
    }

    private func rtspPlist(_ method: String, body: [String: Any]) async throws -> [String: Any] {
        let data = try PropertyListSerialization.data(fromPropertyList: body, format: .binary, options: 0)
        let resp = try await rtsp(method, body: data, contentType: "application/x-apple-binary-plist")
        guard let plist = (try? PropertyListSerialization.propertyList(from: resp, format: nil)) as? [String: Any] else {
            return [:]
        }
        return plist
    }

    private func sendMRP(_ raw: Data) throws {
        guard let dataChannel, isOpen else {
            throw ServiceFailure("Apple TV connection closed")
        }
        try dataChannel.sendProtobuf(raw)
    }

    private func sendMRPAndWait(_ raw: Data, identifier: String, timeout: TimeInterval = 5) async throws -> MRPWire.Fields {
        guard let dataChannel, isOpen else {
            throw ServiceFailure("Apple TV connection closed")
        }
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let waiter = self?.waiters.removeValue(forKey: identifier) else { return }
            waiter.resume(throwing: ServiceFailure("Apple TV did not answer"))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters[identifier] = continuation
                do {
                    try dataChannel.sendProtobuf(raw)
                } catch {
                    waiters.removeValue(forKey: identifier)?.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waiters.removeValue(forKey: identifier)?.resume(throwing: CancellationError())
            }
        }
    }

    private func handleMRP(_ raw: Data) {
        guard let fields = MRPWire.parse(raw) else { return }
        let msgType = fields.ints[1] ?? -1
        if let id = fields.string(2), !id.isEmpty, let waiter = waiters.removeValue(forKey: id) {
            #if DEBUG
            Self.mrpLog.debug("MRP reply type=\(msgType, privacy: .public) appId=\(self.state.appId ?? "nil", privacy: .public) playing=\(self.state.playing, privacy: .public)")
            #endif
            waiter.resume(returning: fields)
            return
        }
        let changed = state.apply(fields)
        #if DEBUG
        Self.mrpLog.debug("MRP push type=\(msgType, privacy: .public) changed=\(changed, privacy: .public) appId=\(self.state.appId ?? "nil", privacy: .public) playing=\(self.state.playing, privacy: .public) isOn=\(String(describing: self.state.isOn), privacy: .public)")
        #endif
        if changed {
            onUpdate?()
        }
    }

    private func handleClose() {
        guard isOpen else { return }
        close()
        onClose?()
    }

    private func failWaiters(_ error: Error) {
        let pending = waiters
        waiters = [:]
        for (_, w) in pending { w.resume(throwing: error) }
    }
}

// MARK: - 2-Stage Apple TV Pairing

/// Pairs an Apple TV in up to two steps:
/// 1. AirPlay (`_airplay._tcp`, port 7000) for remote keys, playback, now playing, power, and volume.
/// 2. Companion (`_companion-link._tcp`) for installed apps, launching apps, and typing text.
@MainActor
final class AppleTVPairing {
    enum Stage: String { case airplay, companion }

    private(set) var record: TVRecord
    private var companionPort: Int?
    private(set) var stage: Stage = .airplay

    // AirPlay Pair-Setup state
    private var airplayHTTP: AirPlayHTTP?
    private var airplaySalt = Data()
    private var airplayServerPublic = Data()
    private var airplaySigningKey: Curve25519.Signing.PrivateKey?
    private var airplayPairingId = Data()

    // Companion Pair-Setup state
    private var companionPairing: CompanionPairing?

    init(record: TVRecord, companionPort: Int?) {
        self.record = record
        self.companionPort = companionPort
    }

    var canSkip: Bool { stage == .companion }

    var pairingInfo: [String: Any] {
        var d = record.dictionary
        d["codeLength"] = 4
        d["codeNumeric"] = true
        d["stage"] = stage.rawValue
        d["step"] = stage == .airplay ? 1 : 2
        d["steps"] = companionPort != nil ? 2 : 1
        d["skippable"] = canSkip
        return d
    }

    private var airplayHeaders: [(String, String)] {
        [
            ("User-Agent", "AirPlay/320.20"),
            ("Connection", "keep-alive"),
            ("X-Apple-HKP", "3"),
            ("X-Apple-Client-Name", "House Control"),
            ("Content-Type", "application/octet-stream"),
        ]
    }

    func start() async throws {
        let port = record.port ?? 7000
        let http = AirPlayHTTP(host: record.host, port: port)
        self.airplayHTTP = http
        do {
            try await http.open(timeout: 6)

            _ = try? await http.request(method: "POST", uri: "/pair-pin-start", headers: airplayHeaders)
            let m1 = HAPTLV8.encode([(HAPTLV8.method, Data([0])), (HAPTLV8.seqNo, Data([1]))])
            let resp = try await http.request(method: "POST", uri: "/pair-setup", headers: airplayHeaders, body: m1)
            if resp.status == 403 || resp.status == 470 {
                throw ServiceFailure("Apple TV refused pairing. On the Apple TV, open Settings › AirPlay and HomeKit › Allow Access and choose Anyone on the Same Network.")
            }
            let tlv = HAPTLV8.decode(resp.body)
            if let err = tlv[HAPTLV8.error]?.first {
                throw ServiceFailure(HAPTLV8.errorMessage(err))
            }
            guard resp.status == 200, let salt = tlv[HAPTLV8.salt], let pub = tlv[HAPTLV8.publicKey] else {
                throw ServiceFailure("Apple TV could not start pairing (HTTP \(resp.status))")
            }
            airplaySalt = salt
            airplayServerPublic = pub
            airplaySigningKey = Curve25519.Signing.PrivateKey()
            airplayPairingId = Data(UUID().uuidString.utf8)
            stage = .airplay
        } catch {
            cancel()
            throw error
        }
    }

    /// Completes the current pairing step with `code`. Returns `true` when all steps are done,
    /// or `false` when advancing to Stage 2 (Companion) and another code is shown on screen.
    func finish(code: String) async throws -> Bool {
        let digits = code.filter(\.isNumber)
        guard digits.count == 4 else {
            throw ServiceFailure("The code on the Apple TV has four digits")
        }

        switch stage {
        case .airplay:
            guard let http = airplayHTTP, http.isOpen, let signingKey = airplaySigningKey else {
                throw ServiceFailure("Start pairing again: Apple TV closed the pairing")
            }
            let a = BigUInt(data: HAPSRP.randomBytes(32))
            let (aPub, m1, m2, sessionK) = try HAPSRP.process(
                pin: digits,
                salt: airplaySalt,
                serverPublic: airplayServerPublic,
                clientPrivate: a
            )
            let m3 = HAPTLV8.encode([
                (HAPTLV8.seqNo, Data([3])),
                (HAPTLV8.publicKey, aPub),
                (HAPTLV8.proof, m1),
            ])
            let resp4 = try await http.request(method: "POST", uri: "/pair-setup", headers: airplayHeaders, body: m3)
            let tlv4 = HAPTLV8.decode(resp4.body)
            if let err = tlv4[HAPTLV8.error]?.first {
                throw ServiceFailure(HAPTLV8.errorMessage(err))
            }
            if let proof = tlv4[HAPTLV8.proof], proof != m2 {
                throw ServiceFailure("That is not the code on the TV")
            }

            let (encryptedM5, encryptKey) = try HAPSRP.step3(
                pairingId: airplayPairingId,
                signingKey: signingKey,
                sessionKeyK: sessionK,
                name: "House Control"
            )
            let m5 = HAPTLV8.encode([(HAPTLV8.seqNo, Data([5])), (HAPTLV8.encryptedData, encryptedM5)])
            let resp6 = try await http.request(method: "POST", uri: "/pair-setup", headers: airplayHeaders, body: m5)
            let tlv6 = HAPTLV8.decode(resp6.body)
            if let err = tlv6[HAPTLV8.error]?.first {
                throw ServiceFailure(HAPTLV8.errorMessage(err))
            }
            guard let encryptedM6 = tlv6[HAPTLV8.encryptedData] else {
                throw ServiceFailure("Apple TV did not send pairing credentials")
            }
            let creds = try HAPSRP.step4(
                encrypted: encryptedM6,
                encryptKey: encryptKey,
                signingKey: signingKey,
                pairingId: airplayPairingId
            )
            creds.write(to: &record.secrets, prefix: "airplay")
            record.secrets["deviceId"] = record.secrets["deviceId"] ?? Self.randomMAC()
            http.close()
            airplayHTTP = nil

            // Stage 2: Companion Link (optional if unavailable or refused)
            let compPort: Int?
            if let existing = companionPort {
                compPort = existing
            } else {
                compPort = await TVDiscovery.companionPort(near: record.host, seconds: 1.5)
                self.companionPort = compPort
            }
            if let compPort {
                let comp = CompanionPairing()
                do {
                    try await comp.start(host: record.host, port: compPort)
                    companionPairing = comp
                    stage = .companion
                    return false
                } catch {
                    comp.cancel()
                    // Proceed AirPlay-only if Companion cannot start on this TV/network.
                    companionPort = nil
                }
            }
            return true

        case .companion:
            guard let comp = companionPairing else {
                throw ServiceFailure("Start pairing again: Apple TV closed the pairing")
            }
            let creds = try await comp.finish(pin: digits, clientName: "House Control")
            creds.write(to: &record.secrets, prefix: "companion")
            if let companionPort {
                record.secrets["companionPort"] = "\(companionPort)"
            }
            companionPairing = nil
            return true
        }
    }

    func skip() -> TVRecord {
        companionPairing?.cancel()
        companionPairing = nil
        return record
    }

    func cancel() {
        airplayHTTP?.close()
        airplayHTTP = nil
        companionPairing?.cancel()
        companionPairing = nil
    }

    private static func randomMAC() -> String {
        (0..<6).map { _ in String(format: "%02X", UInt8.random(in: 0...255)) }.joined(separator: ":")
    }
}

// MARK: - Apple TV Driver

@MainActor
final class AppleTVDriver: TVDriver {
    var onChange: (() -> Void)?
    private var record: TVRecord
    private let save: (TVRecord) -> Void

    private var mrp: MRPSession?
    private var companion: CompanionSession?
    private var openingMRP: Task<MRPSession, Error>?
    private var openingCompanion: Task<CompanionSession?, Error>?
    private var watching = false
    private var reconnecting: Task<Void, Never>?
    private var apps: [[String: String]]?
    private var loadingApps: Task<Void, Never>?
    private var launchedAppId: String?
    private var launchedAtGeneration: Int?
    private var lastNonZeroVolume = 30

    init(record: TVRecord, save: @escaping (TVRecord) -> Void) {
        self.record = record
        self.save = save
    }

    private var hasCompanionCredentials: Bool {
        HAPCredentials(secrets: record.secrets, prefix: "companion") != nil
    }

    private var deviceId: String {
        if let existing = record.secrets["deviceId"], !existing.isEmpty { return existing }
        let made = (0..<6).map { _ in String(format: "%02X", UInt8.random(in: 0...255)) }.joined(separator: ":")
        record.secrets["deviceId"] = made
        save(record)
        return made
    }

    // MARK: - Connections

    private func connectMRP() async throws -> MRPSession {
        if let mrp, mrp.isOpen { return mrp }
        mrp?.close()
        mrp = nil
        if let openingMRP { return try await openingMRP.value }
        let task = Task { @MainActor [self] () throws -> MRPSession in
            guard let creds = HAPCredentials(secrets: self.record.secrets, prefix: "airplay") else {
                throw ServiceFailure("Pair this Apple TV again: House Control lost its credentials")
            }
            let session = MRPSession(host: self.record.host, port: self.record.port ?? 7000)
            try await session.open(credentials: creds, deviceId: self.deviceId)
            // Let initial SetNowPlayingPlayer / SetState notifications settle briefly.
            for _ in 0..<5 where session.state.appId == nil {
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            return session
        }
        openingMRP = task
        defer { openingMRP = nil }
        let made = try await task.value
        made.onUpdate = { [weak self] in self?.onChange?() }
        made.onClose = { [weak self, weak made] in
            guard let self, self.mrp === made else { return }
            self.mrp = nil
            if self.watching { self.reconnectLater() }
        }
        mrp = made
        return made
    }

    private func connectCompanion() async -> CompanionSession? {
        if let companion, companion.isOpen { return companion }
        companion?.close()
        companion = nil
        guard let creds = HAPCredentials(secrets: record.secrets, prefix: "companion") else { return nil }
        if let openingCompanion { return try? await openingCompanion.value }
        let task = Task { @MainActor [self] () throws -> CompanionSession? in
            let savedPort = self.record.secrets["companionPort"].flatMap(Int.init)
            if let port = savedPort {
                let s = CompanionSession(host: self.record.host, port: port)
                if (try? await s.open(credentials: creds, deviceId: self.deviceId)) != nil {
                    return s
                }
                s.close()
            }
            // Companion port is ephemeral across Apple TV reboots: rediscover if saved port fails.
            guard let freshPort = await TVDiscovery.companionPort(near: self.record.host, seconds: 1.8) else {
                return nil
            }
            if freshPort != savedPort {
                self.record.secrets["companionPort"] = "\(freshPort)"
                self.save(self.record)
            }
            let s = CompanionSession(host: self.record.host, port: freshPort)
            do {
                try await s.open(credentials: creds, deviceId: self.deviceId)
                return s
            } catch {
                s.close()
                return nil
            }
        }
        openingCompanion = task
        defer { openingCompanion = nil }
        guard let made = try? await task.value else { return nil }
        made.onUpdate = { [weak self] in self?.onChange?() }
        made.onClose = { [weak self, weak made] in
            guard let self, self.companion === made else { return }
            self.companion = nil
            if self.watching { self.reconnectLater() }
        }
        companion = made
        loadAppsIfNeeded(made)
        return made
    }

    private func loadAppsIfNeeded(_ session: CompanionSession) {
        guard apps == nil, loadingApps == nil else { return }
        loadingApps = Task { @MainActor [weak self] in
            if let list = try? await session.fetchApps(), !list.isEmpty {
                self?.apps = list
                self?.onChange?()
            }
            self?.loadingApps = nil
        }
    }

    private func reconnectLater() {
        reconnecting?.cancel()
        reconnecting = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self, self.watching else { return }
            let mrpOK = (try? await self.connectMRP()) != nil
            if self.hasCompanionCredentials { _ = await self.connectCompanion() }
            if mrpOK { self.onChange?() } else { self.reconnectLater() }
        }
    }

    // MARK: - TVDriver

    private func resolvedAppName(id: String, mrpDisplayName: String?) -> String {
        if let mrpDisplayName, !mrpDisplayName.isEmpty { return mrpDisplayName }
        if let fromList = apps?.first(where: { $0["id"] == id })?["name"], !fromList.isEmpty { return fromList }
        return TVVocabulary.appName(id)
    }

    func read() async throws -> DeviceReading {
        _ = self.deviceId
        async let mrpTask = connectMRP()
        async let compTask = connectCompanion()
        let mrpSession = try await mrpTask
        let compSession = await compTask

        let mrpState = mrpSession.state
        let playing = mrpState.playing
        let isPlayingOrPaused = (playing == "playing" || playing == "paused")
        let on = isPlayingOrPaused ? true : (compSession?.powerOn ?? mrpState.isOn ?? true)

        var tv: [String: Any] = ["on": on]
        let absVol = mrpState.volumeAbsolute ? mrpState.volume : (compSession?.supportsVolume == true ? compSession?.volume : nil)
        let hasAbsoluteVolume = mrpState.volumeAbsolute || (compSession?.supportsVolume == true)

        if !on {
            launchedAppId = nil
            launchedAtGeneration = nil
        } else {
            if let launched = launchedAppId,
               mrpState.clientGeneration != launchedAtGeneration || mrpState.appId == launched {
                launchedAppId = nil
                launchedAtGeneration = nil
            }
            if let pendingApp = launchedAppId {
                tv["appId"] = pendingApp
                tv["app"] = resolvedAppName(id: pendingApp, mrpDisplayName: nil)
                tv["playing"] = "idle"
                tv["title"] = ""
            } else {
                tv["appId"] = mrpState.appId ?? ""
                tv["app"] = mrpState.appId.map { resolvedAppName(id: $0, mrpDisplayName: mrpState.clientDisplayName) } ?? ""
                tv["playing"] = playing
                tv["title"] = mrpState.title ?? ""
            }
            if let v = absVol {
                tv["volume"] = v
                tv["muted"] = v == 0
                if v > 0 { lastNonZeroVolume = v }
            }
        }

        var keys = [
            "up", "down", "left", "right", "ok", "back", "home", "menu",
            "playpause", "play", "pause", "stop", "next", "previous", "rewind", "forward",
            "volumeUp", "volumeDown", "power",
        ]
        if hasAbsoluteVolume { keys.append("mute") }
        if hasCompanionCredentials { keys.append(contentsOf: ["channelUp", "channelDown", "guide"]) }

        let features: [String: Any] = [
            "power": true,
            "volume": hasAbsoluteVolume ? "level" : "steps",
            "mute": hasAbsoluteVolume,
            "keys": TVVocabulary.keys.filter { keys.contains($0) },
            "apps": apps ?? [],
            "text": hasCompanionCredentials,
        ]
        return DeviceReading(tv: tv, tvFeatures: features)
    }

    func send(_ patch: [String: Any]) async throws {
        let mrpSession = try await connectMRP()
        let compSession = await connectCompanion()

        if let on = patch["on"] as? Bool {
            if on {
                if let compSession { try? await compSession.wake() }
                try await mrpSession.wake()
            } else {
                launchedAppId = nil
                launchedAtGeneration = nil
                if let compSession {
                    try await compSession.sleep()
                } else {
                    try await mrpSession.sleep()
                }
            }
        }

        if let level = TVNet.number(patch["volume"]) {
            let clamped = max(0, min(100, level))
            if mrpSession.state.volumeAbsolute {
                try await mrpSession.setVolume(clamped)
                if clamped > 0 { lastNonZeroVolume = Int(clamped.rounded()) }
            } else if let compSession, compSession.supportsVolume {
                try await compSession.setVolume(clamped)
                if clamped > 0 { lastNonZeroVolume = Int(clamped.rounded()) }
            } else {
                throw ServiceFailure("This Apple TV takes volume up and down only")
            }
        }

        if let muted = patch["muted"] as? Bool {
            let target = muted ? 0.0 : Double(max(1, lastNonZeroVolume))
            if mrpSession.state.volumeAbsolute {
                try await mrpSession.setVolume(target)
            } else if let compSession, compSession.supportsVolume {
                try await compSession.setVolume(target)
            } else {
                throw ServiceFailure("This Apple TV has no mute control")
            }
        }

        if let key = patch["key"] as? String {
            try await sendKey(key, mrp: mrpSession, companion: compSession)
        }

        if let app = patch["app"] as? String, !app.isEmpty {
            guard let compSession else {
                throw ServiceFailure(hasCompanionCredentials
                    ? "Could not reach Apple TV Companion to open apps"
                    : "Pair Step 2 (Companion) to open apps on this Apple TV")
            }
            try await compSession.launchApp(app)
            if !app.contains("://") {
                launchedAppId = app
                launchedAtGeneration = mrpSession.state.clientGeneration
            }
        }

        if let text = patch["text"] as? String, !text.isEmpty {
            guard let compSession else {
                throw ServiceFailure(hasCompanionCredentials
                    ? "Could not reach Apple TV Companion to type text"
                    : "Pair Step 2 (Companion) to type text on this Apple TV")
            }
            try await compSession.typeText(text)
        }
    }

    private func sendKey(_ key: String, mrp: MRPSession, companion: CompanionSession?) async throws {
        switch key {
        case "power":
            let isPlaying = mrp.state.playing == "playing" || mrp.state.playing == "paused"
            let currentlyOn = isPlaying ? true : (companion?.powerOn ?? mrp.state.isOn ?? true)
            if currentlyOn {
                launchedAppId = nil
                launchedAtGeneration = nil
                if let companion { try await companion.sleep() } else { try await mrp.sleep() }
            } else {
                if let companion { try? await companion.wake() }
                try await mrp.wake()
            }
        case "mute":
            let currentVol = mrp.state.volume ?? companion?.volume
            if mrp.state.volumeAbsolute, let currentVol {
                if currentVol > 0 { lastNonZeroVolume = currentVol }
                try await mrp.setVolume(currentVol == 0 ? Double(max(1, lastNonZeroVolume)) : 0)
            } else if let companion, companion.supportsVolume, let currentVol {
                if currentVol > 0 { lastNonZeroVolume = currentVol }
                try await companion.setVolume(currentVol == 0 ? Double(max(1, lastNonZeroVolume)) : 0)
            } else {
                throw ServiceFailure("This Apple TV has no mute control")
            }
        case "channelUp":
            guard let companion else { throw ServiceFailure("Apple TV has no channel up key without Companion pairing") }
            try await companion.pressHID(.channelUp)
        case "channelDown":
            guard let companion else { throw ServiceFailure("Apple TV has no channel down key without Companion pairing") }
            try await companion.pressHID(.channelDown)
        case "guide":
            guard let companion else { throw ServiceFailure("Apple TV has no guide key without Companion pairing") }
            try await companion.pressHID(.guide)
        case "play":
            try await mrp.sendMediaCommand(MRPCodec.cmdPlay)
        case "pause":
            try await mrp.sendMediaCommand(MRPCodec.cmdPause)
        case "stop":
            try await mrp.sendMediaCommand(MRPCodec.cmdStop)
        case "next":
            try await mrp.sendMediaCommand(MRPCodec.cmdNextTrack)
        case "previous":
            try await mrp.sendMediaCommand(MRPCodec.cmdPreviousTrack)
        case "forward":
            do {
                try await mrp.sendMediaCommand(MRPCodec.cmdSkipForward, skipInterval: 15)
            } catch {
                guard let companion else { throw error }
                _ = try await companion.mediaControl(.skipBy, extra: [("_skpS", .double(15.0))])
            }
        case "rewind":
            do {
                try await mrp.sendMediaCommand(MRPCodec.cmdSkipBackward, skipInterval: 15)
            } catch {
                guard let companion else { throw error }
                _ = try await companion.mediaControl(.skipBy, extra: [("_skpS", .double(-15.0))])
            }
        case "playpause":
            if mrp.state.supportsTogglePlayPause {
                try await mrp.sendMediaCommand(MRPCodec.cmdTogglePlayPause)
            } else if mrp.state.playing == "playing" {
                try await mrp.sendMediaCommand(MRPCodec.cmdPause)
            } else if mrp.state.playing == "paused" {
                try await mrp.sendMediaCommand(MRPCodec.cmdPlay)
            } else if let companion {
                try await companion.pressHID(.playPause)
            } else {
                try await mrp.sendMediaCommand(MRPCodec.cmdTogglePlayPause)
            }
        default:
            if key == "home" {
                launchedAppId = nil
                launchedAtGeneration = nil
                mrp.clearIdleActiveClient()
            }
            try await mrp.pressHID(key)
        }
    }

    func watch(_ on: Bool) {
        guard on != watching else { return }
        watching = on
        if on {
            Task { @MainActor [weak self] in
                guard let self, self.watching else { return }
                let mrpOK = (try? await self.connectMRP()) != nil
                if self.hasCompanionCredentials { _ = await self.connectCompanion() }
                if mrpOK { self.onChange?() } else { self.reconnectLater() }
            }
        } else {
            reconnecting?.cancel()
        }
    }

    func close() {
        watching = false
        reconnecting?.cancel()
        loadingApps?.cancel()
        openingMRP?.cancel()
        openingCompanion?.cancel()
        mrp?.close()
        mrp = nil
        companion?.close()
        companion = nil
    }
}
