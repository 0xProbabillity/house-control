import Foundation
import Network

/// One TV this device knows: how to reach it and what it gave us when it was paired (an Android
/// TV's client certificate, a Samsung token, an LG client key).
public struct TVRecord: Codable, Equatable {
    /// Stable id the plan links to (`link: {service: "tv", id}`).
    public var id: String
    public var name: String
    /// "androidtv", "appletv", "cast", "samsung", "lg" or "roku".
    public var kind: String
    public var host: String
    public var port: Int?
    /// For Wake-on-LAN, when the TV gave it (Samsung, LG) or the owner typed it.
    public var mac: String?
    public var model: String?
    public var maker: String?
    /// The same TV's Google Cast address, when it has one: what is playing and its volume.
    public var castHost: String?
    /// What pairing left: "cert" / "key" (base64 DER), "token", "clientKey"…
    public var secrets: [String: String]

    public init(id: String, name: String, kind: String, host: String, port: Int? = nil, mac: String? = nil,
                model: String? = nil, maker: String? = nil, castHost: String? = nil, secrets: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.kind = kind
        self.host = host
        self.port = port
        self.mac = mac
        self.model = model
        self.maker = maker
        self.castHost = castHost
        self.secrets = secrets
    }

    /// What the editor shows: never a secret.
    public var dictionary: [String: Any] {
        var out: [String: Any] = ["id": id, "name": name, "kind": kind, "host": host, "title": TVService.kindTitle(kind)]
        if let model { out["model"] = model }
        if let maker { out["maker"] = maker }
        if let mac { out["mac"] = mac }
        if castHost != nil { out["cast"] = true }
        return out
    }
}

/// How House Control speaks to one kind of TV. A driver is made for one paired TV and kept for
/// as long as it stays paired; it may hold a connection open (Android TV, LG) and say when the
/// TV changed by itself through `onChange`.
@MainActor
public protocol TVDriver: AnyObject {
    var onChange: (() -> Void)? { get set }
    /// The TV's state and what it can do (`DeviceReading.tv`, `.tvFeatures`); throws when the TV
    /// cannot be reached (it is off without network standby, or gone).
    func read() async throws -> DeviceReading
    /// Applies a panel command (see `TVVocabulary`).
    func send(_ patch: [String: Any]) async throws
    /// Keeps a connection open for the TV's own reports while `on` (the plan links it).
    func watch(_ on: Bool)
    func close()
}

public extension TVDriver {
    func watch(_ on: Bool) {}
}

/// The TVs in House Control: Android TV / Google TV (TCL, Xiaomi, Sony, Philips, Hisense,
/// Chromecast with Google TV…), Apple TV, Samsung (Tizen), LG (webOS), Roku and Google Cast,
/// each paired once and then spoken to directly on the local network. The list, with what pairing
/// gave, travels to paired iPhones and Macs like the other connections.
@MainActor
public final class TVService: DeviceService {
    public let id = "tv"
    public let title = "TVs"
    public var onChange: (() -> Void)?

    private let vault: SecretStore
    public private(set) var records: [TVRecord] = []
    private var drivers: [String: TVDriver] = [:]
    private var watched: Set<String> = []
    private enum PendingPairing {
        case androidTV(record: TVRecord, pairing: AndroidTVPairing)
        case appleTV(pairing: AppleTVPairing)

        @MainActor
        func cancel() {
            switch self {
            case .androidTV(_, let pairing): pairing.cancel()
            case .appleTV(let pairing): pairing.cancel()
            }
        }
    }
    /// The Android TV or Apple TV pairing under way: the TV is showing a code.
    private var pending: PendingPairing?
    /// What went wrong with each TV the last time it was asked.
    private var problems: [String: String] = [:]

    public init(vault: SecretStore) {
        self.vault = vault
        load()
    }

    private func load() {
        guard let data = vault.read(), let list = try? JSONDecoder().decode([TVRecord].self, from: data) else { return }
        records = list
    }

    private func save() {
        vault.write(records.isEmpty ? nil : try? JSONEncoder().encode(records))
    }

    public var isConnected: Bool { !records.isEmpty }
    /// An Android TV is showing a pairing code.
    public var isPairing: Bool { pending != nil }

    public var info: [String: Any] {
        var out: [String: Any] = ["connected": isConnected, "tvs": records.map { r -> [String: Any] in
            var d = r.dictionary
            if let problem = problems[r.id] { d["error"] = problem }
            return d
        }]
        if let pending {
            switch pending {
            case .androidTV(let record, _):
                var d = record.dictionary
                d["codeLength"] = 6
                d["codeNumeric"] = false
                out["pairing"] = d
            case .appleTV(let pairing):
                out["pairing"] = pairing.pairingInfo
            }
        }
        return out
    }

    public nonisolated static func kindTitle(_ kind: String) -> String {
        switch kind {
        case "androidtv": "Android TV"
        case "appletv": "Apple TV"
        case "cast": "Google Cast"
        case "samsung": "Samsung"
        case "lg": "LG webOS"
        case "roku": "Roku"
        default: kind
        }
    }

    // MARK: - Drivers

    private func driver(_ id: String) -> TVDriver? {
        if let existing = drivers[id] { return existing }
        guard let record = records.first(where: { $0.id == id }) else { return nil }
        let made: TVDriver
        let saveRecord: (TVRecord) -> Void = { [weak self] updated in self?.update(updated) }
        switch record.kind {
        case "androidtv": made = AndroidTVDriver(record: record)
        case "appletv": made = AppleTVDriver(record: record, save: saveRecord)
        case "cast": made = CastTVDriver(record: record)
        case "samsung": made = SamsungTVDriver(record: record, save: saveRecord)
        case "lg": made = LGTVDriver(record: record, save: saveRecord)
        case "roku": made = RokuTVDriver(record: record)
        default: return nil
        }
        made.onChange = { [weak self] in self?.onChange?() }
        made.watch(watched.contains(id))
        drivers[id] = made
        return made
    }

    /// The same TV's Cast side, which knows what is playing (Android TV says only which app).
    private var castHelpers: [String: CastTVDriver] = [:]
    private func castHelper(_ record: TVRecord) -> CastTVDriver? {
        guard record.kind != "cast", let host = record.castHost else { return nil }
        if let existing = castHelpers[record.id] { return existing }
        let helper = CastTVDriver(record: TVRecord(id: record.id + "-cast", name: record.name, kind: "cast", host: host))
        castHelpers[record.id] = helper
        return helper
    }

    /// Keeps the record a driver refreshed (a new Samsung token) without restarting the driver.
    private func update(_ record: TVRecord) {
        guard let i = records.firstIndex(where: { $0.id == record.id }), records[i] != record else { return }
        records[i] = record
        save()
    }

    private func drop(_ id: String) {
        drivers.removeValue(forKey: id)?.close()
        castHelpers.removeValue(forKey: id)?.close()
    }

    // MARK: - DeviceService

    public func devices() async throws -> [ServiceDevice] {
        records.map { r in
            var d = ServiceDevice(id: r.id, name: r.name, kind: .tv)
            d.detail = [Self.kindTitle(r.kind), r.model, r.host].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            d.online = problems[r.id] == nil
            return d
        }
    }

    public func read(_ ids: Set<String>) async throws -> [String: DeviceReading] {
        var out: [String: DeviceReading] = [:]
        for id in ids {
            guard let record = records.first(where: { $0.id == id }), let driver = driver(id) else { continue }
            do {
                var reading = try await withTimeout(6) { try await driver.read() }
                if let cast = castHelper(record), reading.tv?["on"] as? Bool != false,
                   let extra = try? await withTimeout(3, { try await cast.read() }).tv {
                    // Cast knows what plays and how far; the TV's own protocol knows the rest.
                    var tv = reading.tv ?? [:]
                    for key in ["title", "playing"] where tv[key] == nil { tv[key] = extra[key] }
                    if tv["app"] == nil || (tv["app"] as? String)?.isEmpty == true { tv["app"] = extra["app"] }
                    reading.tv = tv
                }
                problems[id] = nil
                out[id] = reading
            } catch {
                problems[id] = error.localizedDescription
                out[id] = DeviceReading(tv: ["on": false], online: false)
            }
        }
        return out
    }

    public func send(kind: DeviceKind, id: String, patch: [String: Any], state: [String: Any]) async throws {
        guard let record = records.first(where: { $0.id == id }), let driver = driver(id) else {
            throw ServiceFailure("This TV is no longer paired")
        }
        // A TV that is off and asleep on the network may only wake by Wake-on-LAN.
        if patch["on"] as? Bool == true, let mac = record.mac {
            await WakeOnLAN.send(mac: mac, host: record.host)
        }
        // Media keys reach a Cast-only session (a phone casting) through Cast.
        if let cast = castHelper(record), let key = patch["key"] as? String, ["playpause", "play", "pause", "stop"].contains(key),
           (try? await cast.sendMedia(key)) == true {
            return
        }
        do {
            try await withTimeout(8) { try await driver.send(patch) }
        } catch {
            // A driver whose connection went stale is made again on the next command.
            drop(id)
            throw error
        }
    }

    public func watch(_ ids: Set<String>) {
        watched = ids
        for (id, driver) in drivers { driver.watch(ids.contains(id)) }
        for id in ids where drivers[id] == nil { _ = driver(id) }
    }

    public func disconnect() {
        for id in Array(drivers.keys) { drop(id) }
        pending?.cancel()
        pending = nil
        records = []
        problems = [:]
        save()
    }

    // MARK: - Pairing

    /// TVs found on this network (Bonjour, and SSDP where the system allows it), with the ones
    /// already paired marked.
    public func discover() async -> [[String: Any]] {
        let found = await TVDiscovery.scan()
        return found.map { tv in
            var d = tv.dictionary
            d["paired"] = records.contains { $0.host == tv.host && $0.kind == tv.kind }
            return d
        }
    }

    /// Starts pairing the TV at `host`. Android TV and Apple TV answer with a code on screen
    /// (`finishPairing`); Samsung and LG wait for the owner to allow House Control on the TV;
    /// Roku and Cast need nothing. Returns the service info, with `pairing` set while a code is due.
    public func pair(kind: String, host: String, port: Int?, name: String?, model: String? = nil,
                     maker: String? = nil, castHost: String? = nil, companionPort: Int? = nil) async throws -> [String: Any] {
        let host = host.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { throw ServiceFailure("Type the TV's address") }
        let kind = kind.isEmpty ? try await TVDiscovery.probe(host) : kind
        var record = TVRecord(id: Self.newId(kind: kind, host: host), name: name?.isEmpty == false ? name! : Self.kindTitle(kind),
                              kind: kind, host: host, port: port, model: model, maker: maker, castHost: castHost)
        if let old = records.first(where: { $0.host == host && $0.kind == kind }) { record.id = old.id }
        switch kind {
        case "androidtv":
            pending?.cancel()
            pending = nil
            let identity = try AndroidTVIdentity.make()
            record.secrets = identity.secrets
            let pairing = AndroidTVPairing(host: host, port: 6467, identity: identity)
            try await pairing.start(clientName: "House Control")
            if record.castHost == nil { record.castHost = await TVDiscovery.castHost(near: host) }
            pending = .androidTV(record: record, pairing: pairing)
            return info
        case "appletv":
            pending?.cancel()
            pending = nil
            record.maker = "Apple"
            let port = port ?? 7000
            record.port = port
            if let fetched = await AppleTVInfo.fetch(host: host, port: port, timeout: 3) {
                if record.name.isEmpty || record.name == Self.kindTitle("appletv"), let fetchedName = fetched.name {
                    record.name = fetchedName
                }
                record.model = fetched.model ?? record.model
                record.mac = fetched.mac ?? record.mac
            }
            let compPort: Int?
            if let companionPort { compPort = companionPort }
            else { compPort = await TVDiscovery.companionPort(near: host, seconds: 1.5) }
            let pairing = AppleTVPairing(record: record, companionPort: compPort)
            try await pairing.start()
            pending = .appleTV(pairing: pairing)
            return info
        case "samsung":
            record = try await SamsungTVDriver.pair(record)
        case "lg":
            record = try await LGTVDriver.pair(record)
        case "roku":
            record = try await RokuTVDriver.probe(record)
        case "cast":
            record = try await CastTVDriver.probe(record)
        default:
            throw ServiceFailure("House Control cannot pair this kind of TV")
        }
        add(record)
        return info
    }

    /// Finishes an Android TV or Apple TV pairing step with the code on the TV's screen.
    public func finishPairing(code: String) async throws -> [String: Any] {
        guard let current = pending else { throw ServiceFailure("Start pairing again: the TV no longer shows a code") }
        let trimmed = code.trimmingCharacters(in: .whitespaces).uppercased()
        switch current {
        case .androidTV(let record, let pairing):
            try await pairing.finish(code: trimmed)
            pending = nil
            var paired = record
            // The remote port says who made the TV and what it is.
            let probe = AndroidTVDriver(record: paired)
            if (try? await withTimeout(6, { try await probe.read() })) != nil {
                paired.model = probe.model.flatMap { $0.isEmpty ? nil : $0 } ?? paired.model
                paired.maker = probe.vendor.flatMap { $0.isEmpty ? nil : $0 } ?? paired.maker
            }
            probe.close()
            add(paired)
            return info
        case .appleTV(let pairing):
            let done = try await pairing.finish(code: trimmed)
            if done {
                pending = nil
                add(pairing.record)
            }
            return info
        }
    }

    /// Completes an Apple TV pairing after Stage 1 without pairing Companion (apps and typing).
    public func skipPairing() throws -> [String: Any] {
        guard case .appleTV(let pairing) = pending, pairing.canSkip else {
            throw ServiceFailure("Start pairing again: the TV no longer shows a code")
        }
        let paired = pairing.skip()
        pending = nil
        add(paired)
        return info
    }

    public func cancelPairing() {
        pending?.cancel()
        pending = nil
    }

    /// Forgets one TV.
    public func remove(_ id: String) {
        drop(id)
        records.removeAll { $0.id == id }
        problems[id] = nil
        save()
    }

    private func add(_ record: TVRecord) {
        drop(record.id)
        records.removeAll { $0.id == record.id }
        records.append(record)
        problems[record.id] = nil
        save()
        onChange?()
    }

    static func newId(kind: String, host: String) -> String {
        "\(kind)-" + UUID().uuidString.prefix(8).lowercased()
    }

    // MARK: - Shared with paired devices

    /// Every paired TV with what pairing gave, for a paired iPhone or Mac.
    public var shareable: [String: Any]? {
        guard !records.isEmpty, let data = try? JSONEncoder().encode(records),
              let list = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return ["tvs": list]
    }

    /// Takes the TVs another device paired.
    public func adopt(_ shared: [String: Any]) {
        guard let list = shared["tvs"], let data = try? JSONSerialization.data(withJSONObject: list),
              let incoming = try? JSONDecoder().decode([TVRecord].self, from: data) else { return }
        for id in Array(drivers.keys) { drop(id) }
        records = incoming
        save()
    }
}

/// Runs `work`, giving up after `seconds`.
func withTimeout<T>(_ seconds: Double, _ work: @escaping @MainActor () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { @MainActor in try await work() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw ServiceFailure("The TV did not answer")
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw ServiceFailure("The TV did not answer") }
        return first
    }
}
