import Foundation
import Network
import CryptoKit

// Apple Companion Link (`_companion-link._tcp`): handles installed-app listing and launching,
// text entry into focused fields (Remote Text Input / RTI), native instant sleep/wake, system
// attention state, and extra remote keys (channel up/down, guide) on tvOS 13+.
// Framing: 1-byte frame type + 3-byte big-endian payload length + payload (optionally encrypted
// with ChaCha20-Poly1305 using the 4-byte header as AAD and 12-byte little-endian counter nonces).

enum CompanionFrameType: UInt8 {
    case unknown = 0
    case noOp = 1
    case psStart = 3
    case psNext = 4
    case pvStart = 5
    case pvNext = 6
    case uOpack = 7
    case eOpack = 8
    case pOpack = 9
}

enum CompanionHID: Int {
    case up = 1
    case down = 2
    case left = 3
    case right = 4
    case menu = 5
    case select = 6
    case home = 7
    case volumeUp = 8
    case volumeDown = 9
    case siri = 10
    case screensaver = 11
    case sleep = 12
    case wake = 13
    case playPause = 14
    case channelUp = 15
    case channelDown = 16
    case guide = 17
    case pageUp = 18
    case pageDown = 19
}

enum CompanionMediaCommand: Int {
    case play = 1
    case pause = 2
    case nextTrack = 3
    case previousTrack = 4
    case getVolume = 5
    case setVolume = 6
    case skipBy = 7
}

// MARK: - Companion TCP socket

/// Framed TCP connection speaking Companion's 4-byte header + ChaCha20-Poly1305 encrypted OPACK frames.
@MainActor
final class CompanionSocket {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "house.tv.companion")
    private var buffer = Data()
    private var cipher: HAPChaChaCipher?
    private(set) var isOpen = false
    private var closed = false

    var onFrame: ((CompanionFrameType, Data) -> Void)?
    var onClose: (() -> Void)?

    init(host: String, port: Int) {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 6
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? 49152
        connection = NWConnection(host: NWEndpoint.Host(bare), port: nwPort, using: NWParameters(tls: nil, tcp: tcp))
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
                        once.run { continuation.resume(throwing: ServiceFailure("Apple TV Companion did not answer (\(error.localizedDescription))")) }
                    case .cancelled:
                        once.run { continuation.resume(throwing: ServiceFailure("Apple TV Companion connection closed")) }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    once.run { continuation.resume(throwing: ServiceFailure("Apple TV Companion did not answer")) }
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
        cipher = HAPChaChaCipher(outputKey: outputKey, inputKey: inputKey, nonceLength: 12)
    }

    func send(type: CompanionFrameType, payload: Data) throws {
        guard isOpen else { throw ServiceFailure("Apple TV Companion connection closed") }
        let wireLength = payload.count + (cipher != nil && !payload.isEmpty ? 16 : 0)
        let header = Data([
            type.rawValue,
            UInt8((wireLength >> 16) & 0xFF),
            UInt8((wireLength >> 8) & 0xFF),
            UInt8(wireLength & 0xFF),
        ])
        let body: Data
        if let cipher, !payload.isEmpty {
            body = try cipher.encrypt(payload, aad: header)
        } else {
            body = payload
        }
        connection.send(content: header + body, completion: .contentProcessed { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in self?.finish() }
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.buffer.append(data)
                    self.drain()
                }
                if complete || error != nil {
                    self.finish()
                } else if self.isOpen {
                    self.receive()
                }
            }
        }
    }

    private func drain() {
        while buffer.count >= 4 {
            let b0 = buffer[buffer.startIndex]
            let b1 = Int(buffer[buffer.index(buffer.startIndex, offsetBy: 1)])
            let b2 = Int(buffer[buffer.index(buffer.startIndex, offsetBy: 2)])
            let b3 = Int(buffer[buffer.index(buffer.startIndex, offsetBy: 3)])
            let wireLen = (b1 << 16) | (b2 << 8) | b3
            guard buffer.count >= 4 + wireLen else { break }

            let header = Data(buffer.prefix(4))
            let wireBody = Data(buffer.dropFirst(4).prefix(wireLen))
            buffer = Data(buffer.dropFirst(4 + wireLen))

            let frameType = CompanionFrameType(rawValue: b0) ?? .unknown
            do {
                let plain: Data
                if let cipher, !wireBody.isEmpty {
                    plain = try cipher.decrypt(wireBody, aad: header)
                } else {
                    plain = wireBody
                }
                onFrame?(frameType, plain)
            } catch {
                finish()
                return
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        isOpen = false
        onFrame = nil
        onClose = nil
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

// MARK: - Companion Pairing

/// Stage 2 pairing over `_companion-link._tcp` (4-digit PIN on the TV).
@MainActor
final class CompanionPairing {
    private var socket: CompanionSocket?
    private var authWaiter: CheckedContinuation<OPACKValue, Error>?
    private var xid = Int64.random(in: 0x10000...0x7000_0000)

    private var salt = Data()
    private var serverPublic = Data()
    private var signingKey: Curve25519.Signing.PrivateKey?
    private var pairingId = Data()

    func start(host: String, port: Int) async throws {
        cancel()
        let sock = CompanionSocket(host: host, port: port)
        socket = sock
        sock.onFrame = { [weak self] type, data in
            guard let self, type == .psNext || type == .psStart else { return }
            guard let msg = try? OPACK.unpack(data) else { return }
            let waiter = self.authWaiter
            self.authWaiter = nil
            waiter?.resume(returning: msg)
        }
        sock.onClose = { [weak self] in
            let waiter = self?.authWaiter
            self?.authWaiter = nil
            waiter?.resume(throwing: ServiceFailure("Apple TV closed Companion pairing"))
        }
        try await sock.open(timeout: 6)

        let m1 = HAPTLV8.encode([(HAPTLV8.method, Data([0])), (HAPTLV8.seqNo, Data([1]))])
        let resp = try await exchangeAuth(.psStart, body: .dict([
            ("_pd", .data(m1)),
            ("_pwTy", .int(1)),
        ]))
        let tlv = try Self.tlv(from: resp)
        guard let salt = tlv[HAPTLV8.salt], let pub = tlv[HAPTLV8.publicKey] else {
            throw ServiceFailure("Apple TV returned an unexpected Companion pairing answer")
        }
        self.salt = salt
        self.serverPublic = pub
        self.signingKey = Curve25519.Signing.PrivateKey()
        self.pairingId = Data(UUID().uuidString.utf8)
    }

    func finish(pin: String, clientName: String = "House Control") async throws -> HAPCredentials {
        let code = pin.filter(\.isNumber)
        guard code.count == 4 else {
            throw ServiceFailure("The code on the Apple TV has four digits")
        }
        guard let signingKey, socket?.isOpen == true else {
            throw ServiceFailure("Start pairing again: Apple TV closed Companion pairing")
        }
        let clientPrivate = BigUInt(data: HAPSRP.randomBytes(32))
        let (aPub, m1, m2, sessionK) = try HAPSRP.process(pin: code, salt: salt, serverPublic: serverPublic, clientPrivate: clientPrivate)

        let tlv3 = HAPTLV8.encode([
            (HAPTLV8.seqNo, Data([3])),
            (HAPTLV8.publicKey, aPub),
            (HAPTLV8.proof, m1),
        ])
        let resp4 = try await exchangeAuth(.psNext, body: .dict([
            ("_pd", .data(tlv3)),
            ("_pwTy", .int(1)),
        ]))
        let tlv4 = try Self.tlv(from: resp4)
        if let serverProof = tlv4[HAPTLV8.proof], serverProof != m2 {
            throw ServiceFailure("That is not the code on the TV")
        }

        let (encryptedM5, encryptKey) = try HAPSRP.step3(pairingId: pairingId, signingKey: signingKey, sessionKeyK: sessionK, name: clientName)
        let tlv5 = HAPTLV8.encode([
            (HAPTLV8.seqNo, Data([5])),
            (HAPTLV8.encryptedData, encryptedM5),
        ])
        let resp6 = try await exchangeAuth(.psNext, body: .dict([
            ("_pd", .data(tlv5)),
            ("_pwTy", .int(1)),
        ]))
        let tlv6 = try Self.tlv(from: resp6)
        guard let encryptedM6 = tlv6[HAPTLV8.encryptedData] else {
            throw ServiceFailure("Apple TV did not send Companion credentials")
        }
        let creds = try HAPSRP.step4(encrypted: encryptedM6, encryptKey: encryptKey, signingKey: signingKey, pairingId: pairingId)
        cancel()
        return creds
    }

    func cancel() {
        let waiter = authWaiter
        authWaiter = nil
        waiter?.resume(throwing: CancellationError())
        socket?.close()
        socket = nil
    }

    private func exchangeAuth(_ type: CompanionFrameType, body: OPACKValue, timeout: TimeInterval = 8) async throws -> OPACKValue {
        guard let socket, socket.isOpen else {
            throw ServiceFailure("Apple TV closed Companion pairing")
        }
        var pairs = body.dictPairs ?? []
        xid += 1
        pairs.append((.string("_x"), .int(xid)))
        let packed = OPACK.pack(.dict(pairs))
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let waiter = self?.authWaiter else { return }
            self?.authWaiter = nil
            waiter.resume(throwing: ServiceFailure("Apple TV did not answer"))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                authWaiter = continuation
                do {
                    try socket.send(type: type, payload: packed)
                } catch {
                    authWaiter = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                let waiter = self?.authWaiter
                self?.authWaiter = nil
                waiter?.resume(throwing: CancellationError())
            }
        }
    }

    private static func tlv(from message: OPACKValue) throws -> [UInt8: Data] {
        if let err = message["_em"]?.stringValue {
            throw ServiceFailure("Apple TV Companion error: \(err)")
        }
        guard let pd = message["_pd"]?.dataValue else {
            throw ServiceFailure("Apple TV returned no Companion pairing data")
        }
        let tlv = HAPTLV8.decode(pd)
        if let errData = tlv[HAPTLV8.error], let code = errData.first {
            throw ServiceFailure(HAPTLV8.errorMessage(code))
        }
        return tlv
    }
}

// MARK: - Companion Session

/// Authenticated OPACK session over `_companion-link._tcp`.
@MainActor
final class CompanionSession {
    private let socket: CompanionSocket
    private var authWaiter: CheckedContinuation<OPACKValue, Error>?
    private var waiters: [Int64: CheckedContinuation<OPACKValue, Error>] = [:]
    private var xid = Int64.random(in: 0x10000...0x7000_0000)
    private var sid: UInt64 = 0
    private var lastHeard = Date()

    private(set) var powerOn: Bool?
    private(set) var supportsVolume = false
    private(set) var volume: Int?

    var onUpdate: (() -> Void)?
    var onClose: (() -> Void)?

    var isOpen: Bool { socket.isOpen }

    init(host: String, port: Int) {
        socket = CompanionSocket(host: host, port: port)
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
        socket.onFrame = { [weak self] type, data in self?.handle(type: type, data: data) }
        socket.onClose = { [weak self] in self?.handleClose() }
        try await socket.open(timeout: 5)

        // Pair-Verify (M1..M4)
        let ephPrivate = Curve25519.KeyAgreement.PrivateKey()
        let m1 = HAPTLV8.encode([
            (HAPTLV8.seqNo, Data([1])),
            (HAPTLV8.publicKey, ephPrivate.publicKey.rawRepresentation),
        ])
        let resp2 = try await exchangeAuth(.pvStart, body: .dict([
            ("_pd", .data(m1)),
            ("_auTy", .int(4)),
        ]))
        let tlv2 = try Self.authTLV(resp2)
        guard let serverPub = tlv2[HAPTLV8.publicKey], let encrypted = tlv2[HAPTLV8.encryptedData] else {
            throw ServiceFailure("Apple TV Companion verification failed")
        }
        let (encryptedM3, sharedSecret) = try HAPSRP.verify1(
            credentials: credentials,
            ephemeralPrivate: ephPrivate,
            serverPublic: serverPub,
            encrypted: encrypted
        )
        let m3 = HAPTLV8.encode([
            (HAPTLV8.seqNo, Data([3])),
            (HAPTLV8.encryptedData, encryptedM3),
        ])
        let resp4 = try await exchangeAuth(.pvNext, body: .dict([("_pd", .data(m3))]))
        _ = try Self.authTLV(resp4)

        let keys = HAPSRP.deriveKeys(
            sharedSecret: sharedSecret,
            salt: "",
            outputInfo: "ClientEncrypt-main",
            inputInfo: "ServerEncrypt-main"
        )
        socket.enableEncryption(outputKey: keys.output, inputKey: keys.input)

        // Session setup handshake
        let clientIdStr = String(data: credentials.clientId, encoding: .utf8) ?? UUID().uuidString
        let rpId = deviceId.replacingOccurrences(of: ":", with: "").lowercased()
        _ = try await request("_systemInfo", content: .dict([
            ("_bf", .int(0)),
            ("_cf", .int(512)),
            ("_clFl", .int(128)),
            ("_i", .string(rpId)),
            ("_idsID", .string(clientIdStr)),
            ("_pubID", .string(deviceId)),
            ("_sf", .int(256)),
            ("_sv", .string("170.18")),
            ("model", .string("iPhone14,3")),
            ("name", .string("House Control")),
        ]))

        _ = try? await request("_touchStart", content: .dict([
            ("_height", .double(1000.0)),
            ("_tFl", .int(0)),
            ("_width", .double(1000.0)),
        ]))

        let localSid = UInt64.random(in: 1...UInt64(UInt32.max))
        let sessionResp = try await request("_sessionStart", content: .dict([
            ("_srvT", .string("com.apple.tvremoteservices")),
            ("_sid", .uint(localSid)),
        ]))
        if let remoteSid = sessionResp["_c"]?["_sid"]?.uint64Value {
            sid = (remoteSid << 32) | localSid
        } else {
            sid = localSid
        }

        _ = try? await request("TVRCSessionStart", content: .dict([("ProtocolVersionKey", .string("1.2"))]))
        _ = try? await request("_tiStart", content: .dict([]))
        try? sendEvent("_interest", content: .dict([
            ("_regEvents", .array([.string("_iMC"), .string("SystemStatus"), .string("TVSystemStatus")])),
        ]))

        Task { @MainActor [weak self] in
            guard let self, self.isOpen,
                  let att = try? await self.request("FetchAttentionState", content: .dict([]), timeout: 2),
                  let state = att["_c"]?["state"]?.intValue,
                  let on = Self.powerFromSystemStatus(state),
                  on != self.powerOn else { return }
            self.powerOn = on
            self.onUpdate?()
        }
    }

    func fetchApps() async throws -> [[String: String]] {
        let resp = try await request("FetchLaunchableApplicationsEvent", content: .dict([]), timeout: 6)
        guard let pairs = resp["_c"]?.dictPairs else { return [] }
        let knownOrder = Dictionary(uniqueKeysWithValues: TVVocabulary.knownApps.enumerated().flatMap { idx, entry in
            entry.ids.map { ($0, idx) }
        })
        var items: [(id: String, name: String)] = []
        for (k, v) in pairs {
            guard let id = k.stringValue, !id.isEmpty else { continue }
            let name = v.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? TVVocabulary.appName(id)
            items.append((id, name))
        }
        items.sort { a, b in
            let ia = knownOrder[a.id] ?? Int.max
            let ib = knownOrder[b.id] ?? Int.max
            if ia != ib { return ia < ib }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        return items.map { ["id": $0.id, "name": $0.name] }
    }

    func launchApp(_ bundleIdOrUrl: String) async throws {
        let key = bundleIdOrUrl.contains("://") ? "_urlS" : "_bundleID"
        _ = try await request("_launchApp", content: .dict([(key, .string(bundleIdOrUrl))]), timeout: 8)
    }

    func pressHID(_ command: CompanionHID, hold: Bool = false) async throws {
        _ = try await request("_hidC", content: .dict([("_hBtS", .int(1)), ("_hidC", .int(Int64(command.rawValue)))]))
        if hold {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        _ = try await request("_hidC", content: .dict([("_hBtS", .int(2)), ("_hidC", .int(Int64(command.rawValue)))]))
    }

    func wake() async throws {
        _ = try await request("_hidC", content: .dict([("_hBtS", .int(2)), ("_hidC", .int(Int64(CompanionHID.wake.rawValue)))]))
    }

    func sleep() async throws {
        _ = try await request("_hidC", content: .dict([("_hBtS", .int(2)), ("_hidC", .int(Int64(CompanionHID.sleep.rawValue)))]))
    }

    func mediaControl(_ command: CompanionMediaCommand, extra: [(String, OPACKValue)] = []) async throws -> OPACKValue {
        var pairs: [(String, OPACKValue)] = [("_mcc", .int(Int64(command.rawValue)))]
        pairs.append(contentsOf: extra)
        return try await request("_mcc", content: .dict(pairs))
    }

    func setVolume(_ percent: Double) async throws {
        let clamped = max(0, min(100, percent))
        _ = try await mediaControl(.setVolume, extra: [("_vol", .double(clamped / 100.0))])
        volume = Int(clamped.rounded())
    }

    func typeText(_ text: String) async throws {
        _ = try? await request("_tiStop", content: .dict([]), timeout: 2)
        let resp = try await request("_tiStart", content: .dict([]), timeout: 4)
        guard let tiData = resp["_c"]?["_tiD"]?.dataValue,
              let uuid = BinaryPlistWriter.readRTISessionUUID(tiData) else {
            throw ServiceFailure("Open a search or text field on the Apple TV first")
        }
        let payload = BinaryPlistWriter.rtiInputTextPayload(sessionUUID: uuid, text: text)
        try sendEvent("_tiC", content: .dict([
            ("_tiV", .int(1)),
            ("_tiD", .data(payload)),
        ]))
    }

    func close() {
        if socket.isOpen, sid != 0 {
            let x = nextXid()
            let msg = OPACK.pack(.dict([
                ("_i", .string("_sessionStop")),
                ("_t", .int(2)),
                ("_c", .dict([("_srvT", .string("com.apple.tvremoteservices")), ("_sid", .uint(sid))])),
                ("_x", .int(x)),
            ]))
            try? socket.send(type: .eOpack, payload: msg)
        }
        failAll(ServiceFailure("Apple TV Companion connection closed"))
        socket.close()
    }

    // MARK: - Messaging

    private func nextXid() -> Int64 {
        xid += 1
        return xid
    }

    private func sendEvent(_ identifier: String, content: OPACKValue) throws {
        let x = nextXid()
        let packed = OPACK.pack(.dict([
            ("_i", .string(identifier)),
            ("_t", .int(1)),
            ("_c", content),
            ("_x", .int(x)),
        ]))
        try socket.send(type: .eOpack, payload: packed)
    }

    private func request(_ identifier: String, content: OPACKValue, timeout: TimeInterval = 5) async throws -> OPACKValue {
        guard socket.isOpen else { throw ServiceFailure("Apple TV Companion connection closed") }
        let id = nextXid()
        let packed = OPACK.pack(.dict([
            ("_i", .string(identifier)),
            ("_t", .int(2)),
            ("_c", content),
            ("_x", .int(id)),
        ]))
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let waiter = self?.waiters.removeValue(forKey: id) else { return }
            waiter.resume(throwing: ServiceFailure("Apple TV Companion did not answer (\(identifier))"))
        }
        defer { timer.cancel() }
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters[id] = continuation
                do {
                    try socket.send(type: .eOpack, payload: packed)
                } catch {
                    waiters.removeValue(forKey: id)?.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
        if let err = response["_em"]?.stringValue {
            throw ServiceFailure("Apple TV Companion refused \(identifier): \(err)")
        }
        return response
    }

    private func exchangeAuth(_ type: CompanionFrameType, body: OPACKValue, timeout: TimeInterval = 5) async throws -> OPACKValue {
        guard socket.isOpen else { throw ServiceFailure("Apple TV Companion connection closed") }
        var pairs = body.dictPairs ?? []
        pairs.append((.string("_x"), .int(nextXid())))
        let packed = OPACK.pack(.dict(pairs))
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let waiter = self?.authWaiter else { return }
            self?.authWaiter = nil
            waiter.resume(throwing: ServiceFailure("Apple TV Companion did not answer"))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                authWaiter = continuation
                do {
                    try socket.send(type: type, payload: packed)
                } catch {
                    authWaiter = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                let waiter = self?.authWaiter
                self?.authWaiter = nil
                waiter?.resume(throwing: CancellationError())
            }
        }
    }

    private func handle(type: CompanionFrameType, data: Data) {
        lastHeard = Date()
        guard let msg = try? OPACK.unpack(data) else { return }
        switch type {
        case .psStart, .psNext, .pvStart, .pvNext:
            let waiter = authWaiter
            authWaiter = nil
            waiter?.resume(returning: msg)
        case .uOpack, .eOpack, .pOpack:
            let msgType = msg["_t"]?.intValue
            if msgType == 3, let id = msg["_x"]?.intValue {
                waiters.removeValue(forKey: Int64(id))?.resume(returning: msg)
            } else if msgType == 1, let event = msg["_i"]?.stringValue, let content = msg["_c"] {
                handleEvent(event, content: content)
            }
        default:
            break
        }
    }

    private func handleEvent(_ name: String, content: OPACKValue) {
        switch name {
        case "SystemStatus", "TVSystemStatus":
            if let state = content["state"]?.intValue, let on = Self.powerFromSystemStatus(state), on != powerOn {
                powerOn = on
                onUpdate?()
            }
        case "_iMC":
            if let flags = content["_mcF"]?.intValue {
                let hasVolume = (flags & 0x0100) != 0
                let changed = hasVolume != supportsVolume
                supportsVolume = hasVolume
                if hasVolume {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if let resp = try? await self.mediaControl(.getVolume),
                           let v = resp["_c"]?["_vol"]?.doubleValue {
                            self.volume = Int((max(0, min(1, v)) * 100).rounded())
                            self.onUpdate?()
                        }
                    }
                } else {
                    volume = nil
                    if changed { onUpdate?() }
                }
            }
        default:
            break
        }
    }

    private func handleClose() {
        failAll(ServiceFailure("Apple TV Companion connection closed"))
        onClose?()
    }

    private func failAll(_ error: Error) {
        let auth = authWaiter
        authWaiter = nil
        auth?.resume(throwing: error)
        let pending = waiters
        waiters = [:]
        for (_, w) in pending { w.resume(throwing: error) }
    }

    private static func authTLV(_ message: OPACKValue) throws -> [UInt8: Data] {
        if let err = message["_em"]?.stringValue {
            throw ServiceFailure("Apple TV Companion error: \(err)")
        }
        guard let pd = message["_pd"]?.dataValue else {
            throw ServiceFailure("Apple TV returned no Companion verification data")
        }
        let tlv = HAPTLV8.decode(pd)
        if let errData = tlv[HAPTLV8.error], let code = errData.first {
            if code == HAPTLV8.errAuthentication {
                throw ServiceFailure("Apple TV rejected saved Companion credentials: pair this Apple TV again")
            }
            throw ServiceFailure(HAPTLV8.errorMessage(code))
        }
        return tlv
    }

    static func powerFromSystemStatus(_ state: Int) -> Bool? {
        switch state {
        case 1: return false // Asleep
        case 2, 3, 4: return true // Screensaver / Awake / Idle
        default: return nil
        }
    }
}
