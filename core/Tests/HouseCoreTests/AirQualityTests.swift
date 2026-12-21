import XCTest
@testable import HouseCore

final class AirQualityTests: XCTestCase {
    func testLevelsAtTheirBoundaries() {
        let expected: [(String, [(Double, AirLevel)])] = [
            ("co2", [(799.9, .good), (800, .fair), (999.9, .fair), (1000, .poor)]),
            ("voc", [(249.9, .good), (250, .fair), (1999.9, .fair), (2000, .poor)]),
            ("radon", [(99.9, .good), (100, .fair), (149.9, .fair), (150, .poor)]),
            ("pm25", [(9.9, .good), (10, .fair), (24.9, .fair), (25, .poor)]),
            ("pm1", [(9.9, .good), (10, .fair), (24.9, .fair), (25, .poor)]),
            ("humidity", [(24.9, .poor), (25, .fair), (29.9, .fair), (30, .good), (59.9, .good), (60, .fair), (69.9, .fair), (70, .poor)]),
            ("temp", [(17.9, .fair), (18, .good), (25, .good), (25.1, .fair)]),
            ("pressure", [(900, .none), (1100, .none)])
        ]
        XCTAssertEqual(Set(expected.map(\.0)), Set(AirSensor.order))
        for (id, cases) in expected {
            for (value, level) in cases { XCTAssertEqual(AirSensor.level(id, value), level, "\(id) \(value)") }
        }
        XCTAssertNil(AirSensor(id: "light", value: 1))
    }

    private func monitor(co2: Double, online: Bool = true) -> AirMonitor {
        AirMonitor(id: "m", name: "Office", online: online, sensors: [AirSensor(id: "co2", value: co2)!, AirSensor(id: "temp", value: 21)!])
    }

    func testAlertsAnnounceOnceUntilRecovered() {
        var alerts = AirAlerts()
        XCTAssertTrue(alerts.update([monitor(co2: 900)]).isEmpty)
        let first = alerts.update([monitor(co2: 1200)])
        XCTAssertEqual(first.map(\.monitor.id), ["m"])
        XCTAssertEqual(first.map(\.sensor.id), ["co2"])
        XCTAssertTrue(alerts.update([monitor(co2: 1300)]).isEmpty)
        var restored = AirAlerts(active: alerts.active) // after a relaunch
        XCTAssertTrue(restored.update([monitor(co2: 1300)]).isEmpty)
        XCTAssertTrue(alerts.update([monitor(co2: 700)]).isEmpty)
        XCTAssertEqual(alerts.update([monitor(co2: 1200)]).count, 1)
    }

    func testAlertsIgnoreOfflineMonitors() {
        var alerts = AirAlerts()
        XCTAssertTrue(alerts.update([monitor(co2: 1200, online: false)]).isEmpty)
        XCTAssertEqual(alerts.update([monitor(co2: 1200)]).count, 1)
        // Going offline is no recovery.
        XCTAssertTrue(alerts.update([monitor(co2: 1200, online: false)]).isEmpty)
        XCTAssertTrue(alerts.update([monitor(co2: 1200)]).isEmpty)
    }

    func testSnapshotWithAndWithoutAir() throws {
        let old = #"{"version":1,"name":"Home","plan":"home","updated":1,"rooms":[],"lights":[],"acs":[],"scenes":[]}"#
        var snapshot = try JSONDecoder().decode(HomeSnapshot.self, from: Data(old.utf8))
        XCTAssertNil(snapshot.air)
        snapshot.air = [AirMonitor(id: "m", name: "Office", room: "Flat", recorded: 1_800_000_000, battery: 87,
                                   sensors: [AirSensor(id: "co2", value: 1200)!]), monitor(co2: 900, online: false)]
        let decoded = try JSONDecoder().decode(HomeSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(decoded, snapshot)
        // What the panel hands back is the dictionary the hub sent it.
        let air = try JSONSerialization.data(withJSONObject: snapshot.air!.map(\.dictionary))
        XCTAssertEqual(try JSONDecoder().decode([AirMonitor].self, from: air), snapshot.air)
    }
}
