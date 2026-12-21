import XCTest
@testable import HouseCore

/// One canned answer the fake fetch can return for a request.
private struct FakeReply {
    var status: Int
    var headers: [String: String] = [:]
    var body: Data = Data()
}

/// Answers requests by URL substring, longest key first, recording every URL it sees.
private final class FakeAirthings {
    var requests: [String] = []
    var routes: [String: [FakeReply]] = [:]

    func handle(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw ServiceFailure("No URL") }
        let absolute = url.absoluteString
        requests.append(absolute)
        let key = routes.keys.sorted { $0.count > $1.count }.first { absolute.contains($0) }
        guard let key else { throw ServiceFailure("No route for \(absolute)") }
        guard var queue = routes[key], !queue.isEmpty else { throw ServiceFailure("No queued reply for \(key)") }
        let reply = queue.removeFirst()
        routes[key] = queue
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        return (reply.body, response)
    }

    func count(_ substring: String) -> Int {
        requests.filter { $0.contains(substring) }.count
    }
}

private func jsonData(_ object: [String: Any]) -> Data {
    (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
}

/// One sensor page with a single temperature monitor, shaped like the consumer API reply.
private func sensorPage() -> Data {
    let sensor: [String: Any] = ["sensorType": "temp", "value": 21.4, "unit": "c"]
    let result: [String: Any] = ["serialNumber": "s1", "sensors": [sensor]]
    return jsonData(["results": [result], "hasNext": false, "totalPages": 1])
}

/// A vault that already holds a config, so the service starts out connected.
private func seededStore() throws -> MemorySecretStore {
    let store = MemorySecretStore()
    let config = AirthingsService.Config(clientId: "test-client", clientSecret: "test-secret", accountId: "acc-1")
    store.write(try JSONEncoder().encode(config))
    return store
}

@MainActor
final class AirthingsTests: XCTestCase {
    func testDevicesFiltersFallbackAndDetail() throws {
        let withTemp: [String: Any] = [
            "serialNumber": "1", "name": "Living room", "type": "WAVE_PLUS",
            "productName": "Wave Plus", "home": "Flat", "sensors": ["temp", "humidity", "co2"]
        ]
        let noTemp: [String: Any] = [
            "serialNumber": "2", "name": "Office", "type": "WAVE",
            "productName": "Wave", "home": "Flat", "sensors": ["radonShortTermAvg"]
        ]
        let productNameFallback: [String: Any] = [
            "serialNumber": "3", "name": NSNull(), "type": "WAVE_ME",
            "productName": "Wave Me", "home": NSNull(), "sensors": ["temp"]
        ]
        let serialFallback: [String: Any] = [
            "serialNumber": "4", "name": NSNull(), "type": "WAVE_ME",
            "productName": NSNull(), "home": NSNull(), "sensors": ["temp"]
        ]
        let json: [String: Any] = ["devices": [withTemp, noTemp, productNameFallback, serialFallback]]
        let devices = AirthingsService.devices(from: json)
        XCTAssertEqual(devices.count, 3)
        XCTAssertNil(devices.first { $0.id == "2" })
        XCTAssertEqual(devices.map(\.name), ["4", "Living room", "Wave Me"])
        let living = try XCTUnwrap(devices.first { $0.id == "1" })
        XCTAssertEqual(living.kind, .sensor)
        XCTAssertEqual(living.room, "Flat")
        XCTAssertEqual(living.detail, "Wave Plus · 1")
        let waveMe = try XCTUnwrap(devices.first { $0.id == "3" })
        XCTAssertEqual(waveMe.name, "Wave Me")
        XCTAssertNil(waveMe.room)
        let fallback = try XCTUnwrap(devices.first { $0.id == "4" })
        XCTAssertEqual(fallback.name, "4")
        XCTAssertEqual(fallback.detail, "WAVE_ME · 4")
    }

    func testReadingsConversionAndFreshness() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let iso = ISO8601DateFormatter()
        let fresh = iso.string(from: now.addingTimeInterval(-60))
        let outdated = iso.string(from: now.addingTimeInterval(-10_800))
        func result(_ serial: String, _ sensors: [Any], _ recordedAt: Any) -> [String: Any] {
            ["serialNumber": serial, "sensors": sensors, "recordedAt": recordedAt]
        }
        let json: [String: Any] = ["results": [
            result("a", [["sensorType": "temp", "value": 21.4, "unit": "c"]], fresh),
            result("b", [["sensorType": "temp", "value": 70.0, "unit": "f"]], fresh),
            result("c", [["sensorType": "temp", "value": 20.0, "unit": "c"]], outdated),
            result("d", [["sensorType": "temp", "value": 19.0, "unit": "c"]], NSNull()),
            result("e", [NSNull(), ["sensorType": "temp", "value": 18.0, "unit": "c"]], fresh)
        ]]
        let readings = AirthingsService.readings(from: json, now: now)
        XCTAssertEqual(readings.count, 5)
        let celsius = try XCTUnwrap(readings["a"])
        XCTAssertEqual(try XCTUnwrap(celsius.temperature), 21.4, accuracy: 0.0001)
        XCTAssertTrue(celsius.online)
        let fahrenheit = try XCTUnwrap(readings["b"])
        XCTAssertEqual(try XCTUnwrap(fahrenheit.temperature), 21.111, accuracy: 0.001)
        let stale = try XCTUnwrap(readings["c"])
        XCTAssertFalse(stale.online)
        XCTAssertNil(stale.temperature)
        let noTimestamp = try XCTUnwrap(readings["d"])
        XCTAssertTrue(noTimestamp.online)
        XCTAssertEqual(try XCTUnwrap(noTimestamp.temperature), 19.0, accuracy: 0.0001)
        let nullSensor = try XCTUnwrap(readings["e"])
        XCTAssertEqual(try XCTUnwrap(nullSensor.temperature), 18.0, accuracy: 0.0001)
        XCTAssertTrue(nullSensor.online)
    }

    func testConnectRejectsEmptySecretWithoutRequests() async throws {
        let fake = FakeAirthings()
        let store = MemorySecretStore()
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let service = AirthingsService(vault: store, fetch: { try await fake.handle($0) }, now: { clock })
        do {
            try await service.connect(clientId: "test-client", clientSecret: "")
            XCTFail("connect should throw for an empty secret")
        } catch let error as ServiceFailure {
            XCTAssertEqual(error.message, "Paste the client ID and the client secret of your Airthings application")
        }
        XCTAssertTrue(fake.requests.isEmpty)
    }

    func testConnectStoresConfigAndHidesTheSecret() async throws {
        let fake = FakeAirthings()
        fake.routes["/v1/token"] = [FakeReply(status: 200, body: jsonData(["access_token": "tok", "expires_in": 10800]))]
        fake.routes["/v1/accounts"] = [FakeReply(status: 200, body: jsonData(["accounts": [["id": "acc-1"]]]))]
        let store = MemorySecretStore()
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let service = AirthingsService(vault: store, fetch: { try await fake.handle($0) }, now: { clock })
        try await service.connect(clientId: "test-client", clientSecret: "test-secret")
        XCTAssertNotNil(store.read())
        XCTAssertTrue(service.isConnected)
        XCTAssertFalse(String(describing: service.info).contains("test-secret"))
    }

    func testReadCachesForFiveMinutes() async throws {
        let fake = FakeAirthings()
        fake.routes["/v1/token"] = [FakeReply(status: 200, body: jsonData(["access_token": "tok", "expires_in": 10800]))]
        fake.routes["/v1/accounts/acc-1/sensors"] = [
            FakeReply(status: 200, body: sensorPage()),
            FakeReply(status: 200, body: sensorPage())
        ]
        let store = try seededStore()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let service = AirthingsService(vault: store, fetch: { try await fake.handle($0) }, now: { clock })
        let ids: Set<String> = ["s1"]
        _ = try await service.read(ids)
        _ = try await service.read(ids)
        XCTAssertEqual(fake.count("/sensors"), 1)
        clock = clock.addingTimeInterval(301)
        _ = try await service.read(ids)
        XCTAssertEqual(fake.count("/sensors"), 2)
    }

    func testRateLimitBacksOffWithoutThrowing() async throws {
        let fake = FakeAirthings()
        fake.routes["/v1/token"] = [FakeReply(status: 200, body: jsonData(["access_token": "tok", "expires_in": 10800]))]
        fake.routes["/v1/accounts/acc-1/sensors"] = [
            FakeReply(status: 200, body: sensorPage()),
            FakeReply(status: 429, headers: ["X-RateLimit-Retry-After": "1200"]),
            FakeReply(status: 200, body: sensorPage())
        ]
        let store = try seededStore()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let service = AirthingsService(vault: store, fetch: { try await fake.handle($0) }, now: { clock })
        let ids: Set<String> = ["s1"]
        _ = try await service.read(ids)
        clock = clock.addingTimeInterval(301)
        let after429 = try await service.read(ids)
        XCTAssertEqual(fake.count("/sensors"), 2)
        let kept = try XCTUnwrap(after429["s1"])
        XCTAssertEqual(try XCTUnwrap(kept.temperature), 21.4, accuracy: 0.001)
        clock = clock.addingTimeInterval(301)
        _ = try await service.read(ids)
        XCTAssertEqual(fake.count("/sensors"), 2)
        clock = clock.addingTimeInterval(900)
        _ = try await service.read(ids)
        XCTAssertEqual(fake.count("/sensors"), 3)
    }

    func testUnauthorizedRefreshesTheTokenOnce() async throws {
        let fake = FakeAirthings()
        fake.routes["/v1/token"] = [
            FakeReply(status: 200, body: jsonData(["access_token": "tok1", "expires_in": 10800])),
            FakeReply(status: 200, body: jsonData(["access_token": "tok2", "expires_in": 10800]))
        ]
        fake.routes["/v1/accounts/acc-1/sensors"] = [FakeReply(status: 401), FakeReply(status: 200, body: sensorPage())]
        let store = try seededStore()
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let service = AirthingsService(vault: store, fetch: { try await fake.handle($0) }, now: { clock })
        let readings = try await service.read(["s1"])
        XCTAssertEqual(fake.count("/v1/token"), 2)
        XCTAssertEqual(fake.count("/sensors"), 2)
        let reading = try XCTUnwrap(readings["s1"])
        XCTAssertEqual(try XCTUnwrap(reading.temperature), 21.4, accuracy: 0.001)
    }

    func testDisconnectClearsTheVault() async throws {
        let fake = FakeAirthings()
        let store = try seededStore()
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        let service = AirthingsService(vault: store, fetch: { try await fake.handle($0) }, now: { clock })
        XCTAssertTrue(service.isConnected)
        service.disconnect()
        XCTAssertNil(store.read())
        XCTAssertFalse(service.isConnected)
    }

    // MARK: - Monitors

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func stamp(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

    private func sensor(_ type: String, _ value: Double, _ unit: String) -> [String: Any] {
        ["sensorType": type, "value": value, "unit": unit]
    }

    /// One page of `/sensors` with a View Plus called "v1".
    private func viewPlus(recordedAt: Date, co2: Double = 766) -> Data {
        let sensors = [
            sensor("radonShortTermAvg", 120, "bq"), sensor("humidity", 45.4, "pct"), sensor("temp", 18.62, "c"),
            sensor("co2", co2, "ppm"), sensor("voc", 2100, "ppb"), sensor("pressure", 1012.6, "mbar"),
            sensor("pm25", 3, "mgpc"), sensor("pm1", 11, "mgpc"), sensor("light", 40, "pct")
        ]
        let result: [String: Any] = ["serialNumber": "v1", "recordedAt": stamp(recordedAt), "batteryPercentage": 87, "sensors": sensors]
        return jsonData(["results": [result], "hasNext": false, "totalPages": 1])
    }

    private func deviceList(_ serials: [String] = ["v1"]) -> Data {
        jsonData(["devices": serials.map { ["serialNumber": $0, "name": "View \($0)", "home": "Flat", "sensors": ["co2"]] }])
    }

    private func fakeAccount(sensors: [FakeReply], devices: [FakeReply]) -> FakeAirthings {
        let fake = FakeAirthings()
        fake.routes["/v1/token"] = (0..<3).map { _ in FakeReply(status: 200, body: jsonData(["access_token": "tok", "expires_in": 10800])) }
        fake.routes["/v1/accounts/acc-1/sensors"] = sensors
        fake.routes["/v1/accounts/acc-1/devices"] = devices
        return fake
    }

    func testMonitorsMapEverySensor() async throws {
        let recorded = start.addingTimeInterval(-60)
        let fake = fakeAccount(sensors: [FakeReply(status: 200, body: viewPlus(recordedAt: recorded))],
                               devices: [FakeReply(status: 200, body: deviceList())])
        let service = AirthingsService(vault: try seededStore(), fetch: { try await fake.handle($0) }, now: { self.start })
        let monitors = try await service.monitors()
        XCTAssertEqual(monitors.count, 1)
        let monitor = try XCTUnwrap(monitors.first)
        XCTAssertEqual(monitor.id, "v1")
        XCTAssertEqual(monitor.name, "View v1")
        XCTAssertEqual(monitor.room, "Flat")
        XCTAssertTrue(monitor.online)
        XCTAssertEqual(monitor.recorded, recorded.timeIntervalSince1970)
        XCTAssertEqual(monitor.battery, 87)
        XCTAssertEqual(monitor.level, .poor)
        XCTAssertEqual(monitor.sensors.map(\.id), ["co2", "temp", "humidity", "voc", "radon", "pm25", "pm1", "pressure"])
        XCTAssertEqual(monitor.sensors.map(\.text), ["766", "18.6", "45", "2100", "120", "3", "11", "1013"])
        XCTAssertEqual(monitor.sensors.map(\.unit), ["ppm", "°C", "%", "ppb", "Bq/m³", "µg/m³", "µg/m³", "hPa"])
        XCTAssertEqual(monitor.sensors.map(\.level), [.good, .good, .good, .poor, .fair, .good, .fair, .none])
    }

    func testMonitorsConvertUnitsAndSkipTheUnknown() throws {
        let json: [String: Any] = ["results": [
            ["serialNumber": "b", "sensors": [sensor("temp", 68, "f"), sensor("radonShortTermAvg", 2, "pci")]],
            ["serialNumber": "c", "sensors": [sensor("light", 10, "pct")]],
            ["serialNumber": "d", "sensors": [[String: Any]]()],
            ["serialNumber": "a", "sensors": [sensor("co2", 500, "ppm")]]
        ]]
        let monitors = AirthingsService.monitors(from: json, labels: [:], now: start)
        XCTAssertEqual(monitors.map(\.id), ["a", "b"])
        XCTAssertEqual(monitors.map(\.name), ["a", "b"]) // not in the device list: the serial number
        XCTAssertEqual(try XCTUnwrap(monitors[1].sensor("temp")).value, 20, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(monitors[1].sensor("radon")).value, 74, accuracy: 0.001)
    }

    func testStaleMonitorIsOffline() throws {
        for (age, online) in [(7200.0, true), (7201.0, false)] {
            let page = viewPlus(recordedAt: start.addingTimeInterval(-age), co2: 1500)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: page) as? [String: Any])
            let monitor = try XCTUnwrap(AirthingsService.monitors(from: json, labels: [:], now: start).first)
            XCTAssertEqual(monitor.online, online)
            XCTAssertEqual(monitor.level, online ? .poor : .none)
            XCTAssertEqual(monitor.sensor("co2")?.text, "1500")
        }
    }

    func testReadAndMonitorsShareOneFetch() async throws {
        let page = FakeReply(status: 200, body: viewPlus(recordedAt: start))
        let fake = fakeAccount(sensors: [page, page], devices: [FakeReply(status: 200, body: deviceList())])
        var clock = start
        let service = AirthingsService(vault: try seededStore(), fetch: { try await fake.handle($0) }, now: { clock })
        let readings = try await service.read(["v1"])
        XCTAssertEqual(readings["v1"]?.temperature, 18.62)
        XCTAssertEqual(fake.count("/devices"), 0) // a room temperature needs no names
        _ = try await service.monitors()
        _ = try await service.monitors()
        XCTAssertEqual(fake.count("/sensors"), 1)
        clock = start.addingTimeInterval(301)
        _ = try await service.monitors()
        _ = try await service.read(["v1"])
        XCTAssertEqual(fake.count("/sensors"), 2)
        XCTAssertEqual(fake.count("/devices"), 1)
    }

    func testConcurrentCallersShareTheFetchInFlight() async throws {
        let fake = fakeAccount(sensors: [FakeReply(status: 200, body: viewPlus(recordedAt: start))],
                               devices: [FakeReply(status: 200, body: deviceList())])
        let service = AirthingsService(vault: try seededStore(), fetch: {
            try await Task.sleep(nanoseconds: 20_000_000)
            return try await fake.handle($0)
        }, now: { self.start })
        async let first = service.monitors()
        async let second = service.monitors()
        async let third = service.read(["v1"])
        let (a, b, c) = try await (first, second, third)
        XCTAssertEqual(a.first?.name, "View v1")
        XCTAssertEqual(a, b)
        XCTAssertEqual(c["v1"]?.temperature, 18.62)
        XCTAssertEqual(fake.count("/sensors"), 1)
        XCTAssertEqual(fake.count("/devices"), 1)
        XCTAssertEqual(fake.count("/v1/token"), 1)
    }

    func testDeviceListIsFetchedAgainForANewSerialOnly() async throws {
        func page(_ serials: [String]) -> FakeReply {
            FakeReply(status: 200, body: jsonData(["results": serials.map { ["serialNumber": $0, "sensors": [sensor("co2", 500, "ppm")]] }]))
        }
        let fake = fakeAccount(sensors: [page(["v1"]), page(["v1", "v2"]), page(["v1", "v2"])],
                               devices: [FakeReply(status: 200, body: deviceList()), FakeReply(status: 500),
                                         FakeReply(status: 200, body: deviceList(["v1", "v2"]))])
        var clock = start
        let service = AirthingsService(vault: try seededStore(), fetch: { try await fake.handle($0) }, now: { clock })
        _ = try await service.monitors()
        XCTAssertEqual(fake.count("/devices"), 1)
        clock = clock.addingTimeInterval(301)
        _ = try await service.monitors()
        let unnamed = try await service.monitors()
        XCTAssertEqual(unnamed.map(\.name), ["View v1", "v2"])
        XCTAssertEqual(fake.count("/devices"), 2) // failed, and not tried again before the next readings
        clock = clock.addingTimeInterval(301)
        let named = try await service.monitors()
        XCTAssertEqual(named.map(\.name), ["View v1", "View v2"])
        XCTAssertEqual(fake.count("/devices"), 3)
    }

    func testFailedRefreshKeepsTheMonitorsAndJudgesThemAgain() async throws {
        let fake = fakeAccount(sensors: [FakeReply(status: 200, body: viewPlus(recordedAt: start)), FakeReply(status: 500), FakeReply(status: 500)],
                               devices: [FakeReply(status: 200, body: deviceList())])
        var clock = start
        let service = AirthingsService(vault: try seededStore(), fetch: { try await fake.handle($0) }, now: { clock })
        _ = try await service.monitors()
        clock = start.addingTimeInterval(301)
        let kept = try await service.monitors()
        XCTAssertEqual(kept.first?.online, true)
        XCTAssertEqual(kept.first?.level, .poor)
        clock = start.addingTimeInterval(7300)
        let old = try await service.monitors()
        XCTAssertEqual(fake.count("/sensors"), 3)
        XCTAssertEqual(old.first?.online, false)
        XCTAssertEqual(old.first?.level, AirLevel.none)
        XCTAssertEqual(old.first?.sensor("co2")?.text, "766")
        let readings = try await service.read(["v1"])
        XCTAssertEqual(readings["v1"]?.online, false)
    }

    func testMonitorsThrowUntilAirthingsHasAnswered() async throws {
        let fake = fakeAccount(sensors: [FakeReply(status: 429)], devices: [])
        let service = AirthingsService(vault: try seededStore(), fetch: { try await fake.handle($0) }, now: { self.start })
        for _ in 0..<2 {
            do {
                _ = try await service.monitors()
                XCTFail("monitors should throw without any readings")
            } catch {}
        }
        XCTAssertEqual(fake.count("/sensors"), 1)
    }

    func testDisconnectAndConnectClearTheReadings() async throws {
        let page = FakeReply(status: 200, body: viewPlus(recordedAt: start))
        let list = FakeReply(status: 200, body: deviceList())
        let fake = fakeAccount(sensors: [page, page, page], devices: [list, list, list])
        let account = FakeReply(status: 200, body: jsonData(["accounts": [["id": "acc-1"]]]))
        fake.routes["/v1/accounts"] = [account, account]
        let service = AirthingsService(vault: try seededStore(), fetch: { try await fake.handle($0) }, now: { self.start })
        _ = try await service.monitors()
        service.disconnect()
        do {
            _ = try await service.monitors()
            XCTFail("monitors should throw when disconnected")
        } catch {}
        XCTAssertEqual(fake.count("/sensors"), 1)
        for fetches in [2, 3] { // connecting after a disconnect, then over a live connection
            try await service.connect(clientId: "test-client", clientSecret: "test-secret")
            _ = try await service.monitors()
            XCTAssertEqual(fake.count("/sensors"), fetches)
            XCTAssertEqual(fake.count("/devices"), fetches)
        }
    }

    func testAnswerToAClosedConnectionIsDropped() async throws {
        let fake = fakeAccount(sensors: [FakeReply(status: 200, body: viewPlus(recordedAt: start))], devices: [])
        let asked = expectation(description: "asked")
        var release: CheckedContinuation<Void, Never>?
        let service = AirthingsService(vault: try seededStore(), fetch: { @MainActor request in
            if request.url?.path.hasSuffix("/sensors") == true {
                await withCheckedContinuation { release = $0; asked.fulfill() }
            }
            return try await fake.handle(request)
        }, now: { self.start })
        let pending = Task { try await service.monitors() }
        await fulfillment(of: [asked], timeout: 2)
        service.disconnect()
        release?.resume()
        let result = await pending.result
        XCTAssertThrowsError(try result.get())
    }

    // MARK: - Hub

    private func hub(secret: SecretStore, airthings: Bool = true) -> DeviceHub {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return DeviceHub(directory: dir, secret: { $0 == "airthings" ? secret : MemorySecretStore() }, airthings: airthings)
    }

    func testHubPollCarriesTheAir() async throws {
        let fake = fakeAccount(sensors: [FakeReply(status: 200, body: viewPlus(recordedAt: Date()))],
                               devices: [FakeReply(status: 200, body: deviceList())])
        let hub = hub(secret: try seededStore())
        hub.airthings?.fetch = { try await fake.handle($0) }
        XCTAssertTrue(hub.canPoll)
        let polled = await hub.poll()
        let update = try XCTUnwrap(polled)
        let air = try XCTUnwrap(update["air"] as? [[String: Any]])
        XCTAssertEqual(air.first?["name"] as? String, "View v1")
        XCTAssertEqual((air.first?["sensors"] as? [[String: Any]])?.count, 8)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(update))
        hub.disconnect(service: "airthings")
        XCTAssertFalse(hub.canPoll)
        let after = await hub.poll()
        XCTAssertNil(after)
    }

    func testHubPollWithoutAir() async throws {
        let unreachable = hub(secret: try seededStore())
        unreachable.airthings?.fetch = { _ in throw ServiceFailure("offline") }
        let failed = await unreachable.poll()
        XCTAssertNil(failed)
        let without = hub(secret: MemorySecretStore(), airthings: false)
        XCTAssertFalse(without.canPoll)
        let nothing = await without.poll()
        XCTAssertNil(nothing)
    }
}
