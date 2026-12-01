import XCTest
@testable import HouseCore

/// The TV drivers' pure parts: Cast's protobuf messages and framing, what Roku, Samsung, LG and
/// Cast answer read into the panel's words, SSDP answers, discovery's merging and the
/// Wake-on-LAN packet. Nothing here talks to a TV, except the live tests at the end, which run
/// only with `HOUSE_TEST_CAST_HOST` set and only read.
@MainActor
final class TVDriverTests: XCTestCase {
    // MARK: - Cast messages

    func testCastMessageBytes() throws {
        let message = CastMessage(source: "a", destination: "b", namespace: "c", payload: "{}")
        let expected: [UInt8] = [0x08, 0x00, 0x12, 0x01, 0x61, 0x1A, 0x01, 0x62, 0x22, 0x01, 0x63, 0x28, 0x00, 0x32, 0x02, 0x7B, 0x7D]
        XCTAssertEqual([UInt8](message.encoded()), expected)
        XCTAssertEqual([UInt8](message.framed()), [0, 0, 0, UInt8(expected.count)] + expected)
        XCTAssertEqual(try CastMessage.decode(Data(expected)), message)
    }

    func testCastMessageRoundTripAndFraming() throws {
        let long = String(repeating: "x", count: 300) // a length that takes two varint bytes
        let first = CastMessage(source: CastChannel.sender, destination: CastChannel.receiver,
                                namespace: CastChannel.receiverNS, payload: #"{"type":"GET_STATUS","requestId":1,"pad":"\#(long)"}"#)
        let second = CastMessage(source: "receiver-0", destination: "*", namespace: "urn:x-cast:custom", binary: Data([0, 1, 2, 255]))
        XCTAssertEqual(try CastMessage.decode(first.encoded()), first)
        XCTAssertEqual(try CastMessage.decode(second.encoded()), second)

        // Two messages arriving in pieces come out whole, one at a time.
        let stream = first.framed() + second.framed()
        var buffer = Data()
        var out: [CastMessage] = []
        for piece in stride(from: 0, to: stream.count, by: 7) {
            buffer.append(stream[piece..<min(piece + 7, stream.count)])
            while let message = try CastMessage.unframe(&buffer) { out.append(message) }
        }
        XCTAssertEqual(out, [first, second])
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(first.json?["type"] as? String, "GET_STATUS")

        // Fields a newer receiver might add are skipped; nonsense is refused.
        var extended = first.encoded()
        extended.append(contentsOf: [0x40, 0x05, 0x4A, 0x02, 0x68, 0x69]) // field 8 varint, field 9 bytes
        XCTAssertEqual(try CastMessage.decode(extended), first)
        XCTAssertThrowsError(try CastMessage.decode(Data([0x12, 0x09, 0x61])))
        var huge = Data([0x7F, 0, 0, 0])
        XCTAssertThrowsError(try CastMessage.unframe(&huge))
    }

    func testCastReceiverAndMediaStatus() throws {
        let receiver = try XCTUnwrap(TVNet.json(#"""
        {"requestId":1,"status":{"applications":[{"appId":"233637DE","displayName":"YouTube","isIdleScreen":false,
         "namespaces":[{"name":"urn:x-cast:com.google.cast.media"},{"name":"urn:x-cast:com.google.youtube.mdx"}],
         "sessionId":"abc","statusText":"YouTube","transportId":"web-5"}],
         "isActiveInput":true,"isStandBy":false,"volume":{"controlType":"master","level":0.235,"muted":false,"stepInterval":0.01}},
         "type":"RECEIVER_STATUS"}
        """#))
        let (tv, app) = CastTVDriver.receiverState(receiver)
        XCTAssertEqual(tv["on"] as? Bool, true)
        XCTAssertEqual(tv["volume"] as? Int, 24)
        XCTAssertEqual(tv["muted"] as? Bool, false)
        XCTAssertEqual(tv["app"] as? String, "YouTube")
        XCTAssertEqual(tv["appId"] as? String, "233637DE")
        XCTAssertEqual(app, CastTVDriver.App(appId: "233637DE", name: "YouTube", transportId: "web-5", hasMedia: true, isIdle: false))

        let idle = try XCTUnwrap(TVNet.json(#"""
        {"status":{"applications":[{"appId":"E8C28D3C","displayName":"Backdrop","isIdleScreen":true,"namespaces":[]}],
         "isStandBy":true,"volume":{"level":1,"muted":true}},"type":"RECEIVER_STATUS"}
        """#))
        let (idleTV, idleApp) = CastTVDriver.receiverState(idle)
        XCTAssertEqual(idleTV["on"] as? Bool, false)
        XCTAssertEqual(idleTV["volume"] as? Int, 100)
        XCTAssertNil(idleTV["app"])
        XCTAssertEqual(idleApp?.isIdle, true)
        XCTAssertNil(CastTVDriver.receiverState(["status": [:] as [String: Any]]).app)

        let media = try XCTUnwrap(TVNet.json(#"""
        {"type":"MEDIA_STATUS","requestId":2,"status":[{"mediaSessionId":7,"playerState":"PAUSED",
         "media":{"contentId":"x","metadata":{"metadataType":0,"title":"Big Buck Bunny"}}}]}
        """#))
        XCTAssertEqual(CastTVDriver.mediaState(media), CastTVDriver.Media(playing: "paused", title: "Big Buck Bunny", sessionId: 7))
        let buffering = ["status": [["mediaSessionId": 1, "playerState": "BUFFERING"]]]
        XCTAssertEqual(CastTVDriver.mediaState(buffering)?.playing, "playing")
        XCTAssertNil(CastTVDriver.mediaState(["status": [] as [Any]]))
    }

    func testCastEurekaInfo() throws {
        // The TCL Google TV leaves device_info out; a Chromecast has it.
        let tcl = Data(#"{"build_version":"401234","name":"Living Room TV","ssdp_udn":"0f1e2d3c"}"#.utf8)
        let info = try XCTUnwrap(CastTVDriver.eureka(tcl))
        XCTAssertEqual(info.name, "Living Room TV")
        XCTAssertNil(info.model)
        let chromecast = Data(#"{"name":"Living Room","device_info":{"manufacturer":"Google Inc.","model_name":"Chromecast"}}"#.utf8)
        XCTAssertEqual(CastTVDriver.eureka(chromecast)?.model, "Chromecast")
        XCTAssertEqual(CastTVDriver.eureka(chromecast)?.maker, "Google Inc.")
        XCTAssertNil(CastTVDriver.eureka(Data("<html>".utf8)))
    }

    // MARK: - Roku

    func testRokuAnswers() throws {
        let info = Data("""
        <?xml version="1.0" encoding="UTF-8" ?>
        <device-info>
            <udn>29380007-0800-1025-80a4-d83154332d7e</udn>
            <vendor-name>TCL</vendor-name>
            <model-name>4K TCL Roku TV</model-name>
            <friendly-device-name>Bedroom TV</friendly-device-name>
            <user-device-name>Bedroom TV</user-device-name>
            <is-tv>true</is-tv>
            <power-mode>DisplayOff</power-mode>
            <wifi-mac>d8:31:34:33:2d:7e</wifi-mac>
            <ethernet-mac>00:00:00:00:00:00</ethernet-mac>
        </device-info>
        """.utf8)
        let device = try XCTUnwrap(RokuTVDriver.deviceInfo(info))
        XCTAssertEqual(device["power-mode"], "DisplayOff")
        XCTAssertEqual(device["vendor-name"], "TCL")
        XCTAssertEqual(RokuTVDriver.name(device), "Bedroom TV")
        XCTAssertNil(RokuTVDriver.deviceInfo(Data("<root><device/></root>".utf8)))

        let active = Data(#"<active-app><app id="12" type="appl" version="4.2.81179053">Netflix</app></active-app>"#.utf8)
        XCTAssertEqual(RokuTVDriver.activeApp(active)?.id, "12")
        XCTAssertEqual(RokuTVDriver.activeApp(active)?.name, "Netflix")
        let home = Data("<active-app><app>Roku</app></active-app>".utf8)
        XCTAssertNil(RokuTVDriver.activeApp(home)?.id)

        let apps = RokuTVDriver.apps(Data("""
        <apps>
            <app id="tvinput.hdmi1" type="tvin" version="1.0.0">HDMI 1</app>
            <app id="12" type="appl" version="4.2">Netflix</app>
            <app id="837" type="appl" version="2.0">YouTube &amp; Kids</app>
        </apps>
        """.utf8))
        XCTAssertEqual(apps.map(\.id), ["tvinput.hdmi1", "12", "837"])
        XCTAssertEqual(apps.map(\.type), ["tvin", "appl", "appl"])
        XCTAssertEqual(apps[2].name, "YouTube & Kids")

        let player = Data(#"<player error="false" state="pause"><plugin id="12" name="Netflix"/><position>1200 ms</position></player>"#.utf8)
        XCTAssertEqual(RokuTVDriver.playing(player), "paused")
        XCTAssertEqual(RokuTVDriver.playing(Data(#"<player error="false" state="play"/>"#.utf8)), "playing")
        XCTAssertEqual(RokuTVDriver.playing(Data(#"<player error="false" state="close"/>"#.utf8)), "idle")
        XCTAssertEqual(RokuTVDriver.pathPart("a b/ü"), "a%20b%2F%C3%BC")
    }

    func testXMLValuesDropNamespaces() {
        let soap = Data("""
        <?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>
        <u:GetVolumeResponse xmlns:u="urn:schemas-upnp-org:service:RenderingControl:1"><CurrentVolume>17</CurrentVolume>
        </u:GetVolumeResponse></s:Body></s:Envelope>
        """.utf8)
        XCTAssertEqual(TVXML.values(soap)["CurrentVolume"], "17")
        XCTAssertNil(TVXML.elements(Data("<open>".utf8)))
    }

    // MARK: - Samsung

    func testSamsungKeysCoverThePanel() throws {
        for key in TVVocabulary.keys {
            let code = try XCTUnwrap(SamsungTVDriver.keyCodes[key], "no Samsung key for \(key)")
            XCTAssertTrue(code.hasPrefix("KEY_"))
        }
        XCTAssertEqual(SamsungTVDriver.keyCodes["ok"], "KEY_ENTER")
        XCTAssertEqual(SamsungTVDriver.keyCodes["back"], "KEY_RETURN")
        XCTAssertEqual(SamsungTVDriver.keyCodes["volumeUp"], "KEY_VOLUP")
        XCTAssertEqual(SamsungTVDriver.keyCodes["channelUp"], "KEY_CHUP")
        XCTAssertEqual(SamsungTVDriver.keyCodes["input"], "KEY_SOURCE")
        XCTAssertEqual(SamsungTVDriver.keyCodes["7"], "KEY_7")

        let message = try XCTUnwrap(TVNet.json(SamsungTVDriver.keyMessage("KEY_HOME")))
        XCTAssertEqual(message["method"] as? String, "ms.remote.control")
        let params = try XCTUnwrap(message["params"] as? [String: String])
        XCTAssertEqual(params, ["Cmd": "Click", "DataOfCmd": "KEY_HOME", "Option": "false", "TypeOfRemote": "SendRemoteKey"])
        let text = try XCTUnwrap(TVNet.json(SamsungTVDriver.textMessage("hi"))?["params"] as? [String: String])
        XCTAssertEqual(text["Cmd"], "aGk=")
        XCTAssertEqual(text["TypeOfRemote"], "SendInputString")
        XCTAssertTrue(SamsungTVDriver.apps.contains { $0["id"] == "111299001912" && $0["name"] == "YouTube" })
    }

    func testSamsungSocketAndEvents() throws {
        let urls = SamsungTVDriver.socketURLs(host: "192.168.1.20", token: "12345678")
        XCTAssertEqual(urls.map(\.absoluteString), [
            "wss://192.168.1.20:8002/api/v2/channels/samsung.remote.control?name=SG91c2UgQ29udHJvbA==&token=12345678",
            "ws://192.168.1.20:8001/api/v2/channels/samsung.remote.control?name=SG91c2UgQ29udHJvbA==",
        ])
        XCTAssertFalse(SamsungTVDriver.socketURLs(host: "tv", token: nil)[0].absoluteString.contains("token"))

        let connect = try XCTUnwrap(TVNet.json(#"{"data":{"clients":[],"id":"x","token":"87654321"},"event":"ms.channel.connect"}"#))
        XCTAssertEqual(SamsungTVDriver.event(connect), .connected(token: "87654321"))
        XCTAssertEqual(SamsungTVDriver.event(["event": "ms.channel.connect", "data": ["id": "x"]]), .connected(token: nil))
        XCTAssertEqual(SamsungTVDriver.event(["event": "ms.channel.connect", "data": ["token": 42]]), .connected(token: "42"))
        XCTAssertEqual(SamsungTVDriver.event(["event": "ms.channel.unauthorized"]), .refused)
        XCTAssertEqual(SamsungTVDriver.event(["event": "ms.channel.timeOut"]), .timedOut)
        XCTAssertEqual(SamsungTVDriver.event(["event": "ed.edenTV.update"]), .other)
    }

    func testSamsungDeviceInfo() throws {
        let data = Data(#"""
        {"device":{"FrameTVSupport":"false","OS":"Tizen","PowerState":"standby","TokenAuthSupport":"true",
         "modelName":"QE55Q60TAU","name":"[TV] Samsung Q60 Series (55)","type":"Samsung SmartTV","wifiMac":"70:2A:D5:12:34:56"},
         "name":"[TV] Samsung Q60 Series (55)","type":"Samsung SmartTV","version":"2.0.25"}
        """#.utf8)
        XCTAssertEqual(SamsungTVDriver.info(data), SamsungTVDriver.Info(name: "Samsung Q60 Series (55)", model: "QE55Q60TAU",
                                                                         mac: "70:2A:D5:12:34:56", power: "standby"))
        let old = Data(#"{"device":{"type":"Samsung SmartTV","name":"TV","modelName":"UE40","wifiMac":"none"}}"#.utf8)
        XCTAssertEqual(SamsungTVDriver.info(old)?.power, nil)
        XCTAssertNil(SamsungTVDriver.info(old)?.mac)
        XCTAssertNil(SamsungTVDriver.info(Data(#"{"device":{"type":"Speaker"}}"#.utf8)))

        let soap = String(decoding: SamsungTVDriver.soap("SetVolume", "<Channel>Master</Channel><DesiredVolume>12</DesiredVolume>"), as: UTF8.self)
        XCTAssertTrue(soap.contains(#"<u:SetVolume xmlns:u="urn:schemas-upnp-org:service:RenderingControl:1"><InstanceID>0</InstanceID><Channel>Master</Channel><DesiredVolume>12</DesiredVolume></u:SetVolume>"#))
        XCTAssertNotNil(TVXML.elements(Data(soap.utf8)))
    }

    // MARK: - LG

    func testLGVolumeShapes() {
        let newer: [String: Any] = ["returnValue": true, "callerId": "secondscreen.client",
                                    "volumeStatus": ["activeStatus": true, "maxVolume": 100, "muteStatus": true, "volume": 14,
                                                     "soundOutput": "tv_speaker"] as [String: Any]]
        XCTAssertEqual(LGTVDriver.volume(newer).volume, 14)
        XCTAssertEqual(LGTVDriver.volume(newer).muted, true)
        let older: [String: Any] = ["returnValue": true, "scenario": "mastervolume_tv_speaker", "volume": 9, "muted": false]
        XCTAssertEqual(LGTVDriver.volume(older).volume, 9)
        XCTAssertEqual(LGTVDriver.volume(older).muted, false)
        XCTAssertNil(LGTVDriver.volume(["returnValue": true]).volume)
    }

    func testLGAnswers() throws {
        XCTAssertTrue(LGTVDriver.isOn(powerState: "Active"))
        XCTAssertTrue(LGTVDriver.isOn(powerState: "Screen Off"))
        XCTAssertFalse(LGTVDriver.isOn(powerState: "Active Standby"))
        XCTAssertFalse(LGTVDriver.isOn(powerState: "Suspend"))

        let info: [String: Any] = ["wiredInfo": ["macAddress": "a8:23:fe:00:00:01", "state": "disconnected"],
                                   "wifiInfo": ["macAddress": "a8:23:fe:00:00:02", "state": "connected"]]
        XCTAssertEqual(LGTVDriver.macAddress(info), "a8:23:fe:00:00:02")
        XCTAssertEqual(LGTVDriver.macAddress(["wiredInfo": ["macAddress": "a8:23:fe:00:00:01"]]), "a8:23:fe:00:00:01")
        XCTAssertNil(LGTVDriver.macAddress([:]))

        let points = LGTVDriver.launchPoints(["launchPoints": [["id": "netflix", "title": "Netflix"], ["id": "youtube.leanback.v4"], ["title": "no id"]]])
        XCTAssertEqual(points, [["id": "netflix", "name": "Netflix"], ["id": "youtube.leanback.v4", "name": "YouTube"]])
        let inputs = LGTVDriver.inputs(["devices": [["id": "HDMI_1", "label": "PlayStation", "appId": "com.webos.app.hdmi1"]]])
        XCTAssertEqual(inputs.first?.id, "HDMI_1")
        XCTAssertEqual(inputs.first?.name, "PlayStation")
        XCTAssertEqual(inputs.first?.appId, "com.webos.app.hdmi1")

        XCTAssertThrowsError(try LGConnection.payload(["type": "error", "error": "401 insufficient permissions"]))
        XCTAssertThrowsError(try LGConnection.payload(["type": "response", "payload": ["returnValue": false]]))
        XCTAssertEqual(try LGConnection.payload(["type": "response", "payload": ["appId": "netflix"]])["appId"] as? String, "netflix")

        XCTAssertEqual(LGTVDriver.buttonMessage("UP"), "type:button\nname:UP\n\n")
        for key in LGTVDriver.keys { XCTAssertTrue(TVVocabulary.keys.contains(key)) }
        XCTAssertTrue(LGTVDriver.keys.contains("ok"))
        XCTAssertTrue(LGTVDriver.keys.contains("channelUp"))
    }

    func testLGRegistration() throws {
        let signed = LGTVDriver.registration(clientKey: "abc", signed: true)
        XCTAssertEqual(signed["client-key"] as? String, "abc")
        XCTAssertEqual(signed["pairingType"] as? String, "PROMPT")
        let manifest = try XCTUnwrap(signed["manifest"] as? [String: Any])
        let signature = try XCTUnwrap((manifest["signatures"] as? [[String: Any]])?.first?["signature"] as? String)
        XCTAssertTrue(signature.hasPrefix("eyJhbGdvcml0aG0iOiJSU0EtU0hBMjU2Ii"))
        XCTAssertTrue(signature.hasSuffix("oa7NQnAtw=="))
        XCTAssertEqual((manifest["signed"] as? [String: Any])?["serial"] as? String, "2f930e2d2cfe083771f68e4fe7bb07")
        // It has to be valid JSON to go over the socket.
        XCTAssertNotNil(TVNet.json(TVNet.text(signed)))

        let unsigned = LGTVDriver.registration(clientKey: nil, signed: false)
        XCTAssertNil(unsigned["client-key"])
        let plain = try XCTUnwrap(unsigned["manifest"] as? [String: Any])
        XCTAssertNil(plain["signatures"])
        XCTAssertNil(plain["signed"])
        let permissions = try XCTUnwrap(plain["permissions"] as? [String])
        XCTAssertTrue(permissions.contains("READ_LGE_SDX"))
        XCTAssertTrue(permissions.contains("CONTROL_AUDIO"))
        XCTAssertEqual(permissions.count, Set(permissions).count)
    }

    // MARK: - Discovery

    func testSSDPAnswers() throws {
        let roku = "HTTP/1.1 200 OK\r\nCache-Control: max-age=3600\r\nST: roku:ecp\r\nLocation: http://192.168.1.134:8060/\r\nUSN: uuid:roku:ecp:P0A070000007\r\n\r\n"
        XCTAssertEqual(SSDP.parse(roku), SSDP.Answer(kind: "roku", host: "192.168.1.134", port: 8060, headers: [
            "cache-control": "max-age=3600", "st": "roku:ecp", "location": "http://192.168.1.134:8060/", "usn": "uuid:roku:ecp:P0A070000007",
        ]))
        let lg = "HTTP/1.1 200 OK\r\nLOCATION: http://192.168.1.50:1785/\r\nST: urn:lge-com:service:webos-second-screen:1\r\nDLNADeviceName.lge.com: LG%20webOS%20TV%20UN7300\r\n\r\n"
        let answer = try XCTUnwrap(SSDP.parse(lg))
        XCTAssertEqual(answer.kind, "lg")
        XCTAssertEqual(answer.host, "192.168.1.50")
        XCTAssertEqual(answer.headers["dlnadevicename.lge.com"]?.removingPercentEncoding, "LG webOS TV UN7300")
        let samsung = "HTTP/1.1 200 OK\r\nST: urn:samsung.com:device:RemoteControlReceiver:1\r\nLOCATION: http://192.168.1.20:7676/rcr/\r\n\r\n"
        XCTAssertEqual(SSDP.parse(samsung)?.kind, "samsung")
        XCTAssertNil(SSDP.parse("HTTP/1.1 200 OK\r\nST: upnp:rootdevice\r\nLOCATION: http://192.168.1.1/\r\n\r\n"))
        XCTAssertNil(SSDP.parse("NOTIFY * HTTP/1.1\r\nNT: roku:ecp\r\n\r\n"))
        XCTAssertTrue(SSDP.request("roku:ecp").hasPrefix("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\n"))
        XCTAssertTrue(SSDP.request("roku:ecp").hasSuffix("ST: roku:ecp\r\n\r\n"))
    }

    func testMergeFoldsCastIntoItsTV() {
        let found = [
            FoundTV(kind: "androidtv", name: "Living Room TV", host: "192.168.1.241", port: 6466),
            FoundTV(kind: "cast", name: "Living Room TV", host: "192.168.1.241", port: 8009, model: "Smart TV Pro"),
            FoundTV(kind: "androidtv", name: "Bedroom", host: "192.168.1.50", port: 6466),
            FoundTV(kind: "cast", name: "Bedroom", host: "192.168.1.51", port: 8009),
            FoundTV(kind: "cast", name: "Kitchen speaker", host: "192.168.1.60", port: 8009),
            FoundTV(kind: "samsung", name: "Samsung TV", host: "192.168.1.70", maker: "Samsung"),
            FoundTV(kind: "samsung", name: "Living Room Q60", host: "192.168.1.70", model: "QE55"),
        ]
        let merged = TVDiscovery.merge(found)
        XCTAssertEqual(merged.map(\.kind), ["androidtv", "cast", "samsung", "androidtv"])
        XCTAssertEqual(merged[0].name, "Bedroom")
        XCTAssertEqual(merged[0].castHost, "192.168.1.51")
        XCTAssertEqual(merged[1].name, "Kitchen speaker")
        XCTAssertEqual(merged[2].name, "Living Room Q60")
        XCTAssertEqual(merged[2].model, "QE55")
        XCTAssertEqual(merged[2].maker, "Samsung")
        XCTAssertEqual(merged[3].castHost, "192.168.1.241")
        XCTAssertEqual(merged[3].model, "Smart TV Pro")
    }

    func testAirPlayManufacturers() {
        XCTAssertEqual(TVDiscovery.airPlayKind("Samsung"), "samsung")
        XCTAssertEqual(TVDiscovery.airPlayKind("LG Electronics"), "lg")
        XCTAssertEqual(TVDiscovery.airPlayKind("LG"), "lg")
        XCTAssertEqual(TVDiscovery.airPlayKind("Roku"), "roku")
        XCTAssertNil(TVDiscovery.airPlayKind("TCL"))
        XCTAssertNil(TVDiscovery.airPlayKind("Apple Inc."))
        XCTAssertNil(TVDiscovery.airPlayKind("Bang & Olufsen"))
        XCTAssertNil(TVDiscovery.airPlayKind(""))
    }

    // MARK: - Wake-on-LAN

    func testWakeOnLANPacket() throws {
        let packet = try XCTUnwrap(WakeOnLAN.packet(mac: "70:2A:D5:12:34:5f"))
        XCTAssertEqual(packet.count, 102)
        XCTAssertEqual([UInt8](packet.prefix(6)), [UInt8](repeating: 0xFF, count: 6))
        for i in 0..<16 {
            XCTAssertEqual([UInt8](packet[(6 + i * 6)..<(12 + i * 6)]), [0x70, 0x2A, 0xD5, 0x12, 0x34, 0x5F])
        }
        XCTAssertEqual(WakeOnLAN.packet(mac: "70-2a-d5-12-34-5f"), packet)
        XCTAssertEqual(WakeOnLAN.packet(mac: "702ad512345f"), packet)
        XCTAssertNil(WakeOnLAN.packet(mac: "70:2a:d5"))
        XCTAssertNil(WakeOnLAN.packet(mac: "none"))
        XCTAssertEqual(WakeOnLAN.broadcast(near: "192.168.1.241"), "192.168.1.255")
        XCTAssertNil(WakeOnLAN.broadcast(near: "tv.local"))
        XCTAssertNil(WakeOnLAN.broadcast(near: nil))
    }

    // MARK: - Live (read only)

    /// Reads a real Cast receiver: `HOUSE_TEST_CAST_HOST=192.168.1.241 swift test --filter TVDriverTests`.
    /// It only asks (eureka_info, receiver and media GET_STATUS); it changes nothing on the TV.
    func testLiveCastRead() async throws {
        guard let host = ProcessInfo.processInfo.environment["HOUSE_TEST_CAST_HOST"] else { throw XCTSkip("no Cast host") }
        let record = try await CastTVDriver.probe(TVRecord(id: "live", name: "Google Cast", kind: "cast", host: host))
        print("Cast probe:", record.name, record.model ?? "-", record.maker ?? "-")
        let driver = CastTVDriver(record: record)
        defer { driver.close() }
        let reading = try await driver.read()
        print("Cast reading:", reading.tv ?? [:])
        print("Cast features:", reading.tvFeatures ?? [:])
        XCTAssertNotNil(reading.tv?["on"])
        // A second read goes over the connection kept open.
        let again = try await driver.read()
        XCTAssertEqual(again.tv?["volume"] as? Int, reading.tv?["volume"] as? Int)
        let castHost = await TVDiscovery.castHost(near: host)
        XCTAssertEqual(castHost, host)
    }

    func testLiveDiscovery() async throws {
        guard let host = ProcessInfo.processInfo.environment["HOUSE_TEST_CAST_HOST"] else { throw XCTSkip("no Cast host") }
        let started = Date()
        let found = await TVDiscovery.scan()
        print("Scan took \(String(format: "%.1f", Date().timeIntervalSince(started))) s:")
        for tv in found { print("  ", tv.dictionary) }
        XCTAssertTrue(found.contains { $0.host == host || $0.castHost == host })
        let kind = try await TVDiscovery.probe(host)
        print("Probe of \(host):", kind)
    }
}
