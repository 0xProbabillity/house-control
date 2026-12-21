import Foundation

/// How a reading compares with the limits Airthings publishes. `none` is for readings
/// without limits (air pressure) and for a monitor that stopped reporting.
public enum AirLevel: String, Codable, Sendable {
    case none, good, fair, poor

    private var rank: Int {
        switch self {
        case .none: return 0
        case .good: return 1
        case .fair: return 2
        case .poor: return 3
        }
    }

    public static func worst(_ levels: [AirLevel]) -> AirLevel { levels.max { $0.rank < $1.rank } ?? .none }
}

/// One value of an air quality monitor, ready to show.
public struct AirSensor: Codable, Equatable, Sendable, Identifiable {
    /// "co2", "temp", "humidity", "voc", "radon", "pm25", "pm1", "pressure".
    public var id: String
    public var name: String
    public var value: Double
    /// The value as it is shown, without its unit ("766", "18.6").
    public var text: String
    public var unit: String
    public var level: AirLevel

    /// The order the readings are shown in, with their names and units.
    private static let known: [(id: String, name: String, unit: String, digits: Int)] = [
        ("co2", "CO₂", "ppm", 0), ("temp", "Temperature", "°C", 1), ("humidity", "Humidity", "%", 0),
        ("voc", "VOC", "ppb", 0), ("radon", "Radon", "Bq/m³", 0), ("pm25", "PM2.5", "µg/m³", 0),
        ("pm1", "PM1", "µg/m³", 0), ("pressure", "Pressure", "hPa", 0)
    ]

    public static let order = known.map(\.id)

    /// Nil for a sensor the app does not know.
    public init?(id: String, value: Double) {
        guard let kind = Self.known.first(where: { $0.id == id }) else { return nil }
        self.id = id
        self.value = value
        name = kind.name
        unit = kind.unit
        text = String(format: "%.\(kind.digits)f", value)
        level = Self.level(id, value)
    }

    /// `text` as the current language writes numbers ("18,6").
    public var formatted: String {
        let digits = text.split(separator: ".").dropFirst().first?.count ?? 0
        return value.formatted(.number.precision(.fractionLength(digits)))
    }

    public static func level(_ id: String, _ value: Double) -> AirLevel {
        func rising(_ fair: Double, _ poor: Double) -> AirLevel { value >= poor ? .poor : value >= fair ? .fair : .good }
        switch id {
        case "co2": return rising(800, 1000)
        case "voc": return rising(250, 2000)
        case "radon": return rising(100, 150)
        case "pm25", "pm1": return rising(10, 25)
        case "humidity": return value < 25 || value >= 70 ? .poor : value < 30 || value >= 60 ? .fair : .good
        // A cold or warm room is worth a colour, not an alarm.
        case "temp": return value < 18 || value > 25 ? .fair : .good
        default: return .none
        }
    }
}

/// An air quality monitor with everything it last reported.
public struct AirMonitor: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var room: String?
    /// False once its last reading is too old to trust; the sensors then keep their last
    /// values with the level `none`.
    public var online: Bool
    /// When it measured, in seconds since 1970.
    public var recorded: Double?
    /// Percent.
    public var battery: Double?
    /// The worst level of its sensors.
    public var level: AirLevel
    public var sensors: [AirSensor]

    public init(id: String, name: String, room: String? = nil, online: Bool = true, recorded: Double? = nil,
                battery: Double? = nil, sensors: [AirSensor]) {
        self.id = id
        self.name = name
        self.room = room
        self.online = online
        self.recorded = recorded
        self.battery = battery
        self.sensors = sensors.sorted { (AirSensor.order.firstIndex(of: $0.id) ?? 99) < (AirSensor.order.firstIndex(of: $1.id) ?? 99) }
        if !online { for index in self.sensors.indices { self.sensors[index].level = .none } }
        level = AirLevel.worst(self.sensors.map(\.level))
    }

    public func sensor(_ id: String) -> AirSensor? { sensors.first { $0.id == id } }

    /// The shape the panel's store takes (`web/src/store.js`, `state.air`).
    public var dictionary: [String: Any] {
        var out: [String: Any] = ["id": id, "name": name, "online": online, "level": level.rawValue,
                                  "sensors": sensors.map { ["id": $0.id, "name": $0.name, "value": $0.value, "text": $0.text,
                                                            "unit": $0.unit, "level": $0.level.rawValue] as [String: Any] }]
        if let room { out["room"] = room }
        if let recorded { out["recorded"] = recorded }
        if let battery { out["battery"] = battery }
        return out
    }
}

/// Which readings to warn about: each one once when it turns poor, and again only after
/// it has recovered in between.
public struct AirAlerts: Equatable, Sendable {
    /// "monitor:sensor" of the readings that are poor and already announced. Kept by the
    /// owner between launches.
    public private(set) var active: Set<String>

    public init(active: Set<String> = []) { self.active = active }

    /// The readings that have just turned poor. Offline monitors change nothing.
    public mutating func update(_ monitors: [AirMonitor]) -> [(monitor: AirMonitor, sensor: AirSensor)] {
        var fresh: [(monitor: AirMonitor, sensor: AirSensor)] = []
        for monitor in monitors where monitor.online {
            for sensor in monitor.sensors {
                let key = "\(monitor.id):\(sensor.id)"
                if sensor.level == .poor {
                    if active.insert(key).inserted { fresh.append((monitor, sensor)) }
                } else {
                    active.remove(key)
                }
            }
        }
        return fresh
    }
}
