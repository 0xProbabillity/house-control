import Foundation

/// Roborock robot vacuums, through Roborock's cloud: the same account and the same MQTT
/// broker the Roborock app uses. Signing in takes a code Roborock emails to the owner; the
/// session it hands out does not run out on its own, so it is kept and shared with the paired
/// iPhones like the other platforms' connections.
///
/// The account API lists the home's robots and rooms (with each robot's own encryption key);
/// everything else goes to the robot as an encrypted RPC over MQTT. The broker connection is
/// opened when the panel first asks for a robot and dropped after two quiet minutes, so a
/// hidden app holds no connection open. Only robots speaking protocol "1.0" (the S, Q and
/// Qrevo lines) are supported; newer "A01"/"B01" ones are listed but cannot be controlled yet.
@MainActor
public final class RoborockService: DeviceService {
    public let id = "roborock"
    public let title = "Roborock"
    public var onChange: (() -> Void)?

    // MARK: - What is kept

    /// The `rriot` block of the sign-in: the IoT API and MQTT keys.
    struct RRiot: Codable, Equatable {
        var u: String
        var s: String
        var h: String
        var k: String
        var r: Reference

        struct Reference: Codable, Equatable {
            var r: String?
            /// The IoT API ("https://api-eu.roborock.com").
            var a: String
            /// The MQTT broker ("ssl://mqtt-eu-3.roborock.com:8883").
            var m: String
            var l: String?
        }
    }

    /// The account's session, as the login answered it.
    struct UserData: Codable, Equatable {
        var uid: Int?
        var token: String
        var rruid: String?
        var region: String?
        var countryCode: String?
        var country: String?
        var nickname: String?
        var rriot: RRiot
    }

    struct Config: Codable {
        /// Made once per installation (see `RoborockProtocol.newDeviceIdentifier`).
        var deviceIdentifier: String
        var email: String?
        /// The account's regional API ("https://euiot.roborock.com").
        var baseURL: String?
        /// Nil until signed in, and again after a disconnect.
        var user: UserData?
    }

    /// Where an email's account lives, found before asking for a code.
    struct Region {
        var url: String
        var country: String?
        var countryCode: String?
    }

    /// One robot from the home data.
    struct Robot: Equatable {
        var duid: String
        var name: String
        var localKey: String
        var protocolVersion: String
        var online: Bool
        var model: String
        var productName: String
        var category: String

        var isVacuum: Bool { category == "robot.vacuum.cleaner" }
        var supported: Bool { isVacuum && protocolVersion == "1.0" && !localKey.isEmpty }
    }

    struct Home: Equatable {
        var robots: [String: Robot]
        /// The account's room ids (as text) → their names.
        var rooms: [String: String]
    }

    private let vault: SecretStore
    private var config: Config
    private let session: URLSession
    /// Set when Roborock ended the session: only a new sign-in brings it back.
    public private(set) var needsSignIn = false
    /// The region found by `requestCode`, for the `connect` that follows.
    private var pending: (email: String, region: Region)?

    // Home data: Roborock allows only a few reads an hour.
    private var home: Home?
    private var homeFetched = Date.distantPast
    private var homeLoading: Task<Home, Error>?
    private var homeFailedAt = Date.distantPast
    private var homeError: Error?
    private var rrHomeId: Int?

    // The robots' last answers.
    private var statuses: [String: [String: Any]] = [:]
    private var roomMaps: [String: (rooms: [[String: String]], fetched: Date)] = [:]
    private var watched: Set<String> = []
    private var changePending = false

    // MQTT, while in use.
    private var mqtt: RoborockMQTT?
    private var opening: Task<RoborockMQTT, Error>?
    private var subscribed: Set<String> = []
    private var lastUsed = Date()
    private var idleWatch: Task<Void, Never>?
    private var retryAt = Date.distantPast
    private var retryDelay: TimeInterval = 10
    private var brokerError: Error?
    private var replies: [Int: CheckedContinuation<Any, Error>] = [:]

    static let bases = ["https://usiot.roborock.com", "https://euiot.roborock.com",
                        "https://cniot.roborock.com", "https://ruiot.roborock.com"]
    static let homeLifetime: TimeInterval = 30 * 60
    static let idleTimeout: TimeInterval = 120
    static let replyTimeout: TimeInterval = 10

    public init(vault: SecretStore) {
        self.vault = vault
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        session = URLSession(configuration: configuration)
        config = vault.read().flatMap { try? JSONDecoder().decode(Config.self, from: $0) }
            ?? Config(deviceIdentifier: RoborockProtocol.newDeviceIdentifier())
    }

    public var isConnected: Bool { config.user != nil }

    public var info: [String: Any] {
        guard let user = config.user else { return ["connected": false] }
        var out: [String: Any] = ["connected": true, "email": config.email ?? "", "nickname": user.nickname ?? "",
                                  "region": (user.region ?? user.country ?? "").uppercased()]
        if needsSignIn { out["needsSignIn"] = true }
        if let brokerError, retryAt > Date() { out["error"] = brokerError.localizedDescription }
        return out
    }

    /// For the paired devices: the session, the email and this installation's identifier,
    /// which the account API expects to go together.
    public var shareable: [String: Any]? {
        guard config.user != nil, let data = try? JSONEncoder().encode(config) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    public func adopt(_ shared: [String: Any]?) {
        guard let shared, let data = try? JSONSerialization.data(withJSONObject: shared),
              let incoming = try? JSONDecoder().decode(Config.self, from: data), incoming.user != nil else {
            if isConnected { disconnect() }
            return
        }
        guard incoming.user != config.user || incoming.email != config.email else { return }
        dropBroker()
        forgetCaches()
        config = incoming
        needsSignIn = false
        vault.write(try? JSONEncoder().encode(config))
    }

    public func disconnect() {
        dropBroker()
        forgetCaches()
        config = Config(deviceIdentifier: config.deviceIdentifier)
        pending = nil
        needsSignIn = false
        vault.write(try? JSONEncoder().encode(config))
    }

    public func watch(_ ids: Set<String>) { watched = ids }

    private func forgetCaches() {
        home = nil
        homeFetched = .distantPast
        homeFailedAt = .distantPast
        homeError = nil
        homeLoading?.cancel()
        homeLoading = nil
        rrHomeId = nil
        statuses = [:]
        roomMaps = [:]
        retryAt = .distantPast
        retryDelay = 10
        brokerError = nil
    }

    // MARK: - Signing in

    /// Asks Roborock to email a sign-in code to `email`.
    public func requestCode(email raw: String) async throws {
        let email = try Self.checkEmail(raw)
        let clientId = RoborockProtocol.clientId(email: email, deviceIdentifier: config.deviceIdentifier)
        var lastError: Error?
        for base in Self.bases {
            let region: Region
            do {
                region = try await discover(email: email, base: base)
            } catch let failure as ServiceFailure where failure.message.contains("not a valid") {
                throw failure
            } catch {
                lastError = error
                continue
            }
            let answer: Answer
            if region.country != nil {
                answer = try await api("POST", region.url + "/api/v4/email/code/send",
                                       form: [("email", email), ("type", "login"), ("platform", "")],
                                       headers: ["header_clientlang": "en", "header_clientid": clientId])
            } else {
                answer = try await api("POST", region.url + "/api/v1/sendEmailCode",
                                       query: [("username", email), ("type", "auth")],
                                       headers: ["header_clientid": clientId])
            }
            if answer.code == 3030 { lastError = Self.failure(answer); continue }
            guard answer.code == 200 else { throw Self.failure(answer) }
            pending = (email, region)
            return
        }
        throw lastError ?? ServiceFailure("Roborock could not be reached. Check the internet connection and try again.")
    }

    /// Signs in with the emailed code and keeps the session.
    public func connect(email raw: String, code rawCode: String) async throws {
        let email = try Self.checkEmail(raw)
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { throw ServiceFailure("Enter the code Roborock emailed you.") }
        let region: Region
        if let pending, pending.email == email {
            region = pending.region
        } else {
            region = try await firstRegion(email: email)
        }
        let clientId = RoborockProtocol.clientId(email: email, deviceIdentifier: config.deviceIdentifier)
        let answer: Answer
        if let country = region.country {
            let ks = RoborockProtocol.randomAlphanumeric(16)
            let sign = try await api("POST", region.url + "/api/v3/key/sign", query: [("s", ks)],
                                     headers: ["header_clientid": clientId])
            guard sign.code == 200, let k = (sign.data as? [String: Any])?["k"] as? String else { throw Self.failure(sign) }
            let agreement = try? await api("GET", region.url + "/api/v3/app/agreement/latest", query: [("country", country)],
                                           headers: ["header_clientlang": "en", "header_clientid": clientId])
            let versions = agreement?.data as? [String: Any] ?? [:]
            let major = (versions["majorVersion"] as? NSNumber)?.intValue ?? 14
            let minor = (versions["minorVersion"] as? NSNumber)?.intValue ?? 0
            answer = try await api("POST", region.url + "/api/v4/auth/email/login/code",
                                   form: [("country", country), ("countryCode", region.countryCode ?? ""), ("email", email),
                                          ("code", code), ("majorVersion", String(major)), ("minorVersion", String(minor))],
                                   headers: ["x-mercy-ks": ks, "x-mercy-k": k, "header_clientlang": "en",
                                             "header_appversion": "4.54.02", "header_phonesystem": "iOS",
                                             "header_phonemodel": "iPhone16,1", "header_clientid": clientId])
        } else {
            answer = try await api("POST", region.url + "/api/v1/loginWithCode",
                                   query: [("username", email), ("verifycode", code), ("verifycodetype", "AUTH_EMAIL_CODE")],
                                   headers: ["header_clientid": clientId])
        }
        guard answer.code == 200 else { throw Self.failure(answer) }
        guard let data = answer.data as? [String: Any], let user = Self.userData(data) else {
            throw ServiceFailure("Roborock signed in, but its answer had no session in it.")
        }
        dropBroker()
        forgetCaches()
        config.email = email
        config.baseURL = region.url
        config.user = user
        needsSignIn = false
        pending = nil
        vault.write(try? JSONEncoder().encode(config))
        // The robots are listed now, so the editor has them at once; a failure here is not the sign-in's.
        _ = try? await loadHome(force: true)
    }

    private static func checkEmail(_ raw: String) throws -> String {
        let email = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard email.contains("@"), email.count > 3 else {
            throw ServiceFailure("Enter the email address of your Roborock account.")
        }
        return email
    }

    /// Asks one of Roborock's servers which regional server holds this email's account.
    private func discover(email: String, base: String) async throws -> Region {
        let answer = try await api("POST", base + "/api/v1/getUrlByEmail", query: [("email", email), ("needtwostepauth", "false")])
        guard answer.code == 200, let data = answer.data as? [String: Any], let url = data["url"] as? String, !url.isEmpty else {
            throw Self.failure(answer)
        }
        return Region(url: url, country: Self.text(data["country"]), countryCode: Self.text(data["countrycode"]))
    }

    private func firstRegion(email: String) async throws -> Region {
        var lastError: Error?
        for base in Self.bases {
            do { return try await discover(email: email, base: base) } catch { lastError = error }
        }
        throw lastError ?? ServiceFailure("Roborock could not be reached.")
    }

    /// The login's answer, kept with the names this app stores it under.
    static func userData(_ data: [String: Any]) -> UserData? {
        guard let token = text(data["token"]), let r = data["rriot"] as? [String: Any],
              let u = text(r["u"]), let s = text(r["s"]), let h = text(r["h"]), let k = text(r["k"]),
              let ref = r["r"] as? [String: Any], let a = text(ref["a"]), let m = text(ref["m"]) else { return nil }
        return UserData(uid: (data["uid"] as? NSNumber)?.intValue ?? text(data["uid"]).flatMap { Int($0) },
                        token: token, rruid: text(data["rruid"]), region: text(data["region"]),
                        countryCode: text(data["countrycode"]), country: text(data["country"]), nickname: text(data["nickname"]),
                        rriot: RRiot(u: u, s: s, h: h, k: k, r: .init(r: text(ref["r"]), a: a, m: m, l: text(ref["l"]))))
    }

    private static func text(_ value: Any?) -> String? {
        if let s = value as? String, !s.isEmpty { return s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    /// The account API's error codes, in words the owner can act on.
    static func failure(_ answer: Answer) -> ServiceFailure {
        switch answer.code {
        case 2003: return ServiceFailure("Roborock says this is not a valid email address.")
        case 2008: return ServiceFailure("There is no Roborock account with this email. Check it, or create the account in the Roborock app first.")
        case 9002: return ServiceFailure("Roborock has sent too many codes to this email. Wait an hour and ask for a new one.")
        case 2018: return ServiceFailure("That code is not right or has expired. Ask for a new one.")
        case 3009: return ServiceFailure("Open the Roborock app and accept its latest user agreement, then sign in here again.")
        case 3006: return ServiceFailure("Open the Roborock app and accept its user agreement again. (Accounts made in Mi Home cannot sign in here.)")
        case 3039: return ServiceFailure("Roborock says this account belongs to another region. Sign in to the Roborock app once, then try again.")
        case 3030: return ServiceFailure("Roborock could not find this account in its regions.")
        case 2010: return ServiceFailure("Roborock ended the session. Sign in again under Connections → Roborock.")
        default:
            let text = answer.message.isEmpty ? "" : " (\(answer.message))"
            return ServiceFailure("Roborock answered \(answer.code)\(text).")
        }
    }

    // MARK: - HTTP

    struct Answer {
        var code: Int
        var message: String
        var data: Any?
    }

    /// The characters a query or form value keeps as they are; "+" and "@" are escaped.
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func encode(_ pairs: [(String, String)]) -> String {
        pairs.map { "\($0.0.addingPercentEncoding(withAllowedCharacters: unreserved) ?? $0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: unreserved) ?? $0.1)" }
            .joined(separator: "&")
    }

    /// The account API: `{"code": 200, "msg": "success", "data": …}`.
    private func api(_ method: String, _ address: String, query: [(String, String)] = [], form: [(String, String)]? = nil,
                     headers: [String: String] = [:]) async throws -> Answer {
        let full = query.isEmpty ? address : address + "?" + Self.encode(query)
        guard let url = URL(string: full) else { throw ServiceFailure("Roborock gave an address this app cannot use.") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let form {
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(Self.encode(form).utf8)
        }
        let data: Data
        do {
            (data, _) = try await session.data(for: request)
        } catch {
            throw ServiceFailure("Roborock did not answer: \(error.localizedDescription)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ServiceFailure("Roborock answered with something this app does not understand.")
        }
        let code = (json["code"] as? NSNumber)?.intValue ?? Int(Self.text(json["code"]) ?? "") ?? 0
        let payload = json["data"].flatMap { $0 is NSNull ? nil : $0 }
        return Answer(code: code, message: Self.text(json["msg"]) ?? "", data: payload)
    }

    /// The IoT API, signed with Hawk: `{"success": true, "result": …}`.
    private func iot(_ path: String, user: UserData) async throws -> Any? {
        guard let url = URL(string: user.rriot.r.a + path) else { throw ServiceFailure("Roborock gave an address this app cannot use.") }
        var request = URLRequest(url: url)
        request.setValue(RoborockProtocol.hawk(id: user.rriot.u, session: user.rriot.s, key: user.rriot.h, path: path,
                                               timestamp: Int(Date().timeIntervalSince1970), nonce: RoborockProtocol.hawkNonce()),
                         forHTTPHeaderField: "Authorization")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ServiceFailure("Roborock did not answer: \(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            needsSignIn = true
            throw Self.failure(Answer(code: 2010, message: ""))
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], json["success"] as? Bool == true else {
            throw ServiceFailure("Roborock could not list your home (HTTP \(status)).")
        }
        return json["result"]
    }

    // MARK: - Home data

    /// The home's robots and rooms, read at most every half hour (`force`: at most every minute).
    private func loadHome(force: Bool = false) async throws -> Home {
        let age = Date().timeIntervalSince(homeFetched)
        if let home, age < (force ? 60 : Self.homeLifetime) { return home }
        if let homeLoading { return try await homeLoading.value }
        // After a failure, wait a minute before asking again: the rate limits are tight.
        if Date().timeIntervalSince(homeFailedAt) < 60 {
            if let home { return home }
            throw homeError ?? ServiceFailure("Roborock could not list your home.")
        }
        let task = Task { @MainActor () throws -> Home in try await self.fetchHome() }
        homeLoading = task
        defer { homeLoading = nil }
        do {
            let fresh = try await task.value
            home = fresh
            homeFetched = Date()
            return fresh
        } catch {
            homeFailedAt = Date()
            homeError = error
            if let home, !needsSignIn { return home }
            throw error
        }
    }

    private func fetchHome() async throws -> Home {
        guard let user = config.user, let base = config.baseURL else { throw ServiceFailure("Sign in to Roborock first.") }
        if needsSignIn { throw Self.failure(Answer(code: 2010, message: "")) }
        if rrHomeId == nil {
            let clientId = RoborockProtocol.clientId(email: config.email ?? "", deviceIdentifier: config.deviceIdentifier)
            let answer = try await api("GET", base + "/api/v1/getHomeDetail",
                                       headers: ["Authorization": user.token, "header_clientid": clientId])
            if answer.code == 2010 { needsSignIn = true }
            guard answer.code == 200, let id = ((answer.data as? [String: Any])?["rrHomeId"] as? NSNumber)?.intValue else {
                throw answer.code == 200 ? ServiceFailure("This Roborock account has no home yet. Add the robot in the Roborock app first.")
                                         : Self.failure(answer)
            }
            rrHomeId = id
        }
        let result = try await iot("/v3/user/homes/\(rrHomeId!)", user: user)
        return Self.home(from: result as? [String: Any] ?? [:])
    }

    static func home(from result: [String: Any]) -> Home {
        var products: [String: [String: Any]] = [:]
        for product in result["products"] as? [[String: Any]] ?? [] {
            if let id = text(product["id"]) { products[id] = product }
        }
        var robots: [String: Robot] = [:]
        let all = (result["devices"] as? [[String: Any]] ?? []) + (result["receivedDevices"] as? [[String: Any]] ?? [])
        for device in all {
            guard let duid = text(device["duid"]) else { continue }
            let product = text(device["productId"]).flatMap { products[$0] } ?? [:]
            robots[duid] = Robot(duid: duid, name: text(device["name"]) ?? "Roborock", localKey: text(device["localKey"]) ?? "",
                                 protocolVersion: text(device["pv"]) ?? "", online: device["online"] as? Bool ?? true,
                                 model: text(product["model"]) ?? "", productName: text(product["name"]) ?? "",
                                 category: text(product["category"]) ?? "")
        }
        var rooms: [String: String] = [:]
        for room in result["rooms"] as? [[String: Any]] ?? [] {
            if let id = text(room["id"]), let name = text(room["name"]) { rooms[id] = name }
        }
        return Home(robots: robots, rooms: rooms)
    }

    // MARK: - Devices

    /// The account's robot vacuums. Other Roborock appliances (wet-dry vacuums, washers) are
    /// left out: the panel has nothing to show them as. Vacuums on the newer protocols are
    /// listed, offline, so the owner sees why they cannot be linked.
    public func devices() async throws -> [ServiceDevice] {
        let home = try await loadHome(force: true)
        return home.robots.values.filter(\.isVacuum).sorted { $0.name < $1.name }.map { robot in
            var device = ServiceDevice(id: robot.duid, name: robot.name, kind: .vacuum)
            device.online = robot.supported && robot.online
            let product = robot.productName.isEmpty ? "Roborock" : robot.productName
            let what = [product, robot.model].filter { !$0.isEmpty }.joined(separator: " · ")
            device.detail = robot.supported ? what : what + " · not supported yet"
            return device
        }
    }

    public func read(_ ids: Set<String>) async throws -> [String: DeviceReading] {
        guard !ids.isEmpty else { return [:] }
        if needsSignIn { throw Self.failure(Answer(code: 2010, message: "")) }
        let home = try await loadHome()
        var out: [String: DeviceReading] = [:]
        var live: [String] = []
        for id in ids {
            guard let robot = home.robots[id] else { continue }
            if robot.supported && robot.online { live.append(id) } else { out[id] = DeviceReading(online: false) }
        }
        guard !live.isEmpty else { return out }
        _ = try await broker()
        // One request per robot, all at once over the one connection.
        let asks = live.map { duid in Task { @MainActor in await self.refresh(duid) } }
        for (duid, ask) in zip(live, asks) {
            switch await ask.value {
            case .answered:
                guard let status = statuses[duid] else { continue }
                let (state, online) = RoborockStatus.reading(status)
                out[duid] = DeviceReading(vacuum: state, vacuumFeatures: RoborockStatus.features(status, rooms: roomMaps[duid]?.rooms ?? []),
                                          online: online)
            case .silent:
                out[duid] = DeviceReading(online: false)
            case .failed:
                continue
            }
        }
        return out
    }

    private enum Outcome { case answered, silent, failed }

    /// Reads a robot's status, and its rooms when they are not known or are old.
    private func refresh(_ duid: String) async -> Outcome {
        do {
            let result = try await call(duid, "get_status")
            guard let status = (result as? [[String: Any]])?.first ?? result as? [String: Any] else { return .failed }
            statuses[duid] = status
        } catch is NoReply {
            return .silent
        } catch {
            return .failed
        }
        if Date().timeIntervalSince(roomMaps[duid]?.fetched ?? .distantPast) > Self.homeLifetime {
            if let mapping = try? await call(duid, "get_room_mapping") {
                roomMaps[duid] = (Self.rooms(mapping, names: home?.rooms ?? [:]), Date())
            } else {
                roomMaps[duid] = (roomMaps[duid]?.rooms ?? [], Date().addingTimeInterval(60 - Self.homeLifetime)) // retry in a minute
            }
        }
        return .answered
    }

    /// `get_room_mapping`'s `[[segment, "iot room id", …], …]` with the rooms' names.
    static func rooms(_ mapping: Any, names: [String: String]) -> [[String: String]] {
        (mapping as? [[Any]] ?? []).compactMap { entry in
            guard let segment = entry.first.flatMap({ text($0) }) else { return nil }
            let room = entry.count > 1 ? text(entry[1]) : nil
            return ["id": segment, "name": room.flatMap { names[$0] } ?? "Room \(segment)"]
        }
    }

    public func send(kind: DeviceKind, id: String, patch: [String: Any], state: [String: Any]) async throws {
        guard kind == .vacuum else { return }
        let home = try await loadHome()
        guard let robot = home.robots[id] else { throw ServiceFailure("This robot is no longer in the Roborock account.") }
        guard robot.supported else { throw ServiceFailure("\(robot.name) uses a protocol this app does not support yet.") }
        if let fan = patch["fan"] as? String {
            let percent = (statuses[id]?.double("fan_power")).map { RoborockStatus.isPercentFan(Int($0)) } ?? false
            guard let value = RoborockStatus.fanValue(fan, percent: percent) else { throw ServiceFailure("Unknown suction power “\(fan)”.") }
            try Self.check(try await call(id, "set_custom_mode", [value]), what: "suction power")
            statuses[id]?["fan_power"] = value
        }
        if let mop = patch["mop"] as? String {
            guard let value = RoborockStatus.mopValue(mop) else { throw ServiceFailure("Unknown water level “\(mop)”.") }
            try Self.check(try await call(id, "set_water_box_custom_mode", [value]), what: "water level")
            statuses[id]?["water_box_mode"] = value
        }
        if let action = patch["action"] as? String {
            let rooms = (patch["rooms"] as? [Any] ?? []).compactMap { Self.text($0).flatMap { Int($0) } }
            let (method, params) = try Self.command(action, rooms: rooms, status: statuses[id])
            try Self.check(try await call(id, method, params), what: action)
        }
        // The robot moves on from here: read it again shortly rather than at the next poll.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self?.onChange?()
        }
    }

    /// The RPC for a panel action. "clean" carries on a paused room or zone clean, as the
    /// Roborock app's start button does, instead of starting the whole home over.
    static func command(_ action: String, rooms: [Int], status: [String: Any]?) throws -> (String, Any) {
        switch action {
        case "clean":
            if !rooms.isEmpty { return ("app_segment_clean", [["segments": rooms]]) }
            let paused = status?.double("state").map(Int.init) == 10
            switch status?.double("in_cleaning").map(Int.init) {
            case 3 where paused: return ("resume_segment_clean", [] as [Any])
            case 2 where paused: return ("resume_zoned_clean", [] as [Any])
            default: return ("app_start", [] as [Any])
            }
        case "pause": return ("app_pause", [] as [Any])
        case "stop": return ("app_stop", [] as [Any])
        case "dock": return ("app_charge", [] as [Any])
        case "locate": return ("find_me", [] as [Any])
        default: throw ServiceFailure("Roborock vacuums cannot “\(action)”.")
        }
    }

    /// "ok" or ["ok"] is done; "unknown_method" means this model has no such command.
    static func check(_ result: Any, what: String) throws {
        let value = (result as? [Any])?.first ?? result
        if value as? String == "unknown_method" { throw ServiceFailure("This Roborock does not support changing the \(what).") }
    }

    // MARK: - RPC over MQTT

    /// The robot did not answer in time: it is most likely offline.
    struct NoReply: LocalizedError {
        var errorDescription: String? { "The robot did not answer." }
    }

    /// Sends one RPC to a robot and waits for its answer's `result`.
    private func call(_ duid: String, _ method: String, _ params: Any = [] as [Any]) async throws -> Any {
        guard let robot = home?.robots[duid], let user = config.user else { throw ServiceFailure("This robot is not in the Roborock account.") }
        let client = try await broker()
        let topics = try topics(duid)
        if !subscribed.contains(duid) {
            try await client.subscribe(topics.replies)
            subscribed.insert(duid)
        }
        lastUsed = Date()
        var requestId = Int.random(in: 10000...32767)
        while replies[requestId] != nil { requestId = Int.random(in: 10000...32767) }
        let timestamp = UInt32(Date().timeIntervalSince1970)
        let payload = RoborockProtocol.requestPayload(id: requestId, method: method, params: params, timestamp: timestamp,
                                                      security: (RoborockProtocol.endpoint(k: user.rriot.k),
                                                                 RoborockProtocol.hex(RoborockProtocol.randomBytes(16))))
        let frame = RoborockProtocol.Frame(seq: UInt32.random(in: 100_000...999_999), random: UInt32.random(in: 10000...99999),
                                           timestamp: timestamp, proto: 101, payload: payload)
        let data = try RoborockProtocol.encode(frame, localKey: robot.localKey)
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.replyTimeout * 1_000_000_000))
            guard !Task.isCancelled, let waiting = self?.replies.removeValue(forKey: requestId) else { return }
            waiting.resume(throwing: NoReply())
        }
        defer { timer.cancel() }
        let answer: Any = try await withCheckedThrowingContinuation { continuation in
            replies[requestId] = continuation
            Task { @MainActor [weak self] in
                do {
                    try await client.publish(topics.requests, data)
                } catch {
                    self?.replies.removeValue(forKey: requestId)?.resume(throwing: error)
                }
            }
        }
        lastUsed = Date()
        return answer
    }

    private func topics(_ duid: String) throws -> (requests: String, replies: String) {
        guard let user = config.user else { throw ServiceFailure("Sign in to Roborock first.") }
        let name = RoborockProtocol.mqttCredentials(u: user.rriot.u, s: user.rriot.s, k: user.rriot.k).username
        return ("rr/m/i/\(user.rriot.u)/\(name)/\(duid)", "rr/m/o/\(user.rriot.u)/\(name)/\(duid)")
    }

    /// A frame from a robot: an answer to a request, or a change it pushed on its own.
    private func received(topic: String, data: Data) {
        guard let duid = topic.split(separator: "/").last.map(String.init), let robot = home?.robots[duid],
              let frame = try? RoborockProtocol.decode(data, localKey: robot.localKey), frame.proto == 102,
              let json = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
              let dps = json["dps"] as? [String: Any] else { return }
        if let text = dps["102"] as? String, let reply = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
           let id = (reply["id"] as? NSNumber)?.intValue, let waiting = replies.removeValue(forKey: id) {
            if let error = reply["error"] {
                waiting.resume(throwing: Self.rpcFailure(error))
            } else {
                waiting.resume(returning: reply["result"] ?? NSNull())
            }
        }
        // Pushed changes: state, battery, suction, water, error.
        let pushed = ["121": "state", "122": "battery", "123": "fan_power", "124": "water_box_mode", "120": "error_code"]
        var changed = false
        for (dp, key) in pushed {
            guard let value = dps[dp] as? NSNumber, statuses[duid] != nil else { continue }
            statuses[duid]?[key] = value.intValue
            changed = true
        }
        guard changed, watched.contains(duid), !changePending else { return }
        changePending = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            self?.changePending = false
            self?.onChange?()
        }
    }

    static func rpcFailure(_ error: Any) -> ServiceFailure {
        let info = error as? [String: Any] ?? [:]
        let code = (info["code"] as? NSNumber)?.intValue
        if code == -10007 { return ServiceFailure("The vacuum cannot do that right now.") }
        let message = text(info["message"]) ?? text(error) ?? "unknown error"
        return ServiceFailure("The vacuum refused: \(message)")
    }

    // MARK: - Broker connection

    /// The MQTT connection, opened on first use and kept while the robots are being asked.
    private func broker() async throws -> RoborockMQTT {
        lastUsed = Date()
        if let mqtt, mqtt.isOpen { return mqtt }
        if let opening { return try await opening.value }
        if Date() < retryAt { throw brokerError ?? ServiceFailure("Roborock's server is not reachable right now.") }
        guard let user = config.user else { throw ServiceFailure("Sign in to Roborock first.") }
        let task = Task { @MainActor () throws -> RoborockMQTT in try await self.open(user) }
        opening = task
        defer { opening = nil }
        do {
            let client = try await task.value
            retryDelay = 10
            brokerError = nil
            return client
        } catch let refused as RoborockMQTT.Refused {
            // 135: not authorized, which Roborock also answers to a client that connects too
            // often. Trying again soon only extends the ban.
            retryAt = Date().addingTimeInterval(refused.reason == 135 ? 3 * 3600 : 3600)
            brokerError = ServiceFailure(refused.reason == 135
                ? "Roborock's server turned the connection down (not authorized). The app will try again in a few hours; signing in again may help."
                : "Roborock's server refused the connection (code \(refused.reason)). Sign in again under Connections → Roborock.")
            throw brokerError!
        } catch {
            retryAt = Date().addingTimeInterval(retryDelay)
            retryDelay = min(retryDelay * 1.5, 600)
            brokerError = ServiceFailure("Roborock's server could not be reached: \(error.localizedDescription)")
            throw brokerError!
        }
    }

    private func open(_ user: UserData) async throws -> RoborockMQTT {
        guard let parts = URLComponents(string: user.rriot.r.m), let host = parts.host else {
            throw ServiceFailure("Roborock gave a server address this app cannot use.")
        }
        let tls = ["ssl", "tls", "mqtts"].contains(parts.scheme ?? "ssl")
        let credentials = RoborockProtocol.mqttCredentials(u: user.rriot.u, s: user.rriot.s, k: user.rriot.k)
        let client = RoborockMQTT(host: host, port: UInt16(parts.port ?? (tls ? 8883 : 1883)), tls: tls,
                                  clientId: RoborockProtocol.hex(RoborockProtocol.randomBytes(8)),
                                  username: credentials.username, password: credentials.password)
        client.onMessage = { [weak self] topic, data in self?.received(topic: topic, data: data) }
        client.onClose = { [weak self, weak client] in
            guard let self, self.mqtt === client else { return }
            self.brokerLost()
        }
        try await client.connect()
        // Signed out (or another session adopted) while connecting: this one is no longer wanted.
        guard config.user == user, !Task.isCancelled else {
            client.close()
            throw RoborockMQTT.Closed()
        }
        mqtt = client
        subscribed = []
        watchIdle()
        return client
    }

    /// Drops the connection after two minutes without a request: the app polls every few
    /// seconds while it is on screen, so a quiet connection means nobody is looking.
    private func watchIdle() {
        idleWatch?.cancel()
        idleWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if Date().timeIntervalSince(self.lastUsed) > Self.idleTimeout, self.replies.isEmpty {
                    self.dropBroker()
                    return
                }
            }
        }
    }

    private func brokerLost() {
        mqtt = nil
        subscribed = []
        idleWatch?.cancel()
        failReplies(RoborockMQTT.Closed())
        // Connecting again right away is what gets a client banned: wait a little.
        retryAt = max(retryAt, Date().addingTimeInterval(retryDelay))
        retryDelay = min(retryDelay * 1.5, 600)
    }

    private func dropBroker() {
        opening?.cancel()
        mqtt?.close()
        mqtt = nil
        subscribed = []
        idleWatch?.cancel()
        idleWatch = nil
        failReplies(RoborockMQTT.Closed())
    }

    private func failReplies(_ error: Error) {
        let waiting = replies
        replies = [:]
        for (_, continuation) in waiting { continuation.resume(throwing: error) }
    }
}
