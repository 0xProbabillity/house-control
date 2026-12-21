import Foundation

/// An Airthings account, through the consumer API: radon, temperature, humidity and CO2
/// monitors become sensors. Readings are polled and cached; the monitors only report, so
/// nothing can be sent to them.
@MainActor
public final class AirthingsService: DeviceService {
    public let id = "airthings"
    public let title = "Airthings"
    public var onChange: (() -> Void)?

    struct Config: Codable {
        var clientId: String
        var clientSecret: String
        var accountId: String
    }

    /// One HTTP round trip, so the tests can answer without a network.
    public typealias Fetch = (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let vault: SecretStore
    private var config: Config?
    /// Replaced by the tests of the hub, which makes its own service.
    var fetch: Fetch
    private let now: () -> Date

    /// The access token lives in memory only, with the moment it stops being usable.
    private var authToken: String?
    private var tokenExpiry: Date?

    /// The last `/sensors` results, for `read` and `monitors` alike, and when they were last
    /// asked for. Nil until Airthings has answered once.
    private var results: [[String: Any]]?
    private var lastAttempt: Date?
    /// The fetch in flight; whoever else needs the readings waits for it.
    private var refreshing: Task<Void, Error>?
    /// Name and room per serial number, from the device list, and the readings (by their
    /// `lastAttempt`) it was last fetched for.
    private var labels: [String: Label] = [:]
    private var labelsAttempt: Date?
    private var labelling: Task<Void, Never>?
    /// Goes up when the connection changes, so an answer to an older one is dropped.
    private var generation = 0
    /// Until when Airthings asked us to back off after a 429.
    private var blockedUntil = Date.distantPast

    public init(vault: SecretStore, fetch: Fetch? = nil, now: @escaping () -> Date = Date.init) {
        self.vault = vault
        self.now = now
        if let fetch {
            self.fetch = fetch
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 15
            let session = URLSession(configuration: configuration)
            self.fetch = { request in
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw ServiceFailure("Airthings did not answer") }
                return (data, http)
            }
        }
        config = vault.read().flatMap { try? JSONDecoder().decode(Config.self, from: $0) }
    }

    public var isConnected: Bool { config != nil }

    public var info: [String: Any] {
        guard config != nil else { return ["connected": false] }
        return ["connected": true, "name": "Airthings"]
    }

    // MARK: - Connecting

    /// Checks the client credentials against the token endpoint and the first account,
    /// then keeps them in the vault.
    public func connect(clientId: String, clientSecret: String) async throws {
        let id = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !secret.isEmpty else {
            throw ServiceFailure("Paste the client ID and the client secret of your Airthings application")
        }
        authToken = nil
        tokenExpiry = nil
        let token = try await fetchToken(clientId: id, clientSecret: secret)
        var request = URLRequest(url: URL(string: "https://consumer-api.airthings.com/v1/accounts")!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await fetch(request)
        guard (200..<300).contains(response.statusCode) else { throw ServiceFailure("Airthings did not answer") }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let accounts = json["accounts"] as? [[String: Any]] ?? []
        guard let accountId = accounts.first?["id"] as? String, !accountId.isEmpty else {
            throw ServiceFailure("This Airthings login has no account")
        }
        let candidate = Config(clientId: id, clientSecret: secret, accountId: accountId)
        clearCache()
        config = candidate
        vault.write(try JSONEncoder().encode(candidate))
    }

    public func disconnect() {
        config = nil
        authToken = nil
        tokenExpiry = nil
        clearCache()
        vault.write(nil)
    }

    private func clearCache() {
        generation += 1
        refreshing?.cancel()
        refreshing = nil
        labelling?.cancel()
        labelling = nil
        results = nil
        labels = [:]
        lastAttempt = nil
        labelsAttempt = nil
        blockedUntil = Date.distantPast
    }

    // MARK: - Devices

    public func devices() async throws -> [ServiceDevice] {
        Self.devices(from: try await fetchDevices())
    }

    private func fetchDevices() async throws -> [String: Any] {
        guard let config else { throw ServiceFailure("Airthings is not connected") }
        let url = URL(string: "https://consumer-api.airthings.com/v1/accounts/\(config.accountId)/devices")!
        let (data, response) = try await apiRequest(url)
        guard (200..<300).contains(response.statusCode) else { throw ServiceFailure("Airthings did not answer") }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// Only the monitors that report a temperature are worth showing.
    static func devices(from json: [String: Any]) -> [ServiceDevice] {
        let list = json["devices"] as? [[String: Any]] ?? []
        var out: [ServiceDevice] = []
        for item in list {
            guard let serial = item["serialNumber"] as? String, !serial.isEmpty else { continue }
            let sensors = (item["sensors"] as? [Any] ?? []).compactMap { $0 as? String }
            guard sensors.contains("temp") else { continue }
            let label = label(item, serial: serial)
            let productName = item["productName"] as? String ?? (item["type"] as? String ?? "")
            var device = ServiceDevice(id: serial, name: label.name, kind: .sensor, room: label.room)
            device.detail = "\(productName) · \(serial)"
            out.append(device)
        }
        return out.sorted { $0.name < $1.name }
    }

    struct Label {
        var name: String
        var room: String?
    }

    private static func label(_ item: [String: Any], serial: String) -> Label {
        Label(name: (item["name"] as? String) ?? (item["productName"] as? String) ?? serial, room: item["home"] as? String)
    }

    /// Every monitor by serial number, also those without a temperature.
    static func labels(from json: [String: Any]) -> [String: Label] {
        var out: [String: Label] = [:]
        for item in json["devices"] as? [[String: Any]] ?? [] {
            guard let serial = item["serialNumber"] as? String, !serial.isEmpty else { continue }
            out[serial] = label(item, serial: serial)
        }
        return out
    }

    // MARK: - Readings

    public func read(_ ids: Set<String>) async throws -> [String: DeviceReading] {
        guard !ids.isEmpty else { return [:] }
        try await refresh()
        return Self.readings(from: ["results": results ?? []], now: now()).filter { ids.contains($0.key) }
    }

    /// Every monitor with all of its readings, for the panel, the island and the widgets.
    /// Throws while Airthings has not answered yet, so "no monitors" is never a guess.
    public func monitors() async throws -> [AirMonitor] {
        try await refresh()
        await refreshLabels()
        guard let results else { throw ServiceFailure("Airthings did not answer") }
        return Self.monitors(from: ["results": results], labels: labels, now: now())
    }

    /// Asks Airthings again when the readings are five minutes old. Throws only when there
    /// are no older readings to fall back on.
    private func refresh() async throws {
        if let refreshing { return try await refreshing.value }
        let now = now()
        let due = lastAttempt == nil || now.timeIntervalSince(lastAttempt!) >= 300
        guard due, now >= blockedUntil else { return }
        lastAttempt = now
        let generation = generation
        let task = Task { @MainActor in
            defer { if generation == self.generation { refreshing = nil } }
            do {
                let fresh = try await fetchResults()
                if generation == self.generation { results = fresh }
            } catch let error as RateLimited {
                if generation == self.generation { blockedUntil = now.addingTimeInterval(error.retryAfter) }
            } catch {
                if results?.isEmpty ?? true { throw error }
            }
        }
        refreshing = task
        try await task.value
    }

    /// Fetches the device list when a monitor is missing from it, at most once per refresh
    /// of the readings. Without it a monitor goes by its serial number.
    private func refreshLabels() async {
        if let labelling { return await labelling.value }
        let serials = (results ?? []).compactMap { $0["serialNumber"] as? String }
        guard serials.contains(where: { labels[$0] == nil }), labelsAttempt != lastAttempt, now() >= blockedUntil else { return }
        labelsAttempt = lastAttempt
        let generation = generation
        let task = Task { @MainActor in
            let json = try? await fetchDevices()
            guard generation == self.generation else { return }
            if let json { labels = Self.labels(from: json) }
            labelling = nil
        }
        labelling = task
        await task.value
    }

    /// Keyed by serial number. A reading older than two hours counts as offline.
    static func readings(from json: [String: Any], now: Date) -> [String: DeviceReading] {
        let results = json["results"] as? [[String: Any]] ?? []
        var out: [String: DeviceReading] = [:]
        for item in results {
            guard let serial = item["serialNumber"] as? String, !serial.isEmpty else { continue }
            var temperature: Double?
            for case let sensor as [String: Any] in (item["sensors"] as? [Any] ?? []) {
                guard (sensor["sensorType"] as? String) == "temp" else { continue }
                guard let value = (sensor["value"] as? NSNumber)?.doubleValue else { continue }
                temperature = (sensor["unit"] as? String) == "f" ? (value - 32) * 5 / 9 : value
            }
            let online = isOnline(recorded(item), now: now)
            out[serial] = DeviceReading(temperature: online ? temperature : nil, online: online)
        }
        return out
    }

    /// Every monitor with a sensor the app knows, by name.
    static func monitors(from json: [String: Any], labels: [String: Label], now: Date) -> [AirMonitor] {
        var out: [String: AirMonitor] = [:]
        for item in json["results"] as? [[String: Any]] ?? [] {
            guard let serial = item["serialNumber"] as? String, !serial.isEmpty else { continue }
            var sensors: [String: AirSensor] = [:]
            for case let sensor as [String: Any] in (item["sensors"] as? [Any] ?? []) {
                guard let type = sensor["sensorType"] as? String, var value = (sensor["value"] as? NSNumber)?.doubleValue else { continue }
                let unit = (sensor["unit"] as? String)?.lowercased() ?? ""
                if type == "temp", unit == "f" { value = (value - 32) * 5 / 9 }
                if type == "radonShortTermAvg", unit.hasPrefix("pci") { value *= 37 }
                guard let known = AirSensor(id: type == "radonShortTermAvg" ? "radon" : type, value: value) else { continue }
                sensors[known.id] = known
            }
            guard !sensors.isEmpty else { continue }
            let recorded = recorded(item)
            out[serial] = AirMonitor(id: serial, name: labels[serial]?.name ?? serial, room: labels[serial]?.room,
                                     online: isOnline(recorded, now: now), recorded: recorded?.timeIntervalSince1970,
                                     battery: (item["batteryPercentage"] as? NSNumber)?.doubleValue,
                                     sensors: Array(sensors.values))
        }
        return out.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    private static func recorded(_ item: [String: Any]) -> Date? {
        (item["recordedAt"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
    }

    private static func isOnline(_ recorded: Date?, now: Date) -> Bool {
        recorded.map { now.timeIntervalSince($0) <= 7200 } ?? true
    }

    public func send(kind: DeviceKind, id: String, patch: [String: Any], state: [String: Any]) async throws {
        throw ServiceFailure("Airthings monitors only report readings")
    }

    // MARK: - Plumbing

    /// All sensor pages, at most five, merged into one list.
    private func fetchResults() async throws -> [[String: Any]] {
        guard let config else { throw ServiceFailure("Airthings is not connected") }
        var out: [[String: Any]] = []
        var page = 1
        var totalPages = 1
        var hasNext = false
        while true {
            let base = "https://consumer-api.airthings.com/v1/accounts/\(config.accountId)/sensors"
            var components = URLComponents(string: base)!
            components.queryItems = [URLQueryItem(name: "unit", value: "metric")]
            if page > 1 { components.queryItems?.append(URLQueryItem(name: "pageNumber", value: String(page))) }
            let (data, response) = try await apiRequest(components.url!)
            if response.statusCode == 429 {
                let header = response.value(forHTTPHeaderField: "X-RateLimit-Retry-After")
                throw RateLimited(retryAfter: header.flatMap(Double.init) ?? 900)
            }
            guard (200..<300).contains(response.statusCode) else { throw ServiceFailure("Airthings did not answer") }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            out += json["results"] as? [[String: Any]] ?? []
            hasNext = (json["hasNext"] as? Bool) ?? false
            totalPages = max(totalPages, (json["totalPages"] as? NSNumber)?.intValue ?? 1)
            guard hasNext, page < totalPages, page < 5 else { break }
            page += 1
        }
        return out
    }

    /// A consumer API GET with the access token; a 401 costs one fresh token and one retry.
    private func apiRequest(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        let token = try await accessToken()
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await fetch(request)
        guard response.statusCode == 401 else { return (data, response) }
        authToken = nil
        tokenExpiry = nil
        let fresh = try await accessToken()
        request.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
        return try await fetch(request)
    }

    /// The cached token while it stays usable; a new one when it is missing or expires
    /// within 60 s.
    private func accessToken() async throws -> String {
        if let token = authToken, let expiry = tokenExpiry, now() < expiry.addingTimeInterval(-60) {
            return token
        }
        guard let config else { throw ServiceFailure("Airthings is not connected") }
        return try await fetchToken(clientId: config.clientId, clientSecret: config.clientSecret)
    }

    private func fetchToken(clientId: String, clientSecret: String) async throws -> String {
        let body: [String: Any] = [
            "grant_type": "client_credentials",
            "client_id": clientId,
            "client_secret": clientSecret,
            "scope": ["read:device:current_values"]
        ]
        var request = URLRequest(url: URL(string: "https://accounts-api.airthings.com/v1/token")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let generation = generation
        let (data, response) = try await fetch(request)
        guard (200..<300).contains(response.statusCode) else {
            throw ServiceFailure("Airthings did not accept this client ID and secret")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let token = json["access_token"] as? String ?? ""
        let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 10_800
        guard generation == self.generation else { return token } // for a connection that is gone
        authToken = token
        tokenExpiry = now().addingTimeInterval(expiresIn)
        return token
    }

    private struct RateLimited: Error {
        let retryAfter: TimeInterval
    }
}
