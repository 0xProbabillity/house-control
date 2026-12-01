import SwiftUI
import HouseCore

/// Connects this iPhone to a Home Assistant server: found on the Wi-Fi by itself or typed
/// in, plus a long-lived access token. The paired Mac gets the connection too.
struct HomeAssistantView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.insideEditor) private var insideEditor
    @State private var url = ""
    @State private var token = ""
    @State private var found: [[String: Any]] = []
    @State private var scanning = false
    @State private var busy = false
    @State private var problem: String?
    @State private var confirmDisconnect = false
    @FocusState private var focus: Field?

    private enum Field { case url, token }

    var body: some View {
        ScrollView {
            VStack(spacing: 26) {
                if let name = model.homeAssistantName {
                    connected(name)
                } else {
                    discovery
                    form
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .readableWidth()
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: model.homeAssistantName)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .navigationTitle("Home Assistant")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.background, for: .navigationBar)
        .task { if model.homeAssistantName == nil { await scan() } }
    }

    // MARK: - Not connected

    private var discovery: some View {
        VStack(spacing: 10) {
            SectionTitle("On this Wi-Fi")
            Card {
                if scanning {
                    HStack(spacing: 12) {
                        ProgressView().tint(Theme.muted)
                        Text("Looking for Home Assistant…").font(.system(size: 15)).foregroundStyle(Theme.muted)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 60)
                } else if found.isEmpty {
                    Text("None found by itself. Type its address below.")
                        .font(.system(size: 15)).foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                } else {
                    ForEach(Array(found.enumerated()), id: \.offset) { index, server in
                        if index > 0 { RowDivider() }
                        let address = server["url"] as? String ?? ""
                        Button {
                            url = address
                            focus = .token
                        } label: {
                            HStack(spacing: 14) {
                                IconBadge(symbol: "server.rack", tint: ConnectionLook.homeAssistant)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(server["name"] as? String ?? "Home Assistant")
                                        .font(.system(size: 16.5, weight: .semibold)).foregroundStyle(Theme.text)
                                    Text(address).font(.system(size: 13.5)).foregroundStyle(Theme.muted).lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: url == address ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 22))
                                    .foregroundStyle(url == address ? Theme.accent : Theme.faint)
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 66)
                        }
                        .buttonStyle(RowButtonStyle())
                    }
                }
            }
            if !scanning {
                Button { Task { await scan() } } label: { Label("Look again", systemImage: "dot.radiowaves.left.and.right") }
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
            }
        }
    }

    private var form: some View {
        VStack(spacing: 10) {
            SectionTitle("Connect")
            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 14) {
                    InputField(title: String(localized: "Address", comment: "Home Assistant: label of the server address field"), text: $url,
                               prompt: "http://homeassistant.local:8123", focused: focus == .url) {
                        TextField("", text: $url)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .focused($focus, equals: .url)
                            .submitLabel(.next)
                            .onSubmit { focus = .token }
                    }
                    InputField(title: String(localized: "Long-lived access token", comment: "Home Assistant: label of the token field; Home Assistant's own name for it"), text: $token,
                               prompt: String(localized: "Paste it here", comment: "Home Assistant: placeholder of the token field"), focused: focus == .token) {
                        SecureField("", text: $token)
                            .focused($focus, equals: .token)
                            .submitLabel(.go)
                            .onSubmit(connect)
                    }
                }
            }
            if let problem {
                ProblemLabel(text: problem)
            }
            Button(action: connect) {
                if busy { ProgressView().tint(.white) } else { Text("Connect") }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(busy || url.trimmingCharacters(in: .whitespaces).isEmpty || token.trimmingCharacters(in: .whitespaces).isEmpty)
            .padding(.top, 4)

            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Where is the token?", systemImage: "questionmark.circle")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                    Text("In Home Assistant open your profile (your name at the bottom of the sidebar) → **Security**. Under **Long-lived access tokens** tap **Create token**, name it “House Control” and copy it.")
                        .font(.system(size: 14)).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Footnote(text: Device.isPad
                ? String(localized: "The token stays on this iPad, in the Keychain, and goes to the computer you paired, over your encrypted link. Lights, switches, climate devices and temperature sensors can then be linked to your plan.")
                : String(localized: "The token stays on this iPhone, in the Keychain, and goes to the computer you paired, over your encrypted link. Lights, switches, climate devices and temperature sensors can then be linked to your plan."))
        }
    }

    private func scan() async {
        scanning = true
        found = await ServiceDiscovery.homeAssistants()
        scanning = false
        if url.isEmpty, found.count == 1 { url = found[0]["url"] as? String ?? "" }
    }

    private func connect() {
        focus = nil
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                try await model.connectHomeAssistant(url: url, token: token)
                token = ""
            } catch {
                problem = error.localizedDescription
                Haptics.shared.play("error")
            }
        }
    }

    // MARK: - Connected

    private func connected(_ name: String) -> some View {
        VStack(spacing: 10) {
            SectionTitle("Server")
            Card {
                HStack(spacing: 14) {
                    IconBadge(symbol: "server.rack", tint: ConnectionLook.homeAssistant)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name).font(.system(size: 16.5, weight: .semibold)).foregroundStyle(Theme.text)
                        HStack(spacing: 7) {
                            StatusDot(color: Theme.green)
                            Text(serverLine).font(.system(size: 13.5)).foregroundStyle(Theme.muted).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 70)
            }
            if !insideEditor {
                NavigationLink(value: SettingsRoute.devices) {
                    Label("Link devices to your plan", systemImage: "link")
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.top, 6)
            }
            Button { confirmDisconnect = true } label: { Text("Disconnect") }
                .buttonStyle(SecondaryButtonStyle(tint: Theme.red))
                .confirmationDialog("Disconnect Home Assistant?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                    Button("Disconnect", role: .destructive) { model.disconnect(service: "homeassistant") }
                } message: {
                    Text("Its devices go back to being simulated, here and on your paired computer.")
                }
            Footnote(text: Device.isPad
                ? String(localized: "Connected on this iPad or on your paired computer, it works on both: they share the connection over their encrypted link.", comment: "Home Assistant: “it” is the connection to the server")
                : String(localized: "Connected on this iPhone or on your paired computer, it works on both: they share the connection over their encrypted link.", comment: "Home Assistant: “it” is the connection to the server"))
        }
        .transition(.opacity)
    }

    private var serverLine: String {
        let info = model.homeAssistantInfo
        return [info["url"] as? String, (info["version"] as? String).flatMap { $0.isEmpty ? nil : String(localized: "version \($0)", comment: "Home Assistant: the server's version, after its address") }]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// Pairs this iPhone with a Philips Hue Bridge: pick it, press its round button.
struct HueView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.insideEditor) private var insideEditor
    @State private var found: [[String: Any]] = []
    @State private var scanning = false
    @State private var host = ""
    @State private var pairing: [String: Any]?
    @State private var secondsLeft = 0
    @State private var problem: String?
    @State private var confirmDisconnect = false
    @FocusState private var typing: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 26) {
                if let name = model.hueName {
                    connected(name)
                } else if let pairing {
                    press(pairing)
                } else {
                    discovery
                    manual
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .readableWidth()
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: model.hueName)
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: pairing != nil)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .navigationTitle("Philips Hue")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.background, for: .navigationBar)
        .task { if model.hueName == nil { await scan() } }
        // While waiting for the button: ask the bridge every two seconds, for a minute.
        .task(id: pairing.map { $0["host"] as? String ?? "" }) {
            guard let bridge = pairing else { return }
            for left in stride(from: 60, through: 0, by: -2) {
                secondsLeft = left
                do {
                    if try await model.pairHue(host: bridge["host"] as? String ?? "", bridgeId: bridge["bridgeId"] as? String,
                                               name: bridge["name"] as? String) {
                        pairing = nil
                        return
                    }
                } catch {
                    problem = error.localizedDescription
                    pairing = nil
                    Haptics.shared.play("error")
                    return
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
            }
            problem = String(localized: "Nobody pressed the button in time. Try again.", comment: "Hue: pairing timed out waiting for the bridge's button")
            pairing = nil
        }
    }

    private var discovery: some View {
        VStack(spacing: 10) {
            SectionTitle("On this Wi-Fi")
            Card {
                if scanning {
                    HStack(spacing: 12) {
                        ProgressView().tint(Theme.muted)
                        Text("Looking for Hue Bridges…").font(.system(size: 15)).foregroundStyle(Theme.muted)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 60)
                } else if found.isEmpty {
                    Text("No bridge found by itself. Type its address below — the Hue app shows it under Settings → My Hue System.")
                        .font(.system(size: 15)).foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                } else {
                    ForEach(Array(found.enumerated()), id: \.offset) { index, bridge in
                        if index > 0 { RowDivider() }
                        HStack(spacing: 14) {
                            IconBadge(symbol: "lightbulb.led.fill", tint: ConnectionLook.hue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bridge["name"] as? String ?? "Hue Bridge")
                                    .font(.system(size: 16.5, weight: .semibold)).foregroundStyle(Theme.text)
                                Text(bridge["host"] as? String ?? "").font(.system(size: 13.5)).foregroundStyle(Theme.muted)
                            }
                            Spacer(minLength: 8)
                            Button("Pair") { start(bridge) }.buttonStyle(PillButtonStyle())
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 66)
                    }
                }
            }
            if let problem { ProblemLabel(text: problem) }
            if !scanning {
                Button { Task { await scan() } } label: { Label("Look again", systemImage: "dot.radiowaves.left.and.right") }
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
            }
        }
    }

    private var manual: some View {
        VStack(spacing: 10) {
            SectionTitle("Or by address")
            Card(padding: 16) {
                InputField(title: String(localized: "Bridge address", comment: "Hue: label of the bridge's IP address field"), text: $host,
                           prompt: String(localized: "e.g. 192.168.1.20", comment: "Hue: placeholder of the bridge address field; keep the address"), focused: typing) {
                    TextField("", text: $host)
                        .keyboardType(.numbersAndPunctuation)
                        .focused($typing)
                        .submitLabel(.go)
                        .onSubmit { start(["host": host.trimmingCharacters(in: .whitespaces), "name": "Hue Bridge"]) }
                }
            }
            Button { start(["host": host.trimmingCharacters(in: .whitespaces), "name": "Hue Bridge"]) } label: { Text("Pair") }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty)
            Footnote(text: Device.isPad
                ? String(localized: "No account needed: the bridge lets one app in when its button is pressed. The key it gives stays on this iPad and your paired computer.")
                : String(localized: "No account needed: the bridge lets one app in when its button is pressed. The key it gives stays on this iPhone and your paired computer."))
        }
    }

    private func press(_ bridge: [String: Any]) -> some View {
        VStack(spacing: 22) {
            ZStack {
                Circle().fill(Theme.surfaceHigh).frame(width: 150, height: 150)
                Circle().strokeBorder(ConnectionLook.hue.opacity(0.7), lineWidth: 3).frame(width: 150, height: 150)
                    .phaseAnimator([1.0, 1.12]) { view, scale in view.scaleEffect(scale).opacity(2 - scale) }
                        animation: { _ in .easeInOut(duration: 1.1) }
                Circle().fill(Color.white.opacity(0.9)).frame(width: 56, height: 56)
                    .shadow(color: ConnectionLook.hue.opacity(0.8), radius: 18)
            }
            .padding(.top, 30)
            .accessibilityHidden(true)
            Text("Press the round button on the bridge")
                .font(.system(size: 22, weight: .bold)).foregroundStyle(Theme.text)
                .multilineTextAlignment(.center)
            Text("\(bridge["name"] as? String ?? "Hue Bridge") · waiting \(secondsLeft) s", comment: "Hue: while waiting for the bridge's button; the placeholders are the bridge's name and the seconds left")
                .font(.system(size: 15)).foregroundStyle(Theme.muted)
                .contentTransition(.numericText(countsDown: true))
                .animation(.default, value: secondsLeft)
            Button("Cancel") { pairing = nil }
                .buttonStyle(SecondaryButtonStyle())
                .padding(.top, 10)
        }
    }

    private func start(_ bridge: [String: Any]) {
        typing = false
        problem = nil
        pairing = bridge
    }

    private func scan() async {
        scanning = true
        found = await ServiceDiscovery.hueBridges()
        scanning = false
    }

    private func connected(_ name: String) -> some View {
        VStack(spacing: 10) {
            SectionTitle("Bridge")
            Card {
                HStack(spacing: 14) {
                    IconBadge(symbol: "lightbulb.led.fill", tint: ConnectionLook.hue)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name).font(.system(size: 16.5, weight: .semibold)).foregroundStyle(Theme.text)
                        HStack(spacing: 7) {
                            StatusDot(color: Theme.green)
                            Text(model.hueInfo["host"] as? String ?? "").font(.system(size: 13.5)).foregroundStyle(Theme.muted)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 70)
            }
            if !insideEditor {
                NavigationLink(value: SettingsRoute.devices) {
                    Label("Link devices to your plan", systemImage: "link")
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.top, 6)
            }
            Button { confirmDisconnect = true } label: { Text("Disconnect") }
                .buttonStyle(SecondaryButtonStyle(tint: Theme.red))
                .confirmationDialog("Disconnect the Hue Bridge?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                    Button("Disconnect", role: .destructive) { model.disconnect(service: "hue") }
                } message: {
                    Text("Its lamps go back to being simulated, here and on your paired computer.")
                }
        }
        .transition(.opacity)
    }
}

/// Signs this iPhone in to a Homebridge server's web UI: found on the Wi-Fi by itself or typed
/// in, with the user name and password of Homebridge's web page (and a two-factor code when the
/// account has one). The paired Mac gets the connection too.
struct HomebridgeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.insideEditor) private var insideEditor
    @State private var url = ""
    @State private var username = ""
    @State private var password = ""
    @State private var code = ""
    @State private var needsCode = false
    @State private var signIn = true
    @State private var found: [[String: Any]] = []
    @State private var scanning = false
    @State private var busy = false
    @State private var problem: String?
    @State private var confirmDisconnect = false
    @FocusState private var focus: Field?

    private enum Field { case url, username, password, code }

    private var connectedName: String? { model.homebridgeExpired ? nil : model.homebridgeName }

    var body: some View {
        ScrollView {
            VStack(spacing: 26) {
                if let name = connectedName {
                    connected(name)
                } else {
                    if model.homebridgeExpired {
                        ProblemLabel(text: String(localized: "Homebridge ended the session and asks for a two-factor code. Sign in again to keep controlling its devices."))
                    }
                    discovery
                    form
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .readableWidth()
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: connectedName)
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: needsCode)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .navigationTitle("Homebridge")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.background, for: .navigationBar)
        .task {
            guard connectedName == nil else { return }
            if model.homebridgeExpired {
                url = model.homebridgeInfo["url"] as? String ?? ""
                username = model.homebridgeInfo["user"] as? String ?? ""
            }
            await scan()
        }
    }

    // MARK: - Not connected

    private var discovery: some View {
        VStack(spacing: 10) {
            SectionTitle("On this Wi-Fi")
            Card {
                if scanning {
                    HStack(spacing: 12) {
                        ProgressView().tint(Theme.muted)
                        Text("Looking for Homebridge…").font(.system(size: 15)).foregroundStyle(Theme.muted)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 60)
                } else if found.isEmpty {
                    Text("None found by itself. Type its address below.")
                        .font(.system(size: 15)).foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                } else {
                    ForEach(Array(found.enumerated()), id: \.offset) { index, server in
                        if index > 0 { RowDivider() }
                        let address = server["url"] as? String ?? ""
                        Button { pick(server) } label: {
                            HStack(spacing: 14) {
                                IconBadge(symbol: ConnectionLook.symbol("homebridge"), tint: ConnectionLook.homebridge)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(server["name"] as? String ?? "Homebridge")
                                        .font(.system(size: 16.5, weight: .semibold)).foregroundStyle(Theme.text)
                                    Text(address).font(.system(size: 13.5)).foregroundStyle(Theme.muted).lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: url == address ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 22))
                                    .foregroundStyle(url == address ? Theme.accent : Theme.faint)
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 66)
                        }
                        .buttonStyle(RowButtonStyle())
                    }
                }
            }
            if !scanning {
                Button { Task { await scan() } } label: { Label("Look again", systemImage: "dot.radiowaves.left.and.right") }
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
            }
        }
    }

    private var form: some View {
        VStack(spacing: 10) {
            SectionTitle("Connect")
            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 14) {
                    InputField(title: String(localized: "Address", comment: "Home Assistant: label of the server address field"), text: $url,
                               prompt: "homebridge.local:8581", focused: focus == .url) {
                        TextField("", text: $url)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .focused($focus, equals: .url)
                            .submitLabel(.next)
                            .onSubmit { focus = signIn ? .username : nil }
                    }
                    if signIn {
                        InputField(title: String(localized: "User name", comment: "Homebridge: label of the field for the user name of Homebridge's web page"), text: $username,
                                   prompt: "admin", focused: focus == .username) {
                            TextField("", text: $username)
                                .textContentType(.username)
                                .focused($focus, equals: .username)
                                .submitLabel(.next)
                                .onSubmit { focus = .password }
                        }
                        InputField(title: String(localized: "Password", comment: "Homebridge: label of the password field"), text: $password,
                                   prompt: "", focused: focus == .password) {
                            SecureField("", text: $password)
                                .textContentType(.password)
                                .focused($focus, equals: .password)
                                .submitLabel(.go)
                                .onSubmit(connect)
                        }
                    } else {
                        Text("This Homebridge has no sign-in: nothing else to enter.")
                            .font(.system(size: 14)).foregroundStyle(Theme.muted)
                    }
                    if needsCode {
                        InputField(title: String(localized: "Two-factor code", comment: "Homebridge: label of the field for the code from an authenticator app"), text: $code,
                                   prompt: "123456", focused: focus == .code) {
                            TextField("", text: $code)
                                .keyboardType(.numberPad)
                                .textContentType(.oneTimeCode)
                                .focused($focus, equals: .code)
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
            if let problem {
                ProblemLabel(text: problem)
            }
            Button(action: connect) {
                if busy { ProgressView().tint(.white) } else { Text("Connect") }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(!ready)
            .padding(.top, 4)

            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Before you connect", systemImage: "questionmark.circle")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                    Text("Use the address and the sign-in of Homebridge’s web page (port 8581 unless you changed it). If accessory control is off, turn it on there: **Settings → Startup & Environment → Enable UI Accessory Control (-I)**, then restart Homebridge.")
                        .font(.system(size: 14)).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Footnote(text: Device.isPad
                ? String(localized: "The sign-in stays on this iPad, in the Keychain, and goes to the computer you paired, over your encrypted link, so House Control can sign in again when Homebridge’s session runs out.")
                : String(localized: "The sign-in stays on this iPhone, in the Keychain, and goes to the computer you paired, over your encrypted link, so House Control can sign in again when Homebridge’s session runs out."))
        }
    }

    private var ready: Bool {
        !busy && !url.trimmingCharacters(in: .whitespaces).isEmpty
            && (!signIn || (!username.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty))
            && (!needsCode || code.filter(\.isNumber).count >= 6)
    }

    private func pick(_ server: [String: Any]) {
        url = server["url"] as? String ?? ""
        signIn = server["signIn"] as? Bool ?? true
        focus = signIn ? .username : nil
    }

    private func scan() async {
        scanning = true
        found = await ServiceDiscovery.homebridges()
        scanning = false
        if url.isEmpty, found.count == 1 {
            url = found[0]["url"] as? String ?? ""
            signIn = found[0]["signIn"] as? Bool ?? true
        }
    }

    private func connect() {
        guard ready else { return }
        focus = nil
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                try await model.connectHomebridge(url: url, username: username, password: password, code: needsCode ? code : nil)
                password = ""
                code = ""
                needsCode = false
            } catch is HomebridgeService.CodeRequired {
                if needsCode {
                    problem = String(localized: "That code did not work. Enter the current one.")
                    Haptics.shared.play("error")
                }
                needsCode = true
                code = ""
                focus = .code
            } catch {
                problem = error.localizedDescription
                Haptics.shared.play("error")
            }
        }
    }

    // MARK: - Connected

    private func connected(_ name: String) -> some View {
        VStack(spacing: 10) {
            SectionTitle("Server")
            Card {
                HStack(spacing: 14) {
                    IconBadge(symbol: ConnectionLook.symbol("homebridge"), tint: ConnectionLook.homebridge)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name).font(.system(size: 16.5, weight: .semibold)).foregroundStyle(Theme.text)
                        HStack(spacing: 7) {
                            StatusDot(color: Theme.green)
                            Text(serverLine).font(.system(size: 13.5)).foregroundStyle(Theme.muted).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 70)
            }
            if !insideEditor {
                NavigationLink(value: SettingsRoute.devices) {
                    Label("Link devices to your plan", systemImage: "link")
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.top, 6)
            }
            Button { confirmDisconnect = true } label: { Text("Disconnect") }
                .buttonStyle(SecondaryButtonStyle(tint: Theme.red))
                .confirmationDialog("Disconnect Homebridge?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                    Button("Disconnect", role: .destructive) { model.disconnect(service: "homebridge") }
                } message: {
                    Text("Its devices go back to being simulated, here and on your paired computer.")
                }
            Footnote(text: Device.isPad
                ? String(localized: "Connected on this iPad or on your paired computer, it works on both: they share the connection over their encrypted link.", comment: "Home Assistant: “it” is the connection to the server")
                : String(localized: "Connected on this iPhone or on your paired computer, it works on both: they share the connection over their encrypted link.", comment: "Home Assistant: “it” is the connection to the server"))
        }
        .transition(.opacity)
    }

    private var serverLine: String {
        let info = model.homebridgeInfo
        let user = (info["user"] as? String).flatMap { $0.isEmpty ? nil : String(localized: "signed in as \($0)", comment: "Homebridge: after the server's address; the placeholder is the user name") }
        return [info["url"] as? String,
                (info["version"] as? String).flatMap { $0.isEmpty ? nil : String(localized: "version \($0)", comment: "Home Assistant: the server's version, after its address") },
                user]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// Connects this iPhone to a Roborock account: the email of the Roborock app's account, then
/// the code Roborock emails to it. The paired Mac gets the connection too.
struct RoborockView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.insideEditor) private var insideEditor
    @State private var email = ""
    @State private var code = ""
    /// The address the last code went to: the code field shows while the email still matches it.
    @State private var sentTo: String?
    @State private var busy = false
    @State private var problem: String?
    @State private var confirmDisconnect = false
    @FocusState private var focus: Field?

    private enum Field { case email, code }

    private var connectedName: String? { model.roborockNeedsSignIn ? nil : model.roborockName }
    private var address: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var codeSent: Bool { sentTo != nil && sentTo == address }

    var body: some View {
        ScrollView {
            VStack(spacing: 26) {
                if let name = connectedName {
                    connected(name)
                } else {
                    if model.roborockNeedsSignIn {
                        ProblemLabel(text: String(localized: "Roborock ended the session. Sign in again to keep controlling your robots."))
                    }
                    form
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .readableWidth()
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: connectedName)
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: codeSent)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .navigationTitle("Roborock")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.background, for: .navigationBar)
        .task {
            if model.roborockNeedsSignIn, email.isEmpty { email = model.roborockInfo["email"] as? String ?? "" }
        }
    }

    // MARK: - Not connected

    private var form: some View {
        VStack(spacing: 10) {
            SectionTitle("Sign in")
            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 14) {
                    InputField(title: String(localized: "Email", comment: "Roborock: label of the field for the email of the Roborock account"), text: $email,
                               prompt: "you@example.com", focused: focus == .email) {
                        TextField("", text: $email)
                            .keyboardType(.emailAddress)
                            .textContentType(.emailAddress)
                            .focused($focus, equals: .email)
                            .submitLabel(.send)
                            .onSubmit(sendCode)
                    }
                    if codeSent {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Roborock emailed a code to \(sentTo ?? ""). It can take a minute; look in the spam folder too.",
                                 comment: "Roborock: after asking for a sign-in code; the placeholder is the email address")
                                .font(.system(size: 14)).foregroundStyle(Theme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                            InputField(title: String(localized: "Code", comment: "Roborock: label of the field for the code Roborock emailed"), text: $code,
                                       prompt: "123456", focused: focus == .code) {
                                TextField("", text: $code)
                                    .keyboardType(.numberPad)
                                    .textContentType(.oneTimeCode)
                                    .focused($focus, equals: .code)
                            }
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
            if let problem {
                ProblemLabel(text: problem)
            }
            if codeSent {
                Button(action: connect) {
                    if busy { ProgressView().tint(.white) } else { Text("Connect") }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!canConnect)
                .padding(.top, 4)
                Button(action: sendCode) { Text("Send a new code") }
                    .buttonStyle(SecondaryButtonStyle(tint: Theme.accent))
                    .disabled(!canSend)
            } else {
                Button(action: sendCode) {
                    if busy { ProgressView().tint(.white) } else { Text("Send code") }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!canSend)
                .padding(.top, 4)
            }
            if model.roborockNeedsSignIn {
                disconnectButton
            }

            Card(padding: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Before you connect", systemImage: "questionmark.circle")
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                    Text("Use the email of the account you use in the Roborock app. Roborock emails you a code: no password needed. Accounts made in Mi Home or Xiaomi Home cannot sign in here.")
                        .font(.system(size: 14)).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Robot vacuums of the S, Q and Qrevo lines can be controlled; newer models (Q10, the new Q7, Dyad, Zeo) are listed but not supported yet.")
                        .font(.system(size: 14)).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Footnote(text: Device.isPad
                ? String(localized: "The session stays on this iPad, in the Keychain, and goes to the computer you paired, over your encrypted link.")
                : String(localized: "The session stays on this iPhone, in the Keychain, and goes to the computer you paired, over your encrypted link."))
        }
    }

    private var canSend: Bool { !busy && address.contains("@") && address.count > 3 }
    private var canConnect: Bool { !busy && codeSent && code.filter(\.isNumber).count >= 6 }

    private func sendCode() {
        guard canSend else { return }
        focus = nil
        busy = true
        problem = nil
        let to = address
        Task {
            defer { busy = false }
            do {
                try await model.requestRoborockCode(email: to)
                sentTo = to
                code = ""
                focus = .code
            } catch {
                problem = error.localizedDescription
                Haptics.shared.play("error")
            }
        }
    }

    private func connect() {
        guard canConnect else { return }
        focus = nil
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do {
                try await model.connectRoborock(email: address, code: code.filter(\.isNumber))
                code = ""
                sentTo = nil
            } catch {
                problem = error.localizedDescription
                Haptics.shared.play("error")
            }
        }
    }

    // MARK: - Connected

    private func connected(_ name: String) -> some View {
        VStack(spacing: 10) {
            SectionTitle("Account")
            Card {
                HStack(spacing: 14) {
                    IconBadge(symbol: ConnectionLook.symbol("roborock"), tint: ConnectionLook.roborock)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name).font(.system(size: 16.5, weight: .semibold)).foregroundStyle(Theme.text)
                        HStack(spacing: 7) {
                            StatusDot(color: Theme.green)
                            Text(accountLine).font(.system(size: 13.5)).foregroundStyle(Theme.muted).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 70)
            }
            if let error = model.roborockInfo["error"] as? String, !error.isEmpty {
                ProblemLabel(text: error)
            }
            if !insideEditor {
                NavigationLink(value: SettingsRoute.devices) {
                    Label("Link devices to your plan", systemImage: "link")
                }
                .buttonStyle(PrimaryButtonStyle())
                .padding(.top, 6)
            }
            disconnectButton
            Footnote(text: Device.isPad
                ? String(localized: "Connected on this iPad or on your paired computer, it works on both: they share the connection over their encrypted link.", comment: "Home Assistant: “it” is the connection to the server")
                : String(localized: "Connected on this iPhone or on your paired computer, it works on both: they share the connection over their encrypted link.", comment: "Home Assistant: “it” is the connection to the server"))
        }
        .transition(.opacity)
    }

    private var disconnectButton: some View {
        Button { confirmDisconnect = true } label: { Text("Disconnect") }
            .buttonStyle(SecondaryButtonStyle(tint: Theme.red))
            .confirmationDialog("Disconnect Roborock?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                Button("Disconnect", role: .destructive) { model.disconnect(service: "roborock") }
            } message: {
                Text("Its devices go back to being simulated, here and on your paired computer.")
            }
    }

    /// The email (when the nickname is shown above it) and the account's region.
    private var accountLine: String {
        let info = model.roborockInfo
        let email = info["email"] as? String ?? ""
        let nickname = info["nickname"] as? String ?? ""
        let region = (info["region"] as? String).flatMap {
            $0.isEmpty ? nil : String(localized: "region \($0)", comment: "Roborock: after the account's email; the placeholder is a region code like EU or US")
        }
        return [nickname.isEmpty ? nil : email, region].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

// MARK: - Shared pieces

extension EnvironmentValues {
    /// True on the connection screens opened from inside the editor, where the plan is being
    /// edited already (and "Devices" would change it behind the editor's back).
    @Entry var insideEditor = false
}

enum ConnectionLook {
    static let smartLife = Color(red: 1, green: 0.48, blue: 0.24)
    static let homeAssistant = Color(red: 0.09, green: 0.74, blue: 0.95)
    static let hue = Color(red: 0.76, green: 0.55, blue: 1)
    static let homebridge = Color(red: 0.56, green: 0.42, blue: 1)
    static let roborock = Color(red: 0.24, green: 0.78, blue: 0.63)
    static let tv = Color(red: 1.0, green: 0.35, blue: 0.48)
    static let homeKit = Color(red: 1, green: 0.7, blue: 0.25)

    static func tint(_ service: String) -> Color {
        switch service {
        case "smartlife": smartLife
        case "homeassistant": homeAssistant
        case "hue": hue
        case "homebridge": homebridge
        case "roborock": roborock
        default: homeKit
        }
    }

    static func symbol(_ service: String) -> String {
        switch service {
        case "smartlife": "powerplug.fill"
        case "homeassistant": "server.rack"
        case "hue": "lightbulb.led.fill"
        case "homebridge": "point.3.connected.trianglepath.dotted"
        case "roborock": robotVacuum
        default: "homekit"
        }
    }

    static func title(_ service: String) -> String {
        switch service {
        case "smartlife": "Smart Life"
        case "homeassistant": "Home Assistant"
        case "hue": "Philips Hue"
        case "homebridge": "Homebridge"
        case "roborock": "Roborock"
        default: "Apple Home"
        }
    }

    /// A robot vacuum where the system has one (iOS 18), a fan before that.
    static let robotVacuum: String = {
        if #available(iOS 18, *) { return "robotic.vacuum.fill" }
        return "fan.fill"
    }()
}

/// A labelled text field in the style of the Smart Life screen.
struct InputField<Field: View>: View {
    let title: String
    @Binding var text: String
    let prompt: String
    let focused: Bool
    @ViewBuilder var field: Field

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted)
            ZStack(alignment: .leading) {
                if text.isEmpty {
                    Text(prompt).font(.system(size: 17)).foregroundStyle(Theme.faint).allowsHitTesting(false)
                }
                field
                    .font(.system(size: 17))
                    .foregroundStyle(Theme.text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .padding(.horizontal, 14)
            .frame(height: 50)
            .background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(focused ? Theme.accent : Theme.line))
        }
    }
}

struct ProblemLabel: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(Theme.red)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct Footnote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(Theme.faint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .fixedSize(horizontal: false, vertical: true)
    }
}
