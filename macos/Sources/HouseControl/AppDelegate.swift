import AppKit
import UniformTypeIdentifiers
import HouseCore
import HouseSmartLife

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let plans = PlanStore()
    /// The Smart Life / Tuya side: device links, commands and state.
    private lazy var hub = DeviceHub(directory: plans.directory, cloud: SmartLifePlatform.init, airthings: true)
    /// Smart Life is always part of the Mac app.
    private var smartLife: SmartLifePlatform { hub.smartLife! }
    /// Hands the floor plan to paired iPhones on the local network.
    private lazy var sync = SyncServer(store: FileSecretStore(url: plans.directory.appendingPathComponent("sync.json")))
    private var island: IslandController?
    private var pairingWindow: QRWindowController?
    private var loginWindow: QRWindowController?
    private var loginWindowExpiry: DispatchWorkItem?
    private var statusItem: NSStatusItem!
    private var panel: PanelController!
    private var editor: EditorController?
    /// Where a new editor window opens ("service:hue", …), when Settings asked for a connection.
    private var editorSection: String?
    private var settings: SettingsWindowController?
    private var pollTimer: Timer?
    /// AI Access: the private link an AI assistant uses to run the home.
    private lazy var agent: AgentController = {
        let agent = AgentController(plans: plans, panel: { [unowned self] in self.panel.host }, reloadAll: { [unowned self] in
            self.reloadAll()
            self.editor?.host.load()
        })
        agent.onLiveChange = { [weak self] live in
            guard let self else { return }
            self.panel.host.call("agentLive", live)
            self.refreshStatusIcon()
            self.refreshSettings()
        }
        return agent
    }()
    private var lastSummary: [String: Any] = [:]
    /// The Smart Life User Code a paired iPhone signed in with, to save typing it here.
    private var phoneUserCode = ""
    /// Desktop widgets and Control Center controls: what they show, what they asked for.
    private let widgets = WidgetBridge()
    /// Airthings readings in the background, and the warnings about them.
    private var air: AirWatch!

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()
        stopTunnelOnSignals()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = symbol("house.fill")
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "House Control"
        }

        let host = WebHost(mode: "panel", transparent: true) { [unowned self] in self.bootPayload() }
        host.onMessage = { [weak self, unowned host] message in self?.handle(message, from: host) }
        panel = PanelController(host: host)
        panel.onVisibilityChange = { [weak self] visible in self?.setPolling(visible) }
        hub.onStale = { [weak self] in self?.poll() }
        // Smart Life stopped taking this Mac's sign-in, or took it again after a new login.
        smartLife.onSmartLifeExpiredChange = { [weak self] _ in
            guard let self else { return }
            self.refreshSettings()
            self.editor?.host.call("smartLifeChanged", self.smartLife.smartLifeInfo)
            self.editor?.host.call("servicesChanged", self.hub.servicesInfo)
        }
        widgets.onActions = { [weak self] run, adopt in
            guard let self else { return }
            if !run.isEmpty { self.panel.host.call("widget", run) }
            if let adopt { self.panel.host.call("adopt", adopt) }
        }
        air = AirWatch(hub: hub, host: host) { [weak self] in
            guard let self, !self.panel.isVisible, let button = self.statusItem.button else { return }
            self.panel.show(below: button)
        }
        reloadLinks()
        host.load()
        air.start()
        startSync()
        if islandEnabled { showIsland() }
        LoginItem.followMove()

        // HOUSE_SNAPSHOT_DIR=<folder> writes panel.png and island.png (and settings.png) there a few seconds
        // after launch: a look at the UI without a screen (see HOUSE_RENDER_HIDDEN).
        if let folder = ProcessInfo.processInfo.environment["HOUSE_SNAPSHOT_DIR"] {
            let directory = URL(fileURLWithPath: folder, isDirectory: true)
            let delay = Double(ProcessInfo.processInfo.environment["HOUSE_SNAPSHOT_DELAY"] ?? "") ?? 6
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.panel.host.snapshot(to: directory.appendingPathComponent("panel.png"))
                self?.island?.host.snapshot(to: directory.appendingPathComponent("island.png"))
                self?.settings?.snapshot(to: directory.appendingPathComponent("settings.png"))
            }
        }
        if let folder = ProcessInfo.processInfo.environment["HOUSE_EVAL_DIR"] {
            watchShellCommands(in: URL(fileURLWithPath: folder, isDirectory: true))
        }
        if ProcessInfo.processInfo.environment["HOUSE_OPEN_PAIRING"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.pairPhone() }
        }
        if let pane = ProcessInfo.processInfo.environment["HOUSE_OPEN_SETTINGS"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.showSettings(pane: pane.isEmpty || pane == "1" ? nil : pane) }
        }
        if ProcessInfo.processInfo.environment["HOUSE_OPEN_EDITOR"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.openEditor() }
        }
        if let open = ProcessInfo.processInfo.environment["HOUSE_OPEN_AGENT"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.openAgent()
                if open == "start" { self?.agent.start() }
            }
        }
        if ProcessInfo.processInfo.environment["HOUSE_OPEN_ON_LAUNCH"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in self?.togglePanel() }
        }
    }

    /// `housecontrol://open[?device=…]`: a click on a widget opens the panel (on that lamp, AC or room).
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first, url.scheme == SyncPairing.scheme, url.host == "open" else { return }
        if !panel.isVisible { togglePanel() }
        if let device = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "device" })?.value {
            panel.host.call("openDevice", device)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quit asks first while the editor holds unsaved changes; it quits again once they are
    /// saved or discarded, and Cancel keeps the app running.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let editor, editor.isDirty else { return .terminateNow }
        editor.confirmUnsaved { proceed in
            if proceed { NSApp.terminate(nil) }
        }
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        agent.stop(reason: "House Control quit")
    }

    /// `kill`, a logout or Ctrl-C end the app without applicationWillTerminate: the AI
    /// Access tunnel must not outlive it.
    private var signalSources: [DispatchSourceSignal] = []
    private func stopTunnelOnSignals() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.agent.stop(reason: "House Control quit") }
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    /// HOUSE_EVAL_DIR=<folder>: the native half of the scripted UI checks (the page half is in
    /// WebHost). A file `shell.cmd` put there is run, then removed: `close` presses the editor's
    /// close button, `quit` quits as ⌘Q does, `button:<title>` presses that button of the sheet
    /// on the editor. What is on screen afterwards goes to `shell.json`. For test instances only.
    private var shellTimer: Timer?
    private func watchShellCommands(in folder: URL) {
        let script = folder.appendingPathComponent("shell.cmd")
        let result = folder.appendingPathComponent("shell.json")
        shellTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let raw = try? String(contentsOf: script, encoding: .utf8) else { return }
                try? FileManager.default.removeItem(at: script)
                let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                var done = true
                switch command {
                case "close": self.editor?.window.performClose(nil)
                case "quit": NSApp.terminate(nil)
                default:
                    if command.hasPrefix("button:"), let sheet = self.editor?.window.attachedSheet {
                        let title = String(command.dropFirst(7))
                        let buttons = (sheet.contentView?.subviews ?? []).flatMap { [$0] + $0.subviews }.compactMap { $0 as? NSButton }
                        if let button = buttons.first(where: { $0.title == title }) { button.performClick(nil) } else { done = false }
                    } else { done = false }
                }
                // The window state after the command has had a moment to settle.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    let sheet = self?.editor?.window.attachedSheet
                    let texts = (sheet?.contentView?.subviews ?? []).flatMap { [$0] + $0.subviews }
                        .compactMap { ($0 as? NSTextField)?.stringValue ?? ($0 as? NSButton)?.title }
                    let state: [String: Any] = ["command": command, "done": done,
                                                "editorOpen": self?.editor?.window.isVisible ?? false,
                                                "sheet": texts, "sheetWindow": sheet?.windowNumber ?? 0,
                                                "editorWindow": self?.editor?.window.windowNumber ?? 0]
                    if let data = try? JSONSerialization.data(withJSONObject: state, options: .prettyPrinted) {
                        try? data.write(to: result, options: .atomic)
                    }
                }
            }
        }
    }

    // MARK: - Status item

    private func symbol(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "House Control")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .medium))
        image?.isTemplate = true
        return image
    }

    private func updateStatus(_ summary: [String: Any]) {
        lastSummary = summary
        refreshStatusIcon()
    }

    /// The house, with sparkles beside it while an AI assistant has a live link.
    private func refreshStatusIcon() {
        guard let button = statusItem.button else { return }
        let summary = lastSummary
        let lights = summary["lightsOn"] as? Int ?? 0
        let acOn = summary["acOn"] as? Int ?? 0
        var parts: [String] = []
        if lights > 0 { parts.append("\(lights)") }
        if acOn > 0, let target = summary["acTarget"] as? Int { parts.append("\(target)°") }
        let house = lights > 0 || acOn > 0 ? "house.fill" : "house"
        button.image = agent.isLive ? pair(house, "sparkles") : symbol(house)
        button.attributedTitle = NSAttributedString(
            string: parts.isEmpty ? "" : " " + parts.joined(separator: " · "),
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)])
    }

    /// Two symbols side by side as one template image.
    private func pair(_ first: String, _ second: String) -> NSImage? {
        guard let a = symbol(first), let b = NSImage(systemSymbolName: second, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)) else { return symbol(first) }
        let size = NSSize(width: a.size.width + b.size.width + 1, height: max(a.size.height, b.size.height))
        let image = NSImage(size: size, flipped: false) { _ in
            a.draw(in: NSRect(x: 0, y: (size.height - a.size.height) / 2, width: a.size.width, height: a.size.height))
            b.draw(in: NSRect(x: a.size.width + 1, y: size.height - b.size.height, width: b.size.width, height: b.size.height))
            return true
        }
        image.isTemplate = true
        return image
    }

    @objc private func statusItemClicked() {
        if NSApp.currentEvent?.type == .rightMouseUp {
            panel.hide()
            let menu = NSMenu()
            let settingsItem = menu.addItem(withTitle: String(localized: "Settings…"), action: #selector(openSettings), keyEquivalent: ",")
            settingsItem.target = self
            settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
            menu.addItem(.separator())
            if smartLife.isSmartLifeExpired {
                // Every Smart Life command fails until then: say so where it is seen first.
                let item = menu.addItem(withTitle: String(localized: "Smart Life Sign-In Expired — Reconnect…"), action: #selector(reconnectSmartLife), keyEquivalent: "")
                item.target = self
                item.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            }
            menu.addItem(withTitle: String(localized: "Edit Home…"), action: #selector(openEditor), keyEquivalent: "").target = self
            menu.addItem(withTitle: String(localized: "Load Floor Plan…"), action: #selector(loadPlan), keyEquivalent: "").target = self
            menu.addItem(withTitle: String(localized: "Reveal Plan File"), action: #selector(revealPlan), keyEquivalent: "").target = self
            if let earlier = earlierHomesMenuItem() { menu.addItem(earlier) }
            menu.addItem(withTitle: String(localized: "Reveal Device Log"), action: #selector(revealLog), keyEquivalent: "").target = self
            menu.addItem(.separator())
            let islandItem = menu.addItem(withTitle: String(localized: "Show Island", comment: "Menu: the Island at the top of the screen, on or off"), action: #selector(toggleIsland), keyEquivalent: "")
            islandItem.target = self
            islandItem.state = island?.isShown == true ? .on : .off
            let login = LoginItem.state
            let loginItem = menu.addItem(withTitle: login == .needsApproval ? String(localized: "Open at Login — Allow in Settings…") : String(localized: "Open at Login"),
                                         action: #selector(toggleOpenAtLogin), keyEquivalent: "")
            loginItem.target = self
            loginItem.state = login == .on ? .on : login == .needsApproval ? .mixed : .off
            menu.addItem(withTitle: String(localized: "Pair Phone…"), action: #selector(pairPhone), keyEquivalent: "").target = self
            let aiItem = menu.addItem(withTitle: agent.isLive ? String(localized: "AI Access — Live") : String(localized: "AI Access…"), action: #selector(openAgent), keyEquivalent: "")
            aiItem.target = self
            aiItem.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            if agent.isLive {
                menu.addItem(withTitle: String(localized: "Stop AI Access"), action: #selector(stopAgent), keyEquivalent: "").target = self
            }
            for device in sync.connectedDevices {
                let item = menu.addItem(withTitle: String(localized: "\(device) is connected", comment: "Menu: a paired phone that is connected now"), action: nil, keyEquivalent: "")
                item.image = NSImage(systemSymbolName: "iphone", accessibilityDescription: nil)
            }
            menu.addItem(.separator())
            menu.addItem(aboutMenuItem())
            menu.addItem(withTitle: String(localized: "Reload", comment: "Menu: loads the panel, the island and the editor again"), action: #selector(reloadAll), keyEquivalent: "").target = self
            menu.addItem(withTitle: String(localized: "Quit House Control"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
            return
        }
        togglePanel()
    }

    private func togglePanel() {
        guard let button = statusItem.button else { return }
        panel.toggle(below: button)
        // It can be switched off in System Settings too: the panel's menu shows what is true now.
        if panel.isVisible { panel.host.call("openAtLogin", LoginItem.state.rawValue) }
    }

    // MARK: - Plans

    private func bootPayload() -> [String: Any] {
        var boot = plans.bootPayload()
        boot["tuya"] = smartLife.tuyaInfo
        var account = smartLife.smartLifeInfo
        // Not signed in here yet: offer the User Code a paired iPhone signed in with.
        if !smartLife.isSmartLifeConnected, !phoneUserCode.isEmpty { account["userCode"] = phoneUserCode }
        boot["smartLife"] = account
        boot["services"] = hub.servicesInfo
        if let section = editorSection { boot["section"] = section }
        switch ProcessInfo.processInfo.environment["HOUSE_OPEN_EDITOR"] {
        case "smartlife": boot["section"] = "service:smartlife"
        case "homeassistant", "hue", "homebridge", "roborock", "tv", "homekit", "airthings", "connections":
            let section = ProcessInfo.processInfo.environment["HOUSE_OPEN_EDITOR"]!
            boot["section"] = section == "connections" ? "connections" : "service:\(section)"
        default: break
        }
        boot["agentLive"] = agent.isLive
        boot["openAtLogin"] = LoginItem.state.rawValue
        // HOUSE_OPEN_DEVICE=<id> starts the panel on that light's or AC's detail sheet.
        if let device = ProcessInfo.processInfo.environment["HOUSE_OPEN_DEVICE"] { boot["openDevice"] = device }
        return boot
    }

    private func reloadLinks() {
        hub.setLinks(from: plans.activePlan == "custom" ? plans.customPlan() : nil)
    }

    /// A platform was connected or disconnected: read the devices again and tell the phones.
    private func connectionsChanged() {
        reloadLinks()
        setPolling(false) // reads at once while the panel or the island is open
        sync.broadcast()
        refreshSettings()
    }

    @objc private func reloadAll() {
        reloadLinks()
        widgets.isReady = false
        panel.host.load()
        if island?.isShown == true { island?.host.load() }
        sync.broadcast()
        refreshSettings()
    }

    @objc private func loadPlan() {
        panel.hide()
        NSApp.activate(ignoringOtherApps: true)
        let open = NSOpenPanel()
        open.title = String(localized: "Choose a floor plan")
        open.allowedContentTypes = [.json]
        guard open.runModal() == .OK, let url = open.url else { return }
        do {
            try plans.importPlan(from: url)
            reloadAll()
            editor?.host.load()
        } catch {
            alert(String(localized: "Could not load this floor plan"), error.localizedDescription)
        }
    }

    /// "Earlier Homes": the homes kept before something replaced them (a scan, a phone, a file).
    private func earlierHomesMenuItem() -> NSMenuItem? {
        let kept = plans.earlierHomes().prefix(12)
        guard !kept.isEmpty else { return nil }
        let menu = NSMenu()
        let format = DateFormatter()
        format.dateStyle = .medium
        format.timeStyle = .short
        for home in kept {
            let rooms = String(localized: "\(home.rooms) rooms"), devices = String(localized: "\(home.devices) devices")
            let item = menu.addItem(withTitle: "\(home.name) · \(rooms) · \(devices) · \(format.string(from: home.date))",
                                    action: #selector(restoreEarlier(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = home.url
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Show in Finder"), action: #selector(revealEarlier), keyEquivalent: "").target = self
        let item = NSMenuItem(title: String(localized: "Earlier Homes"), action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    @objc private func restoreEarlier(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL,
              let home = plans.earlierHomes().first(where: { $0.url == url }) else { return }
        panel.hide()
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = String(localized: "Bring back \(home.name)?")
        alert.informativeText = String(localized: "It becomes the home on this Mac and on the paired phones. The home here now is kept under Earlier Homes.")
        alert.addButton(withTitle: String(localized: "Bring Back"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try plans.restore(home)
            reloadAll()
            editor?.host.load()
        } catch {
            self.alert(String(localized: "Could not bring this home back"), error.localizedDescription)
        }
    }

    @objc private func revealEarlier() {
        NSWorkspace.shared.activateFileViewerSelecting([plans.earlierDirectory])
    }

    @objc private func revealPlan() {
        let url = plans.hasCustomPlan ? plans.customPlanURL : WebHost.assetRoot.appendingPathComponent("plans/\(plans.activePlan).json")
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// "About House Control": the version, the website and where to find the developer.
    private func aboutMenuItem() -> NSMenuItem {
        let about = NSMenu()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        about.addItem(withTitle: "House Control\(version.map { " \($0)" } ?? "")", action: nil, keyEquivalent: "")
        about.addItem(.separator())
        let links: [(String, String, URL)] = [
            (String(localized: "Website"), "globe", About.website),
            (String(localized: "Privacy Policy"), "hand.raised", About.privacy),
            (String(localized: "Support"), "questionmark.circle", About.support),
            ("", "", About.website),
            (String(localized: "\(About.developer) on X"), "at", About.x),
            (String(localized: "\(About.developer) on GitHub"), "chevron.left.forwardslash.chevron.right", About.github),
            (String(localized: "Source Code"), "shippingbox", About.source),
        ]
        for (title, symbol, url) in links {
            guard !title.isEmpty else { about.addItem(.separator()); continue }
            let item = about.addItem(withTitle: title, action: #selector(openLink(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = url
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        let item = NSMenuItem(title: String(localized: "About House Control"), action: nil, keyEquivalent: "")
        item.submenu = about
        return item
    }

    @objc private func openLink(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { NSWorkspace.shared.open(url) }
    }

    @objc private func revealLog() {
        if !FileManager.default.fileExists(atPath: hub.log.fileURL.path) { hub.log.write("log started") }
        NSWorkspace.shared.activateFileViewerSelecting([hub.log.fileURL])
    }

    @objc private func openEditor() { showEditor(section: nil) }
    @objc private func reconnectSmartLife() { showEditor(section: "service:smartlife") }

    /// `section` ("connections", "service:hue", …) opens the editor on that screen.
    private func showEditor(section: String?) {
        panel.hide()
        if let section, let editor { editor.host.call("openSection", section) }
        editorSection = section
        if editor == nil {
            let host = WebHost(mode: "editor", transparent: false) { [unowned self] in self.bootPayload() }
            host.onMessage = { [weak self, unowned host] message in self?.handle(message, from: host) }
            let controller = EditorController(host: host)
            controller.onClose = { [weak self, unowned host] in
                host.webView.configuration.userContentController.removeScriptMessageHandler(forName: "house")
                self?.editor = nil
            }
            editor = controller
            host.load()
        }
        editorSection = nil
        editor?.show()
    }

    /// A camera snapshot taken in the panel, kept in ~/Pictures/House Control.
    private func saveSnapshot(_ dataURL: String, name: String) {
        guard let comma = dataURL.firstIndex(of: ","),
              let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])) else { return }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/House Control", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
        try? data.write(to: folder.appendingPathComponent(safe), options: .atomic)
    }

    private func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    // MARK: - Messages from the web UI

    private func handle(_ message: [String: Any], from host: WebHost) {
        switch message["type"] as? String {
        case "ready", "summary":
            // A view that has just loaded takes over what the panel shows.
            if message["type"] as? String == "ready", host !== panel.host { panel.host.call("share") }
            if message["type"] as? String == "ready", host === panel.host {
                widgets.isReady = true
                air.panelReady()
            }
            // A freshly (re)loaded editor shows the saved plan.
            if message["type"] as? String == "ready", host === editor?.host { editor?.setDirty(false) }
            if let summary = (message["summary"] as? [String: Any]) ?? (message["lightsOn"] != nil ? message : nil) {
                updateStatus(summary)
            }
        case "state":
            // The panel and the island are two views of one home: what changes in one is
            // shown by the other.
            var state = message
            state["type"] = nil
            for other in [panel.host, island?.host] where other !== host { other?.call("adopt", state) }
        case "command":
            hub.command(message) { [weak host] in host?.reply(to: message, $0) }
        case "camera.snapshot":
            let id = message["id"] as? String ?? ""
            Task { @MainActor [weak host] in
                do {
                    let jpeg = try await self.hub.cameraSnapshot(appId: id)
                    host?.reply(to: message, ["image": "data:image/jpeg;base64," + jpeg.base64EncodedString()])
                } catch {
                    host?.reply(to: message, ["error": error.localizedDescription])
                }
            }
        case "camera.stream":
            let id = message["id"] as? String ?? ""
            Task { @MainActor [weak host] in
                do {
                    host?.reply(to: message, try await self.hub.cameraStream(appId: id)?.dictionary ?? [:])
                } catch {
                    host?.reply(to: message, ["error": error.localizedDescription])
                }
            }
        case "saveImage":
            saveSnapshot(message["image"] as? String ?? "", name: message["name"] as? String ?? "Snapshot.jpg")
        case "widgets":
            if host === panel.host { widgets.publish(message) }
        case "close":
            panel.hide()
        case "selectPlan":
            if let plan = message["plan"] as? String {
                plans.select(plan)
                reloadAll()
                editor?.host.load()
            }
        case "loadPlan": loadPlan()
        case "openAgent": openAgent()
        case "revealPlan": revealPlan()
        case "openEditor": showEditor(section: message["section"] as? String)
        case "openSettings": showSettings()
        case "quit": NSApp.terminate(nil)
        case "setOpenAtLogin": setOpenAtLogin(message["on"] as? Bool ?? false)

        // Editor
        case "editorDirty":
            if host === editor?.host { editor?.setDirty(message["dirty"] as? Bool ?? false) }
        case "savePlan":
            guard let config = message["config"] as? [String: Any] else { return }
            do {
                try plans.saveCustom(config)
                reloadAll()
                host.reply(to: message, ["ok": true, "path": plans.customPlanURL.path])
            } catch {
                host.reply(to: message, ["error": error.localizedDescription])
            }
        case "importPlan":
            let open = NSOpenPanel()
            open.allowedContentTypes = [.json]
            guard open.runModal() == .OK, let url = open.url,
                  let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                host.reply(to: message, ["cancelled": true])
                return
            }
            host.reply(to: message, ["config": json])
        case "exportPlan":
            guard let config = message["config"] as? [String: Any] else { return }
            let save = NSSavePanel()
            save.allowedContentTypes = [.json]
            save.nameFieldStringValue = "\((config["name"] as? String ?? "home").lowercased()).json"
            guard save.runModal() == .OK, let url = save.url else {
                host.reply(to: message, ["cancelled": true])
                return
            }
            do {
                try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]).write(to: url)
                host.reply(to: message, ["ok": true])
            } catch {
                host.reply(to: message, ["error": error.localizedDescription])
            }
        case "tuya.save":
            do {
                try smartLife.saveTuya(accessId: message["accessId"] as? String ?? "",
                                 accessSecret: message["accessSecret"] as? String ?? "",
                                 region: message["region"] as? String ?? "eu")
                host.reply(to: message, smartLife.tuyaInfo)
            } catch {
                host.reply(to: message, ["error": error.localizedDescription])
            }
        case "tuya.devices":
            Task { @MainActor in
                do {
                    host.reply(to: message, ["devices": try await smartLife.listDevices()])
                } catch {
                    host.reply(to: message, ["error": error.localizedDescription])
                }
            }
        case "smartlife.begin":
            let userCode = message["userCode"] as? String ?? ""
            Task { @MainActor in
                do {
                    let login = try await smartLife.beginLogin(userCode: userCode)
                    let png = QRCode.png(for: login.qrContent).map { "data:image/png;base64,\($0.base64EncodedString())" }
                    host.reply(to: message, ["token": login.token, "qr": png ?? ""])
                } catch {
                    host.reply(to: message, ["error": error.localizedDescription])
                }
            }
        case "smartlife.poll":
            let token = message["token"] as? String ?? ""
            let userCode = message["userCode"] as? String ?? ""
            Task { @MainActor in
                let done = await smartLife.finishLogin(token: token, userCode: userCode)
                host.reply(to: message, ["connected": done, "info": smartLife.smartLifeInfo])
                if done { sync.broadcast() }
            }
        case "smartlife.signOut":
            smartLife.signOut()
            host.reply(to: message, smartLife.smartLifeInfo)
            sync.broadcast()
        case "smartlife.scenes":
            Task { @MainActor in
                do { host.reply(to: message, ["scenes": try await smartLife.smartLifeScenes()]) }
                catch { host.reply(to: message, ["error": error.localizedDescription]) }
            }

        // Home Assistant, Philips Hue, Homebridge, Apple Home
        case "services.info":
            host.reply(to: message, hub.servicesInfo)
        case "devices.all":
            Task { @MainActor in
                let (devices, errors) = await hub.allDevices()
                host.reply(to: message, ["devices": devices, "errors": errors])
            }
        case "services.discover":
            let service = message["service"] as? String ?? ""
            Task { @MainActor in
                let found = switch service {
                case "hue": await ServiceDiscovery.hueBridges()
                case "homebridge": await ServiceDiscovery.homebridges()
                case "tv": await hub.tvs.discover()
                default: await ServiceDiscovery.homeAssistants()
                }
                host.reply(to: message, ["found": found])
            }
        case "homeassistant.connect":
            Task { @MainActor in
                do {
                    try await hub.connectHomeAssistant(url: message["url"] as? String ?? "", token: message["token"] as? String ?? "")
                    connectionsChanged()
                    host.reply(to: message, hub.servicesInfo)
                } catch {
                    host.reply(to: message, ["error": error.localizedDescription])
                }
            }
        case "airthings.connect":
            Task { @MainActor in
                do {
                    try await hub.connectAirthings(clientId: message["clientId"] as? String ?? "",
                                                   clientSecret: message["clientSecret"] as? String ?? "")
                    connectionsChanged()
                    air.start()
                    host.reply(to: message, hub.servicesInfo)
                } catch {
                    host.reply(to: message, ["error": error.localizedDescription])
                }
            }
        case "hue.pair":
            Task { @MainActor in
                do {
                    try await hub.pairHue(host: message["host"] as? String ?? "", bridgeId: message["bridgeId"] as? String,
                                          name: message["name"] as? String)
                    connectionsChanged()
                    host.reply(to: message, hub.servicesInfo)
                } catch is HueService.ButtonNotPressed {
                    host.reply(to: message, ["waiting": true])
                } catch {
                    host.reply(to: message, ["error": error.localizedDescription])
                }
            }
        case "homebridge.connect":
            Task { @MainActor in
                do {
                    try await hub.connectHomebridge(url: message["url"] as? String ?? "", username: message["username"] as? String ?? "",
                                                    password: message["password"] as? String ?? "", code: message["code"] as? String)
                    connectionsChanged()
                    host.reply(to: message, hub.servicesInfo)
                } catch is HomebridgeService.CodeRequired {
                    host.reply(to: message, ["needsCode": true])
                } catch {
                    host.reply(to: message, ["error": error.localizedDescription])
                }
            }
        case "roborock.requestCode":
            Task { @MainActor in
                do {
                    try await hub.roborockRequestCode(email: message["email"] as? String ?? "")
                    host.reply(to: message, ["sent": true])
                } catch {
                    host.reply(to: message, ["error": error.localizedDescription])
                }
            }
        case "roborock.connect":
            Task { @MainActor in
                do {
                    try await hub.connectRoborock(email: message["email"] as? String ?? "", code: message["code"] as? String ?? "")
                    connectionsChanged()
                    host.reply(to: message, hub.servicesInfo)
                } catch {
                    host.reply(to: message, ["error": error.localizedDescription])
                }
            }
        case let name? where name.hasPrefix("tv."):
            Task { @MainActor in
                do {
                    guard let answer = try await hub.handleTV(name, message) else { return }
                    if name != "tv.discover" { connectionsChanged() }
                    host.reply(to: message, answer)
                } catch {
                    host.reply(to: message, ["error": error.localizedDescription])
                }
            }
        case "service.disconnect":
            hub.disconnect(service: message["service"] as? String ?? "")
            connectionsChanged()
            if message["service"] as? String == "airthings" { air.stop() }
            host.reply(to: message, hub.servicesInfo)
        default:
            break
        }
    }

    // MARK: - AI Access

    @objc private func openAgent() {
        panel.hide()
        agent.showWindow()
    }

    @objc private func stopAgent() { agent.stop() }

    // MARK: - Device state

    /// Real devices are read while there is something on screen to show them in.
    private func setPolling(_ requested: Bool) {
        let on = requested || panel.isVisible || island?.isExpanded == true
        pollTimer?.invalidate()
        pollTimer = nil
        guard on, hub.canPoll else { return }
        poll()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func poll() {
        Task { @MainActor in
            guard let update = await hub.poll() else { return }
            panel.host.call("applyRemote", update) // the island adopts it from the panel
        }
    }

    // MARK: - Island

    /// On unless switched off in the menu (or by HOUSE_ISLAND=0 for one run).
    private var islandEnabled: Bool {
        if let forced = ProcessInfo.processInfo.environment["HOUSE_ISLAND"] { return forced != "0" }
        return UserDefaults.standard.object(forKey: "island") as? Bool ?? true
    }

    private func showIsland() {
        if island == nil {
            let host = WebHost(mode: "island", transparent: true) { [unowned self] in
                var boot = self.plans.bootPayload()
                boot["island"] = self.island?.bootInfo ?? [:]
                return boot
            }
            host.onMessage = { [weak self, unowned host] message in self?.handle(message, from: host) }
            let controller = IslandController(host: host)
            controller.onExpandedChange = { [weak self] open in self?.setPolling(open) }
            island = controller
        }
        island?.show()
    }

    @objc private func toggleIsland() {
        let show = island?.isShown != true
        UserDefaults.standard.set(show, forKey: "island")
        if show { showIsland() } else { island?.hide() }
        refreshSettings()
    }

    // MARK: - Open at Login

    /// Waiting for approval counts as off: choosing it again takes the user to System Settings.
    @objc private func toggleOpenAtLogin() { setOpenAtLogin(LoginItem.state != .on) }

    private func setOpenAtLogin(_ on: Bool) {
        if on, LoginItem.isTemporaryCopy {
            alert(String(localized: "Move House Control to Applications first"),
                  String(localized: "It is running from the disk image or from a temporary copy of the download, which is gone after a restart. Drag House Control into the Applications folder, open it from there, then turn on Open at Login."))
            return
        }
        do {
            try LoginItem.set(on)
        } catch {
            alert(on ? String(localized: "Could not add House Control to Login Items") : String(localized: "Could not remove House Control from Login Items"),
                  error.localizedDescription + "\n\n" + String(localized: "You can change it in System Settings → General → Login Items."))
        }
        panel.host.call("openAtLogin", LoginItem.state.rawValue)
        // The very first registration can take a moment to show in the status.
        refreshSettings()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.panel.host.call("openAtLogin", LoginItem.state.rawValue)
            self?.refreshSettings()
        }
    }

    // MARK: - iPhone sync

    /// The name paired iPhones see (HOUSE_COMPUTER_NAME replaces it for screenshots).
    private var computerName: String {
        ProcessInfo.processInfo.environment["HOUSE_COMPUTER_NAME"] ?? Host.current().localizedName ?? "Mac"
    }

    private func startSync() {
        sync.snapshot = { [unowned self] in
            SyncState(macName: self.computerName,
                      revision: self.plans.customPlanRevision ?? "",
                      plan: try? Data(contentsOf: self.plans.customPlanURL),
                      userCode: self.smartLife.userCode,
                      smartLifeConnected: self.smartLife.isSmartLifeConnected,
                      connections: self.hub.shareableConnections)
        }
        sync.onCatalog = { [weak self] devices, phone in
            guard let self, let catalog = self.hub.homeKit as? RemoteCatalogService else { return }
            catalog.update(devices: devices, from: phone)
            self.editor?.host.call("servicesChanged", self.hub.servicesInfo)
        }
        // A home set up or edited on the iPhone becomes this Mac's home too.
        sync.onPlan = { [weak self] data, phone in self?.receivedPlan(data, from: phone) }
        sync.onConnections = { [weak self] shared, userCode, _ in
            guard let self else { return }
            if !userCode.isEmpty { self.phoneUserCode = userCode }
            if self.hub.adoptConnections(shared) {
                self.connectionsChanged()
                self.editor?.host.call("servicesChanged", self.hub.servicesInfo)
            }
        }
        sync.onPeersChanged = { [weak self] in
            self?.refreshPairingWindow()
            self?.refreshSettings()
        }
        sync.onShowQR = { [weak self] content, device in self?.showLoginCode(content, for: device) }
        sync.start() // only listens once a phone has been paired
    }

    /// Stores a plan an iPhone saved. The first one becomes the active home; later ones
    /// replace it (a Mac that switched to a demo plan stays there, like the phone does).
    private func receivedPlan(_ data: Data, from phone: String) {
        let first = !plans.hasCustomPlan
        do {
            try plans.saveCustom(data: data, select: first || plans.activePlan == "custom")
        } catch {
            NSLog("House Control: could not store the plan from %@: %@", phone, error.localizedDescription)
            return
        }
        reloadLinks()
        widgets.isReady = false
        panel.host.load()
        if island?.isShown == true { island?.host.load() }
        sync.broadcast()
        // An open editor takes the new plan unless it holds unsaved changes of its own.
        if let editor, let plan = plans.customPlan() { editor.host.call("planArrived", plan, phone) }
    }

    /// Shows the QR code a phone scans once to find this Mac and receive its floor plan.
    @objc private func pairPhone() {
        panel.hide()
        let pairing = sync.enable(name: computerName)
        if pairingWindow == nil {
            let window = QRWindowController(title: String(localized: "Pair Phone", comment: "Window title"))
            window.onClose = { [weak self] in self?.pairingWindow = nil }
            window.addButton(String(localized: "Copy Pairing Link")) { [weak self] in
                guard let link = self?.sync.pairing?.link else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link, forType: .string)
            }
            window.addButton(String(localized: "Reset Pairing…")) { [weak self] in self?.resetPairing() }
            pairingWindow = window
        }
        pairingWindow?.show(code: pairing.link,
                            headline: String(localized: "Scan with House Control on your phone"),
                            detail: String(localized: "On the phone, Android or iPhone, open Settings → Pair with Mac or PC (Pair with Mac in older versions). Both devices must be on the same Wi-Fi. Your floor plan, device links and connections stay the same on both, whichever one you edit; they travel straight between them, encrypted with the key in this code."))
        refreshPairingWindow()
    }

    private func resetPairing() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Reset pairing?")
        alert.informativeText = String(localized: "Every phone paired so far stops syncing until it scans the new code.")
        alert.addButton(withTitle: String(localized: "Reset", comment: "Button: reset the pairing"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        sync.reset(name: computerName)
        pairPhone()
    }

    private func refreshPairingWindow() {
        let devices = sync.connectedDevices
        if !devices.isEmpty {
            pairingWindow?.setStatus(String(localized: "Connected: \(devices.formatted(.list(type: .and)))", comment: "Pairing window: the phones connected now"), active: true)
        } else if sync.isAdvertised {
            pairingWindow?.setStatus(String(localized: "Waiting for a phone…"), active: false)
        } else {
            // Until macOS lets the app use the local network, no phone can find this Mac.
            pairingWindow?.setStatus(String(localized: "Allow Local Network access for House Control in System Settings → Privacy & Security"),
                                     active: false)
        }
    }

    /// A paired iPhone signs in to Smart Life on its own, but its login code has to be
    /// scanned by the Smart Life app on that same phone, so it borrows this Mac's screen.
    ///
    /// The window does not follow the phone's connection: to scan the code the user switches
    /// to Smart Life, our app goes to the background and iOS disconnects it. It closes when
    /// the phone says it is signed in (or gave up), when the user closes it, or after ten
    /// minutes, by which time the login ticket is long dead.
    private func showLoginCode(_ content: String?, for device: String) {
        loginWindowExpiry?.cancel()
        loginWindowExpiry = nil
        guard let content, content.hasPrefix("tuyaSmart--qrLogin?token=") else {
            loginWindow?.close()
            loginWindow = nil
            return
        }
        let expiry = DispatchWorkItem { [weak self] in
            self?.loginWindow?.close()
            self?.loginWindow = nil
        }
        loginWindowExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + 600, execute: expiry)
        if loginWindow == nil {
            let window = QRWindowController(title: String(localized: "Smart Life Sign-In for \(device)"))
            window.onClose = { [weak self] in self?.loginWindow = nil }
            loginWindow = window
        }
        loginWindow?.show(code: content,
                          headline: String(localized: "Scan with the Smart Life app on \(device)"),
                          detail: String(localized: "Switch to Smart Life on the phone, tap the scanner on its Home tab and confirm the login. Then return to House Control: this window closes once the phone is signed in."))
        loginWindow?.setStatus(String(localized: "Requested by \(device)"), active: true)
    }

    // MARK: - Settings

    @objc private func openSettings() { showSettings() }
    @objc private func openAbout() { showSettings(pane: "About") }

    private func showSettings(pane: String? = nil) {
        panel.hide()
        if settings == nil {
            let controller = SettingsWindowController()
            let model = controller.model
            model.setOpenAtLogin = { [weak self] on in self?.setOpenAtLogin(on) }
            model.setIsland = { [weak self] on in
                guard let self, on != (self.island?.isShown == true) else { return }
                self.toggleIsland()
            }
            model.selectPlan = { [weak self] plan in
                guard let self, plan != self.plans.activePlan else { return }
                self.plans.select(plan)
                self.reloadAll()
                self.editor?.host.load()
            }
            model.editHome = { [weak self] in self?.openEditor() }
            model.loadPlan = { [weak self] in self?.loadPlan() }
            model.revealPlan = { [weak self] in self?.revealPlan() }
            model.openConnection = { [weak self] id in self?.showEditor(section: "service:\(id)") }
            model.pairPhone = { [weak self] in self?.pairPhone() }
            model.openAgent = { [weak self] in self?.openAgent() }
            model.stopAgent = { [weak self] in self?.agent.stop() }
            model.revealLog = { [weak self] in self?.revealLog() }
            controller.onShow = { [weak self] in self?.refreshSettings() }
            settings = controller
        }
        settings?.show(pane: pane)
    }

    /// Puts what is true now into an open Settings window.
    private func refreshSettings() {
        guard let model = settings?.model else { return }
        model.openAtLogin = LoginItem.state
        model.islandShown = island?.isShown == true
        var choices = PlanStore.bundled.map { id in
            SettingsModel.Plan(id: id, name: Self.demoNames[id] ?? "Demo · \(id.capitalized)")
        }
        if plans.hasCustomPlan { choices.insert(.init(id: "custom", name: plans.customPlanName ?? String(localized: "My home")), at: 0) }
        model.plans = choices
        model.activePlan = plans.activePlan
        let info = hub.servicesInfo
        func entry(_ id: String) -> [String: Any] { info[id] as? [String: Any] ?? [:] }
        func connected(_ id: String) -> Bool { entry(id)["connected"] as? Bool ?? false }
        let homeKit = entry("homekit")
        let connectedText = String(localized: "Connected"), notConnected = String(localized: "Not connected")
        let signInAgain = String(localized: "Sign in again")
        model.connections = [
            .init(id: "smartlife", name: "Smart Life", symbol: "bolt.horizontal.fill", tint: .orange,
                  detail: smartLife.isSmartLifeExpired ? String(localized: "Sign-in expired: scan the QR code again")
                    : connected("smartlife") ? String(localized: "Signed in") : String(localized: "Not signed in"),
                  connected: connected("smartlife"), expired: smartLife.isSmartLifeExpired),
            .init(id: "homeassistant", name: "Home Assistant", symbol: "house.and.flag.fill", tint: .blue,
                  detail: connected("homeassistant") ? entry("homeassistant")["name"] as? String ?? connectedText : notConnected,
                  connected: connected("homeassistant")),
            .init(id: "hue", name: "Philips Hue", symbol: "lightbulb.2.fill", tint: .indigo,
                  detail: connected("hue") ? entry("hue")["name"] as? String ?? connectedText : String(localized: "Not paired"), connected: connected("hue")),
            .init(id: "homebridge", name: "Homebridge", symbol: "point.3.connected.trianglepath.dotted", tint: .purple,
                  detail: entry("homebridge")["expired"] as? Bool == true ? signInAgain
                    : connected("homebridge") ? entry("homebridge")["name"] as? String ?? connectedText : notConnected,
                  connected: connected("homebridge"), expired: entry("homebridge")["expired"] as? Bool == true),
            .init(id: "roborock", name: "Roborock", symbol: robotVacuumSymbol, tint: .teal,
                  detail: entry("roborock")["needsSignIn"] as? Bool == true ? signInAgain
                    : connected("roborock") ? [entry("roborock")["nickname"], entry("roborock")["email"]]
                        .compactMap { $0 as? String }.first { !$0.isEmpty } ?? connectedText : notConnected,
                  connected: connected("roborock"), expired: entry("roborock")["needsSignIn"] as? Bool == true),
            .init(id: "tv", name: String(localized: "TVs"), symbol: "tv", tint: .pink,
                  detail: connected("tv") ? String(localized: "\((entry("tv")["tvs"] as? [Any])?.count ?? 0) paired") : "Android TV, Samsung, LG, Roku",
                  connected: connected("tv")),
            .init(id: "airthings", name: "Airthings", symbol: "aqi.medium", tint: .teal,
                  detail: connected("airthings") ? String(localized: "Air quality and room temperature") : notConnected,
                  connected: connected("airthings")),
            .init(id: "homekit", name: "Apple Home", symbol: "homekit", tint: .yellow,
                  detail: connected("homekit")
                    ? String(localized: "\(String(localized: "\(homeKit["count"] as? Int ?? 0) devices")), from \(homeKit["from"] as? String ?? String(localized: "your iPhone"))",
                             comment: "Apple Home in Settings: how many devices, and the paired iPhone that listed them")
                    : String(localized: "Comes from a paired iPhone"), connected: connected("homekit")),
        ]
        model.phones = sync.connectedDevices
        model.aiLive = agent.isLive
    }

    /// The bundled demo plans, as the web UI's plan menu names them.
    private static let demoNames = ["home": String(localized: "Demo · Apartment"),
                                    "studio": String(localized: "Demo · Studio"),
                                    "house": String(localized: "Demo · House on two floors")]

    /// A robot vacuum where the system has one (macOS 15), a fan before that.
    private var robotVacuumSymbol: String {
        if #available(macOS 15, *) { return "robotic.vacuum.fill" }
        return "fan.fill"
    }

    // MARK: - Menu (gives the editor window the usual shortcuts)

    private func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: String(localized: "About House Control"), action: #selector(openAbout), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Settings…"), action: #selector(openSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Quit House Control"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: String(localized: "Edit", comment: "The Edit menu"))
        edit.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: String(localized: "Window", comment: "The Window menu"))
        window.addItem(withTitle: String(localized: "Close", comment: "Window menu: closes the window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.mainMenu = main
    }
}
