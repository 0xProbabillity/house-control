import Foundation
import HouseCore

/// TVs (and set-top boxes, TV boxes, projectors, amplifiers) driven by a Smart Life IR blaster.
///
/// Two kinds of remote end up here:
///  - a remote from Tuya's library (`infrared_tv` and friends): the blaster's cloud knows the
///    brand's codes, and each key is a command whose code and value are the key's name
///    (`Power`, `Volume+`, `Channel-`, `OK`…), plus `C` for a channel number;
///  - a remote whose keys were learned (`infrared_diy`): its keys are no commands at all, so
///    each one is a Tap-to-Run scene in Smart Life that the plan's link names
///    (`tuya.keys: {"power": sceneId, …}` with `tuya.homeId`). Scenes also add keys to a
///    library remote.
///
/// Infrared goes one way: the TV never says whether it is on or how loud it is. The panel
/// keeps its own idea of that, and this remembers what it last switched, so a toggling
/// `Power` key is only pressed when the TV is thought to be in the other state.
@MainActor
final class InfraredTV {
    /// Seconds between two key presses of the same remote (the blaster needs a breath).
    var spacing: TimeInterval = 0.35
    /// How long digits wait for the next one before the channel number is sent.
    var digitPause: TimeInterval = 1.4
    private var lastKey: [String: Date] = [:]
    private var believedOn: [String: Bool] = [:]
    private var digits: [String: (number: String, task: Task<Void, Never>)] = [:]

    struct Press {
        /// A command for the remote itself, or a scene to run.
        enum Action { case command([String: Any]), scene(homeId: String, sceneId: String) }
        let key: String
        let action: Action
    }

    /// Carries out the panel's change (`on`, `muted`, or an action: `key`) on the remote.
    /// `send` sends one command, `trigger` runs one scene.
    func apply(patch: [String: Any], state: [String: Any], link: [String: Any], codes: Set<String>, to deviceId: String,
               send: @escaping ([String: Any]) async throws -> Void,
               trigger: @escaping (String, String) async throws -> Void,
               note: @escaping (String) -> Void) async throws {
        var presses: [Press] = []
        let plan = TuyaMapper.InfraredTVKeys(codes: codes, link: link)
        if let on = patch["on"] as? Bool {
            if let discrete = plan.press(on ? "powerOn" : "powerOff") {
                presses.append(discrete)
            } else if (believedOn[deviceId] ?? !on) != on, let toggle = plan.press("power") {
                presses.append(toggle)
            } else if plan.press("power") == nil {
                throw CommandRejection(message: "This remote has no power key", fields: ["on"])
            }
            believedOn[deviceId] = on
        }
        if patch["muted"] != nil {
            guard let mute = plan.press("mute") else { throw CommandRejection(message: "This remote has no mute key", fields: ["muted"]) }
            presses.append(mute)
        }
        if let key = patch["key"] as? String {
            if key.count == 1, key.first?.isNumber == true, plan.press(key) == nil, plan.hasChannelNumber {
                typeDigit(key, deviceId: deviceId, send: send, note: note)
                return
            }
            if key == "power" { believedOn[deviceId] = !(believedOn[deviceId] ?? (state["on"] as? Bool ?? false)) }
            guard let press = plan.press(key) else {
                throw CommandRejection(message: "This remote has no “\(key)” key", fields: [])
            }
            presses.append(press)
        }
        for press in presses { try await run(press, deviceId: deviceId, send: send, trigger: trigger, note: note) }
    }

    private func run(_ press: Press, deviceId: String, send: ([String: Any]) async throws -> Void,
                     trigger: (String, String) async throws -> Void, note: (String) -> Void) async throws {
        if let last = lastKey[deviceId] {
            let wait = spacing - Date().timeIntervalSince(last)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        }
        defer { lastKey[deviceId] = Date() }
        switch press.action {
        case .command(let command):
            do { try await send(command) } catch {
                if tuyaCode(of: error) == "2008" {
                    throw CommandRejection(message: "this remote has no infrared code for “\(press.key)” (Tuya code 2008)", fields: [])
                }
                throw error
            }
        case .scene(let homeId, let sceneId):
            try await trigger(homeId, sceneId)
            note("IR \(press.key) via Smart Life scene → ok")
        }
    }

    /// Digits of a channel number go out together, as `C`, once the typing pauses.
    private func typeDigit(_ digit: String, deviceId: String, send: @escaping ([String: Any]) async throws -> Void,
                           note: @escaping (String) -> Void) {
        let number = String(((digits[deviceId]?.number ?? "") + digit).suffix(3))
        digits[deviceId]?.task.cancel()
        let pause = digitPause
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.digits[deviceId] = nil
            guard let channel = Int(number), channel > 0 else { return }
            do { try await send(["code": "C", "value": channel]) } catch { note("channel \(channel) → \(error.localizedDescription)") }
        }
        digits[deviceId] = (number, task)
    }
}

extension TuyaMapper {
    /// Smart Life categories of IR remotes that are shown as TVs.
    static let infraredTVCategories: Set<String> = [
        "infrared_tv", "infrared_stb", "infrared_box", "infrared_tv_box", "infrared_projector", "infrared_amplifier", "infrared_av",
    ]

    /// The remote's key names (as Tuya's IR library spells them) for each key of the app's
    /// vocabulary, most likely first. Compared without case, spaces, `_` or `/`.
    static let infraredTVNames: [String: [String]] = [
        "power": ["Power", "PowerToggle", "OnOff"],
        "powerOn": ["PowerOn"], "powerOff": ["PowerOff"],
        "volumeUp": ["Volume+", "Vol+", "VolumeUp", "VolUp"],
        "volumeDown": ["Volume-", "Vol-", "VolumeDown", "VolDown"],
        "mute": ["Mute", "Silence"],
        "channelUp": ["Channel+", "Ch+", "ChannelUp", "ChUp", "Program+"],
        "channelDown": ["Channel-", "Ch-", "ChannelDown", "ChDown", "Program-"],
        "up": ["Up"], "down": ["Down"], "left": ["Left"], "right": ["Right"],
        "ok": ["OK", "Enter", "Confirm", "Select"],
        "back": ["Back", "Return", "Exit"],
        "home": ["Home"], "menu": ["Menu"],
        "info": ["Info", "Display"], "guide": ["Guide", "EPG"],
        "settings": ["Settings", "Setting", "Setup"],
        "input": ["Input", "Source", "Signal", "TV/AV", "AV/TV", "AV"],
        "playpause": ["PlayPause", "Play/Pause"], "play": ["Play"], "pause": ["Pause"], "stop": ["Stop"],
        "next": ["Next"], "previous": ["Previous", "Prev"],
        "rewind": ["Rewind", "Backward", "FastBack"], "forward": ["Forward", "FastForward", "FF"],
    ]

    private static func squash(_ s: String) -> String {
        s.lowercased().filter { !" _/".contains($0) }
    }

    /// What one IR TV remote can do: its library keys (`codes`; a key's command value is its
    /// name) and the scenes its link adds.
    struct InfraredTVKeys {
        private var commands: [String: [String: Any]] = [:]
        private var scenes: [String: (String, String)] = [:]
        let hasChannelNumber: Bool

        init(codes: Set<String>, link: [String: Any]) {
            let byName = Dictionary(codes.map { (TuyaMapper.squash($0), $0) }, uniquingKeysWith: { a, _ in a })
            func command(_ code: String) -> [String: Any] { ["code": code, "value": code] }
            for (key, names) in TuyaMapper.infraredTVNames {
                if let code = names.lazy.compactMap({ byName[TuyaMapper.squash($0)] }).first { commands[key] = command(code) }
            }
            for digit in 0...9 {
                let names = ["\(digit)", "Num\(digit)", "Digit\(digit)", "Key\(digit)"]
                if let code = names.lazy.compactMap({ byName[TuyaMapper.squash($0)] }).first { commands["\(digit)"] = command(code) }
            }
            hasChannelNumber = codes.contains("C")
            let homeId = link["homeId"] as? String ?? ""
            for (key, value) in link["keys"] as? [String: Any] ?? [:] {
                guard let sceneId = value as? String, !sceneId.isEmpty, !homeId.isEmpty else { continue }
                scenes[key] = (homeId, sceneId)
            }
        }

        /// A learned key wins over the library's: someone linked it on purpose.
        func press(_ key: String) -> InfraredTV.Press? {
            if let (home, scene) = scenes[key] { return .init(key: key, action: .scene(homeId: home, sceneId: scene)) }
            if let command = commands[key] { return .init(key: key, action: .command(command)) }
            return nil
        }

        /// The panel's features for this remote (see `TVService`): keys only, never a level.
        var features: [String: Any] {
            var keys = TVVocabulary.keys.filter { press($0) != nil }
            if hasChannelNumber { keys += (0...9).map(String.init).filter { !keys.contains($0) } }
            let power = press("power") != nil || press("powerOn") != nil || press("powerOff") != nil
            if power, !keys.contains("power") { keys.append("power") }
            return [
                "power": power,
                "volume": press("volumeUp") != nil || press("volumeDown") != nil ? "steps" : "none",
                "mute": press("mute") != nil,
                "keys": keys, "apps": [], "sources": [], "text": false,
                // Nothing comes back over infrared: what the panel shows is its own guess.
                "estimated": true,
            ]
        }
    }
}
