import SwiftUI
import WidgetKit
import HouseCore

/// Every reading of the home's air quality monitor. A tap opens the app.
struct AirWidget: Widget {
    static let kind = "air"
    static let families: [WidgetFamily] = [.systemSmall, .systemMedium, .systemLarge]

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: HomeProvider()) { entry in
            AirWidgetView(entry: entry)
        }
        .configurationDisplayName("Air Quality")
        .description("CO₂, radon, particles and the other readings of your Airthings monitor.")
        .supportedFamilies(Self.families)
    }
}

/// A monitor as it stands at the entry's date. The app only refreshes the snapshot while it
/// runs, so a monitor that was online then may have gone quiet since.
private struct AirStatus {
    static let maxAge: TimeInterval = 2 * 60 * 60

    let monitor: AirMonitor
    let place: String
    let live: Bool
    /// " +1 more" when the home has other monitors.
    let others: String
    /// When it measured: "14:32", or on another day "3 Dec" (`time`) and "3 Dec at 14:32" (`fullTime`).
    let time: String?
    let fullTime: String?

    init?(_ entry: HomeEntry) {
        guard let monitors = entry.home.air, let monitor = monitors.first else { return nil }
        self.monitor = monitor
        place = monitor.room.flatMap { entry.home.room($0)?.name } ?? monitor.name
        others = monitors.count > 1 ? " " + String(localized: "+\(monitors.count - 1) more", comment: "Beside a monitor's name: how many others the home has") : ""
        // The demo home has no time of its own: it was measured just now.
        let recorded = entry.isSample ? entry.date : monitor.recorded.map { Date(timeIntervalSince1970: $0) }
        let age = entry.date.timeIntervalSince(recorded ?? Date(timeIntervalSince1970: entry.home.updated))
        live = monitor.online && !monitor.sensors.isEmpty && age <= Self.maxAge
        let today = recorded.map { Calendar.current.isDate($0, inSameDayAs: entry.date) } ?? true
        let clock = recorded?.formatted(date: .omitted, time: .shortened)
        time = today ? clock : recorded?.formatted(.dateTime.day().month(.abbreviated))
        fullTime = today ? clock : recorded?.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    var level: AirLevel { live ? monitor.level : .none }
    func level(_ sensor: AirSensor) -> AirLevel { live ? sensor.level : .none }

    /// "Good", "Poor · Radon", "Fair · 2 readings", "Not reporting".
    var summary: String {
        guard live else { return String(localized: "Not reporting") }
        guard let word = level.word else { return String(localized: "Not rated") }
        guard level != .good else { return word }
        let causes = monitor.sensors.filter { $0.level == level }
        return "\(word) · \(causes.count == 1 ? causes[0].label : String(localized: "\(causes.count) readings"))"
    }

    var battery: Int? { monitor.battery.map { Int($0.rounded()) } }
    var batteryLow: Bool { monitor.battery.map { $0 <= 20 } ?? false }
}

private extension AirSensor {
    /// CO₂, VOC, PM2.5 and PM1 are written the same everywhere.
    var label: String {
        switch id {
        case "temp": return String(localized: "Temperature")
        case "humidity": return String(localized: "Humidity")
        case "radon": return String(localized: "Radon")
        case "pressure": return String(localized: "Pressure")
        default: return name
        }
    }
}

private extension AirLevel {
    var word: String? {
        switch self {
        case .none: return nil
        case .good: return String(localized: "Good", comment: "Air quality")
        case .fair: return String(localized: "Fair", comment: "Air quality, between good and poor")
        case .poor: return String(localized: "Poor", comment: "Air quality")
        }
    }

    /// A different shape for each level, so it reads without its colour.
    var symbol: String? {
        switch self {
        case .none: return nil
        case .good: return "checkmark.circle"
        case .fair: return "exclamationmark.circle.fill"
        case .poor: return "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .none: return Palette.muted
        case .good: return Palette.green
        case .fair: return Palette.warm
        case .poor: return Color(hex: "#ff7a7a")
        }
    }
}

struct AirWidgetView: View {
    let entry: HomeEntry
    private let look = WidgetLook()

    var body: some View {
        if let air = AirStatus(entry) {
            Group {
                switch look.family {
                case .systemSmall: small(air)
                case .systemMedium: medium(air)
                default: large(air)
                }
            }
            .homeBackground()
            .widgetURL(DeepLink.home())
        } else {
            EmptyHome(text: "Connect Airthings in House Control")
                .widgetURL(DeepLink.home())
        }
    }

    // MARK: Small

    private func small(_ air: AirStatus) -> some View {
        let main = air.monitor.sensor("co2") ?? air.monitor.sensors.first
        let others = ["temp", "humidity"].compactMap { air.monitor.sensor($0) }.filter { $0.id != main?.id }
        return VStack(alignment: .leading, spacing: 0) {
            state(air, size: 14)
            place(air).font(.system(size: 11.5, weight: .medium))
            Spacer(minLength: 2)
            if let main {
                Text(main.label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.muted)
                value(main, air, size: 34, weight: .light)
            }
            Spacer(minLength: 2)
            HStack(spacing: 10) {
                ForEach(others) { value($0, air, size: 13, weight: .semibold) }
            }
            HStack(spacing: 6) {
                if let time = air.time { Text(time).foregroundStyle(Palette.faint) }
                Spacer(minLength: 0)
                if air.batteryLow { battery(air) }
            }
            .font(.system(size: 10.5, weight: .medium))
            .lineLimit(1)
            .padding(.top, 3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    // MARK: Medium

    private func medium(_ air: AirStatus) -> some View {
        let sensors = Array(air.monitor.sensors.prefix(8))
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                state(air, size: 14).layoutPriority(1)
                Spacer(minLength: 4)
                Group {
                    if air.batteryLow { battery(air).fixedSize() }
                    place(air, suffix: air.time.map { " · \($0)" } ?? "")
                }
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
            }
            Grid(horizontalSpacing: 6, verticalSpacing: 5) {
                ForEach(Array(stride(from: 0, to: sensors.count, by: 4)), id: \.self) { start in
                    GridRow {
                        ForEach(sensors[start..<min(start + 4, sensors.count)]) { tile($0, air) }
                    }
                }
            }
        }
    }

    private func tile(_ sensor: AirSensor, _ air: AirStatus) -> some View {
        let level = air.level(sensor)
        return VStack(alignment: .leading, spacing: 0) {
            Text(sensor.label)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(air.live ? Palette.muted : Palette.faint)
                .minimumScaleFactor(0.7)
            Text(sensor.formatted)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(air.live ? Palette.text : Palette.faint)
                .minimumScaleFactor(0.8)
            Text(sensor.unit)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(Palette.faint)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottomTrailing) { mark(level, size: 11) }
        .padding(.horizontal, 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(tileFill(level), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(raised(level) ? level.tint.opacity(0.35) : Palette.line))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken(sensor, level))
    }

    private func raised(_ level: AirLevel) -> Bool { level == .fair || level == .poor }

    private func tileFill(_ level: AirLevel) -> Color {
        guard look.fullColor else { return Color.white.opacity(raised(level) ? 0.22 : 0.08) }
        return raised(level) ? level.tint.opacity(0.14) : Palette.glass
    }

    // MARK: Large

    private func large(_ air: AirStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                state(air, size: 16).layoutPriority(1)
                Spacer(minLength: 8)
                place(air).font(.system(size: 12, weight: .medium))
            }
            VStack(spacing: 0) {
                ForEach(air.monitor.sensors.prefix(8)) { sensor in
                    if sensor.id != air.monitor.sensors.first?.id { Palette.line.frame(height: 1) }
                    row(sensor, air).frame(maxHeight: 40)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            HStack {
                if let time = air.fullTime {
                    Text(air.live ? "Measured \(time)" : "Last reading \(time)").foregroundStyle(Palette.faint)
                }
                Spacer(minLength: 8)
                battery(air)
            }
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1)
        }
    }

    private func row(_ sensor: AirSensor, _ air: AirStatus) -> some View {
        let level = air.level(sensor)
        return HStack(spacing: 8) {
            Text(sensor.label)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(air.live ? Palette.muted : Palette.faint)
            Spacer(minLength: 8)
            value(sensor, air, size: 15, weight: .semibold)
            HStack(spacing: 5) {
                mark(level, size: 11)
                Text(level.word ?? "")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(raised(level) ? level.tint : Palette.muted)
            }
            .frame(width: 56, alignment: .leading)
        }
        .lineLimit(1)
        .frame(maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken(sensor, level))
    }

    // MARK: Parts

    /// The overall level in words, with its symbol.
    private func state(_ air: AirStatus, size: CGFloat) -> some View {
        HStack(spacing: 5) {
            Image(systemName: air.live ? air.level.symbol ?? "aqi.medium" : "wifi.slash")
                .font(.system(size: size * 0.9, weight: .semibold))
                .foregroundStyle(air.level.tint)
                .widgetAccentable()
            Text(air.summary)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(air.live ? Palette.text : Palette.muted)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Air quality: \(air.summary)")
    }

    /// The monitor's room; a long name gives way to what follows it.
    private func place(_ air: AirStatus, suffix: String = "") -> some View {
        HStack(spacing: 0) {
            Text(air.place)
            Text(air.others + suffix).fixedSize()
        }
        .foregroundStyle(Palette.faint)
        .lineLimit(1)
    }

    @ViewBuilder
    private func mark(_ level: AirLevel, size: CGFloat) -> some View {
        if let symbol = level.symbol {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(level.tint)
                .widgetAccentable()
        }
    }

    /// "612 ppm", the unit smaller than the number.
    private func value(_ sensor: AirSensor, _ air: AirStatus, size: CGFloat, weight: Font.Weight) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: size > 20 ? 4 : 2) {
            Text(sensor.formatted)
                .font(.system(size: size, weight: weight))
                .foregroundStyle(air.live ? Palette.text : Palette.faint)
                .contentTransition(.numericText(value: sensor.value))
            Text(sensor.unit)
                .font(.system(size: max(11, size * 0.38), weight: .medium))
                .foregroundStyle(Palette.faint)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken(sensor, air.level(sensor)))
    }

    @ViewBuilder
    private func battery(_ air: AirStatus) -> some View {
        if let percent = air.battery {
            HStack(spacing: 4) {
                Image(systemName: air.batteryLow ? "battery.25percent" : "battery.100percent")
                    .widgetAccentable(air.batteryLow)
                Text(air.batteryLow && look.family == .systemLarge ? "Low battery \(percent)%" : "\(percent)%")
            }
            .fontWeight(air.batteryLow ? .bold : .medium)
            .foregroundStyle(air.batteryLow ? Palette.heat : Palette.faint)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(air.batteryLow ? "Low battery \(percent)%" : "Battery \(percent)%")
        }
    }

    private func spoken(_ sensor: AirSensor, _ level: AirLevel) -> String {
        ["\(sensor.label) \(sensor.formatted) \(sensor.unit)", level.word].compactMap { $0 }.joined(separator: ", ")
    }
}
