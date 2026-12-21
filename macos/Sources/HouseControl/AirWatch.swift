import AppKit
import UserNotifications
import HouseCore

/// Reads the Airthings monitors every five minutes, whether or not anything is on screen,
/// shows them in the panel (the island and the widgets follow it) and posts a notification
/// when a reading turns poor. Does nothing until Airthings is connected.
@MainActor
final class AirWatch: NSObject, UNUserNotificationCenterDelegate {
    /// A little over the five minutes the hub keeps readings for: a check that comes just
    /// too early would only get the old ones again.
    private static let interval: TimeInterval = 305
    /// The network needs a moment to come back after sleep.
    private static let wakeDelay: TimeInterval = 10
    private static let alertsKey = "airAlerts"

    private let hub: DeviceHub
    private let host: WebHost
    /// A notification was clicked.
    private let onOpen: () -> Void
    private var timer: Timer?
    /// Changes with every start and stop, so that a read still under way then is dropped.
    private var run = 0
    /// What the panel shows; nil until the first read. Sent again whenever its page (re)starts.
    private var latest: [[String: Any]]?
    private var alerts: AirAlerts {
        didSet { if alerts != oldValue { UserDefaults.standard.set(alerts.active.sorted(), forKey: Self.alertsKey) } }
    }
    /// Nil when the bare binary runs outside an app bundle, where asking for the center crashes.
    private let center = Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()

    init(hub: DeviceHub, host: WebHost, onOpen: @escaping () -> Void) {
        self.hub = hub
        self.host = host
        self.onOpen = onOpen
        alerts = AirAlerts(active: Set(UserDefaults.standard.stringArray(forKey: Self.alertsKey) ?? []))
        super.init()
        center?.delegate = self
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    private var isConnected: Bool { hub.airthings?.isConnected == true }

    /// At launch and after connecting: reads at once, then on the timer.
    func start() {
        guard isConnected else { return }
        run += 1
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        check()
        askPermission()
    }

    /// After disconnecting: forgets the warnings and takes the readings off the screen.
    func stop() {
        run += 1
        timer?.invalidate()
        timer = nil
        alerts = AirAlerts()
        latest = []
        send()
    }

    /// The panel's page has just started: anything sent before that was lost.
    func panelReady() {
        if !isConnected { latest = [] }
        send()
    }

    /// Keeps an overdue check from running the moment the Mac wakes, before the network is back:
    /// the hub would not try again for another five minutes.
    @objc private func willSleep() { timer?.fireDate = .distantFuture }

    @objc private func didWake() {
        timer?.fireDate = Date().addingTimeInterval(Self.wakeDelay)
    }

    private func send() {
        guard host.isReady, let latest else { return }
        host.call("applyRemote", ["air": latest])
    }

    private func check() {
        let current = run
        Task { @MainActor in
            guard let monitors = await hub.airMonitors(), current == run else { return }
            latest = monitors.map(\.dictionary)
            send()
            guard let center else { return }
            let status = await center.notificationSettings().authorizationStatus
            guard current == run else { return }
            warn(about: monitors, allowed: status == .authorized || status == .provisional)
        }
    }

    // MARK: - Notifications

    private func askPermission() {
        guard let center else { return }
        let current = run
        Task { @MainActor in
            guard await center.notificationSettings().authorizationStatus == .notDetermined, current == run else { return }
            do {
                // Just allowed: what is poor right now has not been announced yet.
                if try await center.requestAuthorization(options: [.alert, .sound]), current == run { check() }
            } catch {
                NSLog("House Control: notifications are not available: %@", error.localizedDescription)
            }
        }
    }

    private func warn(about monitors: [AirMonitor], allowed: Bool) {
        var updated = alerts
        let fresh = updated.update(monitors)
        guard allowed else {
            // Nobody saw a warning: note what has recovered, but nothing as announced.
            alerts = AirAlerts(active: updated.active.intersection(alerts.active))
            return
        }
        alerts = updated
        for (monitor, sensor) in fresh {
            let content = UNMutableNotificationContent()
            content.title = Self.title(sensor)
            let reading = sensor.formatted + (sensor.unit == "%" ? "%" : " \(sensor.unit)")
            content.body = String(localized: "\(monitor.name) measured \(reading). \(Self.advice(sensor))",
                                  comment: "Notification: a monitor's name, a reading with its unit, and a sentence of advice")
            content.sound = .default
            // The same id replaces an older warning about the same reading.
            center?.add(UNNotificationRequest(identifier: "air:\(monitor.id):\(sensor.id)", content: content, trigger: nil)) { error in
                if let error { NSLog("House Control: could not post an air quality warning: %@", error.localizedDescription) }
            }
        }
    }

    /// Humidity is poor at both ends.
    private static func isDry(_ sensor: AirSensor) -> Bool { sensor.value < 45 }

    private static func title(_ sensor: AirSensor) -> String {
        switch sensor.id {
        case "humidity": return isDry(sensor) ? String(localized: "Dry air") : String(localized: "Humid air")
        case "radon": return String(localized: "High radon")
        default: return String(localized: "High \(sensor.name)", comment: "Notification title: CO₂, VOC, PM2.5 or PM1 is high")
        }
    }

    private static func advice(_ sensor: AirSensor) -> String {
        switch sensor.id {
        case "co2": return String(localized: "Open a window for a while.")
        case "voc": return String(localized: "Open a window, and check for paint, cleaning products or cooking fumes.")
        case "radon": return String(localized: "Short-term radon goes up and down. Air the room and keep an eye on the longer trend.")
        case "pm25", "pm1": return String(localized: "Run an air purifier or the cooker hood, and open a window if the air outside is clean.")
        case "humidity":
            return isDry(sensor) ? String(localized: "A humidifier or drying laundry indoors helps.")
                : String(localized: "Air the room or run a dehumidifier to keep mould away.")
        default: return String(localized: "Air the room for a while.")
        }
    }

    /// Shown as a banner even while the app is the active one.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let clicked = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        DispatchQueue.main.async {
            if clicked { MainActor.assumeIsolated { self.onOpen() } }
            completionHandler()
        }
    }
}
