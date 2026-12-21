import Foundation

/// Everything between the UI and the real devices, shared by the Mac and the iPhone app:
/// which platforms are connected (Smart Life, Home Assistant, Philips Hue, Homebridge, Apple Home),
/// which device of the plan is linked to which real device, sending the changes made in
/// the panel and reading the devices' state back.
@MainActor
public final class DeviceHub {
    public let log: EventLog
    /// Smart Life, in the builds that include it (HouseSmartLife); nil elsewhere.
    public let cloud: LinkedCloud?
    public let homeAssistant: HomeAssistantService
    public let hue: HueService
    public let homebridge: HomebridgeService
    public let roborock: RoborockService
    /// The TVs paired with this device (Android TV, Samsung, LG, Roku, Cast), each spoken to directly.
    public let tvs: TVService
    /// Apple Home: HomeKit itself on the iPhone, the iPhone's catalog on the Mac.
    public let homeKit: DeviceService
    /// Airthings monitors, as room temperature sensors; nil in builds that leave it out.
    public let airthings: AirthingsService?
    /// The platforms other than Smart Life, by the id a plan's `link.service` uses.
    public var services: [DeviceService] { [homeAssistant, hue, homebridge, roborock, tvs, homeKit] + (airthings.map { [$0] } ?? []) }
    private func service(_ id: String) -> DeviceService? { services.first { $0.id == id } }
    /// Smart Life when it is part of this build and signed in.
    private var connectedCloud: LinkedCloud? { cloud?.isConnected == true ? cloud : nil }
    /// App device id -> its Smart Life link, for the devices of the active plan.
    private var links: [String: (kind: String, link: [String: Any])] = [:]
    /// App device id -> its link to another platform.
    private struct Link {
        var kind: DeviceKind
        var service: String
        var id: String
        /// A temperature sensor for an AC's room reading, on any platform.
        var sensor: (service: String, id: String)?
    }
    private var serviceLinks: [String: Link] = [:]
    /// Sensors from other platforms that report the room of a Smart Life AC.
    private var tuyaSensors: [String: (service: String, id: String)] = [:]
    private var refresh: Task<Void, Never>?
    /// The command in flight for each real device; the next one waits for it.
    private var commandTails: [String: Task<Void, Never>] = [:]

    /// Called after a command failed in a way that leaves the panel out of step with the
    /// devices, so the owner can read their state again.
    public var onStale: (() -> Void)?

    /// `secret(name)` is where a platform's credentials are kept ("smartlife", "homeassistant",
    /// "hue", "homebridge"); by default `<name>.json` in `directory`, readable by its user only. `homeKit`
    /// is HomeKit on the iPhone; without one, Apple Home is the catalog a paired iPhone sent.
    /// `cloud` makes the Smart Life client (`SmartLifePlatform.init` where it is built in).
    /// `airthings` adds the Airthings platform, kept in the "airthings" secret.
    public init(directory: URL, secret: ((String) -> SecretStore)? = nil, homeKit: DeviceService? = nil,
                cloud: (@MainActor (URL, (String) -> SecretStore) -> LinkedCloud)? = nil, airthings: Bool = false) {
        let vault = secret ?? { FileSecretStore(url: directory.appendingPathComponent("\($0).json")) }
        log = EventLog(directory: directory)
        stampsURL = directory.appendingPathComponent("connections-sync.json")
        self.cloud = cloud?(directory, vault)
        homeAssistant = HomeAssistantService(vault: vault("homeassistant"))
        hue = HueService(vault: vault("hue"))
        homebridge = HomebridgeService(vault: vault("homebridge"))
        roborock = RoborockService(vault: vault("roborock"))
        tvs = TVService(vault: vault("tvs"))
        self.homeKit = homeKit ?? RemoteCatalogService(id: "homekit", title: "Apple Home",
                                                       file: directory.appendingPathComponent("homekit-devices.json"))
        self.airthings = airthings ? AirthingsService(vault: vault("airthings")) : nil
        for service in services {
            service.onChange = { [weak self] in self?.scheduleRefresh() }
        }
    }

    /// Changes reported by a platform arrive in bursts: one read for all of them.
    private func scheduleRefresh() {
        refresh?.cancel()
        refresh = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            self?.onStale?()
        }
    }

    // MARK: - Links

    public var isConnected: Bool { connectedCloud != nil || services.contains { $0.isConnected && $0.controlsDevices } }
    public var hasLinks: Bool { !links.isEmpty || !serviceLinks.isEmpty }
    /// True when there is something to read at all.
    public var canPoll: Bool {
        (connectedCloud != nil && !links.isEmpty)
            || serviceLinks.values.contains { service($0.service).map { $0.isConnected && $0.controlsDevices } ?? false }
            || airthings?.isConnected == true
    }
    public var linkedDeviceCount: Int { links.count + serviceLinks.values.filter { !$0.id.isEmpty }.count }

    /// Takes the device links from `plan`; nil (a bundled demo) means everything is simulated.
    public func setLinks(from plan: [String: Any]?) {
        links = [:]
        serviceLinks = [:]
        tuyaSensors = [:]
        defer { watchLinks() }
        guard let plan else { return }
        for (kind, key) in [("light", "lights"), ("ac", "acs"), ("camera", "cameras"), ("vacuum", "vacuums"), ("tv", "tvs")] {
            for device in plan[key] as? [[String: Any]] ?? [] {
                guard let id = device["id"] as? String else { continue }
                let sensor = Self.sensorLink(device["sensor"])
                if let link = device["link"] as? [String: Any], let service = link["service"] as? String,
                   let target = link["id"] as? String, !target.isEmpty {
                    serviceLinks[id] = Link(kind: DeviceKind(rawValue: kind) ?? .light, service: service, id: target, sensor: sensor)
                } else if cloud != nil, let link = device["tuya"] as? [String: Any],
                          let deviceId = link["deviceId"] as? String, !deviceId.isEmpty {
                    links[id] = (kind, link)
                    if let sensor { tuyaSensors[id] = sensor }
                } else if let sensor, kind == "ac" {
                    // A simulated AC can still show a real room temperature.
                    serviceLinks[id] = Link(kind: .ac, service: "", id: "", sensor: sensor)
                }
            }
        }
    }

    /// `{"service": "hue", "id": "…"}` in a plan.
    private static func sensorLink(_ value: Any?) -> (service: String, id: String)? {
        guard let sensor = value as? [String: Any], let service = sensor["service"] as? String,
              let id = sensor["id"] as? String, !id.isEmpty else { return nil }
        return (service, id)
    }

    /// Tells each platform which of its devices the plan uses, for its live updates.
    private func watchLinks() {
        var ids: [String: Set<String>] = [:]
        for link in serviceLinks.values {
            if !link.id.isEmpty { ids[link.service, default: []].insert(link.id) }
            if let sensor = link.sensor { ids[sensor.service, default: []].insert(sensor.id) }
        }
        for sensor in tuyaSensors.values { ids[sensor.service, default: []].insert(sensor.id) }
        for service in services { service.watch(ids[service.id] ?? []) }
    }

    // MARK: - Commands

    /// Sends a change made in the panel to the real device and tells the panel how it went,
    /// so a rejected change can be rolled back there. Commands to one device run strictly
    /// one after another, in the order this is called.
    public func command(_ message: [String: Any], reply: @escaping ([String: Any]) -> Void) {
        if let id = message["id"] as? String, let link = serviceLinks[id], !link.id.isEmpty {
            commandService(link, appId: id, message, reply: reply)
            return
        }
        guard let cloud = connectedCloud, let id = message["id"] as? String, let entry = links[id],
              let deviceId = entry.link["deviceId"] as? String else {
            reply(["ok": true]) // simulated device: nothing to send
            return
        }
        let patch = message["patch"] as? [String: Any] ?? [:]
        let state = message["state"] as? [String: Any] ?? [:]
        let previous = commandTails[deviceId]
        commandTails[deviceId] = Task { @MainActor in
            await previous?.value
            do {
                try await cloud.command(appId: id, kind: entry.kind, link: entry.link, patch: patch, state: state, log: log)
                reply(["ok": true])
            } catch let rejected as CommandRejection {
                reply(["error": rejected.message, "failed": rejected.fields])
            } catch {
                reply(["error": error.localizedDescription])
                // The panel showed the change optimistically: pull the real state back in.
                onStale?()
            }
        }
    }

    private func commandService(_ link: Link, appId: String, _ message: [String: Any], reply: @escaping ([String: Any]) -> Void) {
        guard let service = service(link.service), service.isConnected, service.controlsDevices else {
            reply(["ok": true]) // not reachable from here (Apple Home on the Mac): simulated
            return
        }
        let patch = message["patch"] as? [String: Any] ?? [:]
        let state = message["state"] as? [String: Any] ?? [:]
        let key = "\(link.service):\(link.id)"
        let previous = commandTails[key]
        commandTails[key] = Task { @MainActor in
            await previous?.value
            let what = patch.keys.sorted().map { "\($0)=\(patch[$0] ?? "")" }.joined(separator: " ")
            do {
                try await service.send(kind: link.kind, id: link.id, patch: patch, state: state)
                log.write("\(appId) [\(service.title)] \(what) → ok")
                reply(["ok": true])
            } catch {
                log.write("\(appId) [\(service.title)] \(what) → \(error.localizedDescription)")
                reply(["error": error.localizedDescription])
                onStale?()
            }
        }
    }

    // MARK: - State

    /// What the linked devices report right now, in the shape the panel's `applyRemote`
    /// takes, with every air quality monitor under "air". Nil when nothing is connected or the cloud could not be reached.
    public func poll() async -> [String: Any]? {
        async let tuyaPart = pollCloud()
        async let servicePart = pollServices()
        async let airPart = airMonitors()
        let (fromTuya, fromServices, monitors) = await (tuyaPart, servicePart, airPart)
        let air = airthings == nil ? nil : monitors
        guard fromTuya != nil || fromServices != nil || (air != nil && airthings?.isConnected == true) else { return nil }
        var merged: [String: Any] = [:]
        for key in ["lights", "acs", "features", "cameras", "cameraFeatures", "vacuums", "vacuumFeatures", "tvs", "tvFeatures"] {
            var section = fromTuya?[key] as? [String: Any] ?? [:]
            for (id, value) in fromServices?[key] as? [String: Any] ?? [:] {
                if var existing = section[id] as? [String: Any], let more = value as? [String: Any] {
                    existing.merge(more) { $1 }
                    section[id] = existing
                } else {
                    section[id] = value
                }
            }
            merged[key] = section
        }
        if let air { merged["air"] = air.map(\.dictionary) }
        return merged
    }

    /// Home Assistant, Hue, Homebridge and Apple Home, each asked once for all of its linked devices.
    private func pollServices() async -> [String: Any]? {
        var wanted: [String: Set<String>] = [:]
        for link in serviceLinks.values {
            if !link.id.isEmpty { wanted[link.service, default: []].insert(link.id) }
            if let sensor = link.sensor { wanted[sensor.service, default: []].insert(sensor.id) }
        }
        for sensor in tuyaSensors.values { wanted[sensor.service, default: []].insert(sensor.id) }
        var readings: [String: [String: DeviceReading]] = [:]
        var answered = false
        for (serviceId, ids) in wanted {
            guard let service = service(serviceId), service.isConnected, service.controlsDevices,
                  let result = try? await service.read(ids) else { continue }
            readings[serviceId] = result
            answered = true
        }
        guard answered else { return nil }
        var lights: [String: Any] = [:], acs: [String: Any] = [:], features: [String: Any] = [:]
        var cameras: [String: Any] = [:], cameraFeatures: [String: Any] = [:]
        var vacuums: [String: Any] = [:], vacuumFeatures: [String: Any] = [:]
        var tvs: [String: Any] = [:], tvFeatures: [String: Any] = [:]
        for (id, link) in serviceLinks {
            if link.kind == .tv, let reading = readings[link.service]?[link.id] {
                tvs[id] = (reading.tv ?? [:]).merging(["online": reading.online]) { a, _ in a }
                if let known = reading.tvFeatures { tvFeatures[id] = known }
                continue
            }
            if link.kind == .camera, let reading = readings[link.service]?[link.id] {
                cameras[id] = reading.camera ?? ["online": reading.online]
                if let known = reading.cameraFeatures { cameraFeatures[id] = known }
                continue
            }
            if link.kind == .vacuum, let reading = readings[link.service]?[link.id] {
                vacuums[id] = (reading.vacuum ?? [:]).merging(["online": reading.online]) { a, _ in a }
                if let known = reading.vacuumFeatures { vacuumFeatures[id] = known }
                continue
            }
            let reading = readings[link.service]?[link.id]
            if link.kind == .light, let light = reading?.light, reading?.online != false { lights[id] = light }
            if link.kind == .ac {
                var ac = reading?.online == false ? [:] : reading?.ac ?? [:]
                if let sensor = link.sensor, let t = readings[sensor.service]?[sensor.id]?.temperature { ac["roomTemp"] = t }
                if !ac.isEmpty { acs[id] = ac }
                if let known = reading?.features { features[id] = known }
            }
        }
        for (id, sensor) in tuyaSensors {
            if let t = readings[sensor.service]?[sensor.id]?.temperature { acs[id] = ["roomTemp": t] }
        }
        return ["lights": lights, "acs": acs, "features": features, "cameras": cameras, "cameraFeatures": cameraFeatures,
                "vacuums": vacuums, "vacuumFeatures": vacuumFeatures, "tvs": tvs, "tvFeatures": tvFeatures]
    }

    /// Every air quality monitor with all of its readings. Empty when Airthings is not
    /// connected; nil when it could not be reached, so the last readings stay on screen.
    public func airMonitors() async -> [AirMonitor]? {
        guard let airthings, airthings.isConnected else { return [] }
        return try? await airthings.monitors()
    }

    private func pollCloud() async -> [String: Any]? {
        guard let cloud = connectedCloud, !links.isEmpty else { return nil }
        return await cloud.poll(links)
    }

    // MARK: - Cameras

    /// A still of the plan's camera `appId`, as JPEG, from the platform it is linked to.
    public func cameraSnapshot(appId: String) async throws -> Data {
        if let link = serviceLinks[appId], link.kind == .camera, !link.id.isEmpty {
            guard let source = service(link.service) as? CameraSource, service(link.service)?.isConnected == true else {
                throw ServiceFailure("Connect \(service(link.service)?.title ?? link.service) to see this camera")
            }
            return try await source.cameraSnapshot(link.id)
        }
        if let cloud = connectedCloud, let entry = links[appId], entry.kind == "camera", let deviceId = entry.link["deviceId"] as? String {
            return try await cloud.cameraSnapshot(deviceId: deviceId)
        }
        throw ServiceFailure("This camera is not linked to a connected platform")
    }

    /// A live stream of the plan's camera `appId`, or nil when its platform has none for it.
    public func cameraStream(appId: String) async throws -> CameraStream? {
        if let link = serviceLinks[appId], link.kind == .camera, !link.id.isEmpty {
            guard let source = service(link.service) as? CameraSource, service(link.service)?.isConnected == true else { return nil }
            return try await source.cameraStream(link.id)
        }
        if let cloud = connectedCloud, let entry = links[appId], entry.kind == "camera", let deviceId = entry.link["deviceId"] as? String {
            return try await cloud.cameraStream(deviceId: deviceId)
        }
        return nil
    }

    /// Every device of every connected platform, in the editor's terms, plus what went
    /// wrong with the platforms that could not be asked.
    public func allDevices() async -> (devices: [[String: Any]], errors: [String: String]) {
        var devices: [[String: Any]] = []
        var errors: [String: String] = [:]
        if let cloud = connectedCloud {
            do {
                devices += try await cloud.devices()
            } catch {
                errors["smartlife"] = error.localizedDescription
            }
        }
        for service in services where service.isConnected {
            do {
                devices += try await service.devices().map { $0.dictionary(service: service.id) }
            } catch {
                errors[service.id] = error.localizedDescription
            }
        }
        return (devices, errors)
    }

    /// What the editor and the settings show for each platform.
    public var servicesInfo: [String: Any] {
        var out: [String: Any] = [:]
        if let cloud { out["smartlife"] = cloud.info }
        for service in services { out[service.id] = service.info }
        return out
    }

    // MARK: - Connections shared between the Mac and its iPhones

    /// The platforms whose connection travels between paired devices. (Apple Home is the
    /// phone's own; a Smart Life session cannot be shared, Tuya rotates its tokens.)
    public static let shareablePlatforms = ["homeassistant", "hue", "homebridge", "roborock", "tv"]

    /// When each shareable platform was last connected or disconnected on this device, or
    /// adopted from another one: the newer side wins when two devices disagree.
    private var stamps: [String: Double] {
        get {
            guard let data = try? Data(contentsOf: stampsURL),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Double] else { return [:] }
            return json
        }
        set { try? JSONSerialization.data(withJSONObject: newValue).write(to: stampsURL, options: .atomic) }
    }
    private let stampsURL: URL

    private func shareable(_ id: String) -> [String: Any]? {
        switch id {
        case "homeassistant": homeAssistant.shareable
        case "hue": hue.shareable
        case "homebridge": homebridge.shareable
        case "roborock": roborock.shareable
        case "tv": tvs.shareable
        default: nil
        }
    }

    /// Connects Home Assistant (checking the address and token first) and remembers when.
    public func connectHomeAssistant(url: String, token: String) async throws {
        try await homeAssistant.connect(url: url, token: token)
        stamp("homeassistant")
    }

    /// Connects Airthings with the client ID and secret of an Airthings API client. Not shared
    /// with paired devices.
    public func connectAirthings(clientId: String, clientSecret: String) async throws {
        guard let airthings else { throw ServiceFailure("Airthings is not part of this build") }
        try await airthings.connect(clientId: clientId, clientSecret: clientSecret)
    }

    /// Pairs with a Hue Bridge; throws `HueService.ButtonNotPressed` until its button is pressed.
    public func pairHue(host: String, bridgeId: String?, name: String?) async throws {
        try await hue.pair(host: host, bridgeId: bridgeId, name: name)
        stamp("hue")
    }

    /// Signs in to a Homebridge UI; throws `HomebridgeService.CodeRequired` when the account
    /// has two-factor sign-in and no code was given.
    public func connectHomebridge(url: String, username: String, password: String, code: String?) async throws {
        try await homebridge.connect(url: url, username: username, password: password, code: code)
        stamp("homebridge")
    }

    /// Asks Roborock to email a sign-in code; `connectRoborock` takes it.
    public func roborockRequestCode(email: String) async throws {
        try await roborock.requestCode(email: email)
    }

    /// Signs in to Roborock with the emailed code.
    public func connectRoborock(email: String, code: String) async throws {
        try await roborock.connect(email: email, code: code)
        stamp("roborock")
    }

    /// The editor's TV messages: "tv.discover" (TVs on this network), "tv.pair" (`kind`, `host`,
    /// `port`, `name`, `model`, `maker`, `castHost`), "tv.code" (`code`, the one on the TV's
    /// screen), "tv.cancel" and "tv.remove" (`id`). Answers the services' info (or `found`); nil
    /// for a message that is not about TVs.
    public func handleTV(_ name: String, _ m: [String: Any]) async throws -> [String: Any]? {
        let text = { (key: String) -> String? in (m[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        switch name {
        case "tv.discover":
            return ["found": await tvs.discover()]
        case "tv.pair":
            _ = try await tvs.pair(kind: text("kind") ?? "", host: text("host") ?? "", port: (m["port"] as? NSNumber)?.intValue,
                                   name: text("name"), model: text("model"), maker: text("maker"), castHost: text("castHost"))
            if !tvs.isPairing { stamp("tv") }
        case "tv.code":
            _ = try await tvs.finishPairing(code: text("code") ?? "")
            stamp("tv")
        case "tv.cancel":
            tvs.cancelPairing()
        case "tv.remove":
            tvs.remove(text("id") ?? "")
            stamp("tv")
        default:
            return nil
        }
        return servicesInfo
    }

    /// Disconnects a platform; for Home Assistant, Hue and Homebridge the paired devices follow.
    public func disconnect(service id: String) {
        services.first { $0.id == id }?.disconnect()
        if Self.shareablePlatforms.contains(id) { stamp(id) }
    }

    private func stamp(_ id: String) {
        var all = stamps
        all[id] = max(Date().timeIntervalSince1970, (all[id] ?? 0) + 0.001)
        stamps = all
    }

    /// This device's Home Assistant, Hue and Homebridge connections for its paired devices: the
    /// address and token / bridge key / sign-in plus when they were set, or `removed` after a disconnect.
    public var shareableConnections: [String: Any] {
        let known = stamps
        var out: [String: Any] = [:]
        for id in Self.shareablePlatforms {
            let updated = known[id] ?? 0
            if var config = shareable(id) {
                config["updated"] = updated
                out[id] = config
            } else if updated > 0 {
                out[id] = ["removed": true, "updated": updated]
            }
        }
        return out
    }

    /// Takes what another device shared, platform by platform, where it is newer than what
    /// this device has. A platform missing from `shared` is left alone. Returns true when a
    /// connection changed here.
    @discardableResult
    public func adoptConnections(_ shared: [String: Any]) -> Bool {
        var known = stamps
        var changed = false
        for id in Self.shareablePlatforms {
            guard let incoming = shared[id] as? [String: Any] else { continue }
            let theirs = (incoming["updated"] as? NSNumber)?.doubleValue ?? 0
            let ours = known[id]
            // A peer without stamps (an older version) only fills in what was never set here.
            let newer = theirs > 0 ? theirs > (ours ?? 0) : (ours ?? 0) == 0
            guard newer else { continue }
            let before = shareable(id).map { NSDictionary(dictionary: $0) }
            if incoming["removed"] as? Bool == true {
                services.first { $0.id == id }?.disconnect()
            } else if id == "homeassistant" {
                homeAssistant.adopt(incoming)
            } else if id == "homebridge" {
                homebridge.adopt(incoming)
            } else if id == "roborock" {
                roborock.adopt(incoming)
            } else if id == "tv" {
                tvs.adopt(incoming)
            } else {
                hue.adopt(incoming)
            }
            known[id] = theirs
            if shareable(id).map({ NSDictionary(dictionary: $0) }) != before { changed = true }
        }
        stamps = known
        return changed
    }
}
