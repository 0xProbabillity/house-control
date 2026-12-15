import Foundation
import Network

/// A TV found on the local network, before it is paired.
public struct FoundTV: Equatable {
    public var kind: String
    public var name: String
    public var host: String
    public var port: Int?
    public var model: String?
    public var maker: String?
    public var castHost: String?
    public var companionPort: Int?

    public init(kind: String, name: String, host: String, port: Int? = nil, model: String? = nil,
                maker: String? = nil, castHost: String? = nil, companionPort: Int? = nil) {
        self.kind = kind
        self.name = name
        self.host = host
        self.port = port
        self.model = model
        self.maker = maker
        self.castHost = castHost
        self.companionPort = companionPort
    }

    public var dictionary: [String: Any] {
        var d: [String: Any] = ["kind": kind, "name": name, "host": host, "title": TVService.kindTitle(kind)]
        if let port { d["port"] = port }
        if let model { d["model"] = model }
        if let maker { d["maker"] = maker }
        if let castHost { d["castHost"] = castHost }
        if let companionPort { d["companionPort"] = companionPort }
        return d
    }
}

/// Finds TVs on the local network: Bonjour for Android TV, Google Cast and the TVs that speak
/// AirPlay (Samsung, LG and Roku TVs announce themselves that way too), and SSDP for Samsung,
/// LG and Roku, which is where they have always answered. A TV that both speaks Android TV and
/// carries a Cast receiver is listed once, with its Cast address alongside.
enum TVDiscovery {
    /// How long each way of looking listens; they all run at the same time.
    static let listen = 2.0

    static func scan() async -> [FoundTV] {
        async let androidTVs = bonjour("_androidtvremote2._tcp", seconds: listen)
        async let casts = bonjour("_googlecast._tcp", seconds: listen)
        // AirPlay receivers made by a TV maker we speak to, plus Apple TVs (not HomePods or Macs).
        async let airplays = bonjour("_airplay._tcp", seconds: listen) { airPlayKind(txt: $0) != nil }
        async let companions = bonjour("_companion-link._tcp", seconds: listen) { AppleTVInfo.isAppleTVModel($0["rpmd"]) }
        async let answers = SSDP.search(seconds: listen)

        var found: [FoundTV] = []
        for tv in await androidTVs {
            found.append(FoundTV(kind: "androidtv", name: tv.name, host: tv.host, port: tv.port))
        }
        for cast in await casts {
            let name = cast.txt["fn"].flatMap { $0.isEmpty ? nil : $0 } ?? cast.name
            found.append(FoundTV(kind: "cast", name: name, host: cast.host, port: cast.port, model: cast.txt["md"]))
        }
        for tv in await airplays {
            // HomePods, Macs and third-party speakers stay out.
            guard let kind = airPlayKind(txt: tv.txt) else { continue }
            if kind == "appletv" {
                found.append(FoundTV(kind: "appletv", name: tv.name, host: tv.host, port: tv.port,
                                     model: tv.txt["model"].map(AppleTVInfo.modelName), maker: "Apple"))
            } else {
                found.append(FoundTV(kind: kind, name: tv.name, host: tv.host, model: tv.txt["model"],
                                     maker: tv.txt["manufacturer"]))
            }
        }
        for tv in await companions {
            found.append(FoundTV(kind: "appletv", name: tv.name, host: tv.host,
                                 model: tv.txt["rpmd"].map(AppleTVInfo.modelName), maker: "Apple", companionPort: tv.port))
        }
        let ssdp = await answers
        // SSDP gives only an address: the TV is asked for its name, all at once and briefly.
        await withTaskGroup(of: FoundTV.self) { group in
            for answer in ssdp {
                group.addTask { await describe(answer) }
            }
            for await tv in group { found.append(tv) }
        }
        return merge(found)
    }

    /// Everything advertising `type` within `seconds` (and passing `keep`, by its TXT record),
    /// resolved all at once. Unlike `ServiceDiscovery.browse` it asks for an IPv4 address: a
    /// TV announces an IPv6 link-local one too, which is useless in a saved record, does not
    /// match what SSDP finds and cannot carry Wake-on-LAN's broadcast.
    static func bonjour(_ type: String, seconds: Double,
                        keep: @escaping @Sendable ([String: String]) -> Bool = { _ in true }) async -> [ServiceDiscovery.Found] {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: nil), using: .tcp)
        let results: Set<NWBrowser.Result> = await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "house.tv.bonjour")
            let latest = TVBox<Set<NWBrowser.Result>>([]) // touched on `queue` only
            browser.browseResultsChangedHandler = { results, _ in latest.value = results }
            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + seconds) {
                browser.cancel()
                continuation.resume(returning: latest.value)
            }
        }
        return await withTaskGroup(of: ServiceDiscovery.Found?.self) { group in
            for result in results {
                guard case .service(let name, _, _, _) = result.endpoint else { continue }
                var txt: [String: String] = [:]
                if case .bonjour(let record) = result.metadata {
                    txt = Self.normalizeTXT(record.dictionary)
                }
                guard keep(txt) else { continue }
                let endpoint = result.endpoint
                group.addTask {
                    guard let (host, port) = await resolve(endpoint, ipv4: true), host != "0.0.0.0" else {
                        guard let (host, port) = await resolve(endpoint, ipv4: false) else { return nil }
                        return ServiceDiscovery.Found(name: name, host: host, port: port, txt: txt)
                    }
                    return ServiceDiscovery.Found(name: name, host: host, port: port, txt: txt)
                }
            }
            var out: [ServiceDiscovery.Found] = []
            for await found in group { if let found { out.append(found) } }
            return out.sorted { $0.name < $1.name }
        }
    }

    /// The address behind a Bonjour service, found by opening (and closing) a connection to it.
    private static func resolve(_ endpoint: NWEndpoint, ipv4: Bool) async -> (String, Int)? {
        let parameters = NWParameters.tcp
        if ipv4, let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let connection = NWConnection(to: endpoint, using: parameters)
        let queue = DispatchQueue(label: "house.tv.resolve")
        return await withCheckedContinuation { continuation in
            let once = TVOnce()
            let finish: @Sendable ((String, Int)?) -> Void = { value in
                once.run {
                    connection.cancel()
                    continuation.resume(returning: value)
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case .hostPort(let host, let port) = connection.currentPath?.remoteEndpoint {
                        var name = "\(host)"
                        if let percent = name.firstIndex(of: "%") { name = String(name[..<percent]) } // drop "%en0"
                        if name.contains(":") { name = "[\(name)]" }
                        finish((name, Int(port.rawValue)))
                    } else {
                        finish(nil)
                    }
                case .failed, .cancelled: finish(nil)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 1.5) { finish(nil) }
        }
    }

    /// Normalizes Bonjour TXT record keys to lowercase so lookups such as `rpMd`/`rpmd` are case-insensitive.
    static func normalizeTXT(_ raw: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in raw {
            out[key.lowercased()] = value
        }
        return out
    }

    /// The kind of TV an AirPlay receiver is, by its `manufacturer`; nil for anything else.
    static func airPlayKind(_ manufacturer: String) -> String? {
        let m = manufacturer.lowercased()
        if m.contains("samsung") { return "samsung" }
        if m == "lg" || m.hasPrefix("lg ") || m.contains("lg electronics") { return "lg" }
        if m.contains("roku") { return "roku" }
        return nil
    }

    /// The kind of TV an AirPlay TXT record describes: Apple TVs by model, otherwise by manufacturer.
    static func airPlayKind(txt: [String: String]) -> String? {
        if AppleTVInfo.isAppleTVModel(txt["model"]) { return "appletv" }
        return airPlayKind(txt["manufacturer"] ?? "")
    }

    /// An SSDP answer as a TV, with the name it gives when asked (a second at most).
    private static func describe(_ answer: SSDP.Answer) async -> FoundTV {
        switch answer.kind {
        case "samsung":
            var tv = FoundTV(kind: "samsung", name: "Samsung TV", host: answer.host, maker: "Samsung")
            if let info = try? await SamsungTVDriver.info(answer.host, timeout: 1.2) {
                tv.name = info.name ?? tv.name
                tv.model = info.model
            }
            return tv
        case "roku":
            var tv = FoundTV(kind: "roku", name: "Roku", host: answer.host, port: answer.port ?? 8060, maker: "Roku")
            if let info = try? await RokuTVDriver.deviceInfo(host: answer.host, port: answer.port ?? 8060, timeout: 1.2) {
                tv.name = RokuTVDriver.name(info) ?? tv.name
                tv.model = info["model-name"]
                tv.maker = info["vendor-name"] ?? tv.maker
            }
            return tv
        default:
            // LG puts its name in the answer itself.
            let name = answer.headers["dlnadevicename.lge.com"].flatMap { $0.removingPercentEncoding } ?? "LG TV"
            return FoundTV(kind: "lg", name: name, host: answer.host, maker: "LG")
        }
    }

    /// One entry per TV: the same address and kind found twice becomes one, and a Cast receiver
    /// that is the same TV as another entry (same address, or an Android TV of the same name)
    /// becomes that TV's `castHost`.
    static func merge(_ found: [FoundTV]) -> [FoundTV] {
        var out: [FoundTV] = []
        for tv in found {
            if let i = out.firstIndex(where: { $0.host == tv.host && $0.kind == tv.kind }) {
                out[i].port = out[i].port ?? tv.port
                out[i].model = out[i].model ?? tv.model
                out[i].maker = out[i].maker ?? tv.maker
                out[i].companionPort = out[i].companionPort ?? tv.companionPort
                if out[i].name == TVService.kindTitle(tv.kind) || (out[i].name.hasSuffix(" TV") && !tv.name.hasSuffix(" TV")) {
                    out[i].name = tv.name
                }
            } else {
                out.append(tv)
            }
        }
        var casts: [FoundTV] = []
        for cast in out where cast.kind == "cast" {
            let sameName = cast.name.lowercased()
            let twin = out.firstIndex { $0.kind != "cast" && $0.host == cast.host }
                ?? out.firstIndex { $0.kind == "androidtv" && $0.name.lowercased() == sameName }
            if let twin {
                out[twin].castHost = cast.host
                out[twin].model = out[twin].model ?? cast.model
            } else {
                casts.append(cast)
            }
        }
        out.removeAll { $0.kind == "cast" }
        out += casts
        return out.sorted { ($0.name.lowercased(), $0.kind) < ($1.name.lowercased(), $1.kind) }
    }

    /// The kind of TV at `host`, found by trying each protocol's port.
    static func probe(_ host: String) async throws -> String {
        let ports: [UInt16] = [6466, 7000, 8060, 8002, 8001, 3001, 3000, 8009]
        var open: Set<UInt16> = []
        await withTaskGroup(of: (UInt16, Bool).self) { group in
            for port in ports {
                group.addTask { (port, await TVNet.portOpen(host, port, timeout: 1.5)) }
            }
            for await (port, isOpen) in group where isOpen { open.insert(port) }
        }
        if open.contains(6466) { return "androidtv" }
        if open.contains(7000), await AppleTVInfo.fetch(host: host, port: 7000, timeout: 2) != nil { return "appletv" }
        if open.contains(8060), (try? await RokuTVDriver.deviceInfo(host: host, port: 8060, timeout: 2)) != nil { return "roku" }
        if !open.isDisjoint(with: [8001, 8002]), (try? await SamsungTVDriver.info(host, timeout: 2)) != nil { return "samsung" }
        if !open.isDisjoint(with: [3000, 3001]) { return "lg" }
        if open.contains(8009) { return "cast" }
        throw ServiceFailure("No TV answered at \(host)")
    }

    /// A Google Cast receiver at the same address (the TV's own Chromecast), if any.
    static func castHost(near host: String) async -> String? {
        await TVNet.portOpen(host, 8009, timeout: 1.5) ? host : nil
    }

    /// The Apple TV Companion Link port advertised for `host` via Bonjour, if any.
    static func companionPort(near host: String, seconds: Double = 1.8) async -> Int? {
        let found = await bonjour("_companion-link._tcp", seconds: seconds) { AppleTVInfo.isAppleTVModel($0["rpmd"]) }
        return found.first(where: { $0.host == host })?.port
    }
}

// MARK: - SSDP

/// SSDP's M-SEARCH, for the TVs that answer it. It is plain UDP multicast; where the system
/// does not allow multicast (an iPhone app without the multicast entitlement) the send fails
/// and the search just finds nothing.
enum SSDP {
    static let targets: [(st: String, kind: String)] = [
        ("urn:samsung.com:device:RemoteControlReceiver:1", "samsung"),
        ("urn:lge-com:service:webos-second-screen:1", "lg"),
        ("roku:ecp", "roku"),
    ]

    struct Answer: Equatable {
        var kind: String
        var host: String
        var port: Int?
        /// Every header, its name in lower case.
        var headers: [String: String]
    }

    static func request(_ st: String) -> String {
        "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(st)\r\n\r\n"
    }

    /// Reads one answer: which of our targets it is for and the address in its LOCATION.
    static func parse(_ text: String) -> Answer? {
        let lines = text.components(separatedBy: "\r\n").flatMap { $0.components(separatedBy: "\n") }
        guard let status = lines.first, status.uppercased().hasPrefix("HTTP/"), status.contains("200") else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let st = headers["st"], let kind = targets.first(where: { $0.st.lowercased() == st.lowercased() })?.kind,
              let location = headers["location"], let url = URL(string: location), let host = url.host, !host.isEmpty
        else { return nil }
        return Answer(kind: kind, host: host, port: kind == "roku" ? url.port : nil, headers: headers)
    }

    /// Asks for every target and collects answers for `seconds`, one per address and kind.
    static func search(seconds: Double) async -> [Answer] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: searchBlocking(seconds: seconds))
            }
        }
    }

    private static func searchBlocking(seconds: Double) -> [Answer] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }
        var wait = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        var ttl: UInt8 = 2
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(1900).bigEndian
        inet_pton(AF_INET, "239.255.255.250", &address.sin_addr)

        // Twice, as UDP may drop one; if not a single send goes out, multicast is not allowed here.
        var sent = 0
        for _ in 0..<2 {
            for target in targets {
                let bytes = Array(request(target.st).utf8)
                let result = withUnsafePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                if result > 0 { sent += 1 }
            }
        }
        guard sent > 0 else { return [] }

        var answers: [Answer] = []
        let deadline = Date().addingTimeInterval(seconds)
        var buffer = [UInt8](repeating: 0, count: 8192)
        while Date() < deadline {
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else {
                if count < 0, errno != EAGAIN, errno != EWOULDBLOCK, errno != EINTR { break }
                continue
            }
            let text = String(decoding: buffer[0..<count], as: UTF8.self)
            if let answer = parse(text), !answers.contains(where: { $0.host == answer.host && $0.kind == answer.kind }) {
                answers.append(answer)
            }
        }
        return answers
    }
}

// MARK: - What the TV drivers share

/// A value that only ever changes on one serial queue.
final class TVBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

/// Runs a block once, whichever of several callbacks gets there first.
final class TVOnce: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()

    func run(_ block: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { block() }
    }

    var isDone: Bool {
        lock.lock()
        defer { lock.unlock() }
        return done
    }
}

/// Accepts the TV's own certificate. TVs serve their local APIs with self-signed certificates
/// no authority vouches for; the connection is still encrypted, and a TV on the owner's network
/// is the only thing these sessions ever speak to.
final class TVTrustingDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        Self.answer(challenge, completionHandler)
    }

    static func answer(_ challenge: URLAuthenticationChallenge,
                       _ completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

/// Small network helpers: HTTP with a short timeout, a TCP port check, JSON in and out.
enum TVNet {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: TVTrustingDelegate(), delegateQueue: nil)
    }()

    /// "http://host:port", with an IPv6 address in brackets.
    static func base(_ host: String, _ port: Int, scheme: String = "http") -> String {
        let h = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(h):\(port)"
    }

    /// One HTTP request; the body and status code, whatever the status.
    static func fetch(_ url: String, method: String = "GET", body: Data? = nil, headers: [String: String] = [:],
                      timeout: TimeInterval = 4) async throws -> (Data, Int) {
        guard let address = URL(string: url) else { throw ServiceFailure("Bad TV address: \(url)") }
        var request = URLRequest(url: address, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// The body of a GET that answered 200; nil for anything else.
    static func get(_ url: String, timeout: TimeInterval = 4) async -> Data? {
        guard let (data, status) = try? await fetch(url, timeout: timeout), status == 200 else { return nil }
        return data
    }

    static func json(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func json(_ text: String) -> [String: Any]? { json(Data(text.utf8)) }

    static func text(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// A number however JSON or a panel patch carried it.
    static func number(_ value: Any?) -> Double? {
        switch value {
        case let n as NSNumber: return n.doubleValue
        case let s as String: return Double(s)
        default: return nil
        }
    }

    /// Whether something accepts TCP connections at `host:port` within `timeout`.
    static func portOpen(_ host: String, _ port: UInt16, timeout: TimeInterval) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let connection = NWConnection(host: NWEndpoint.Host(bare), port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "house.tv.port")
        return await withCheckedContinuation { continuation in
            let once = TVOnce()
            let finish: @Sendable (Bool) -> Void = { open in
                once.run {
                    connection.cancel()
                    continuation.resume(returning: open)
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .waiting, .cancelled: finish(false)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }
}

// MARK: - WebSocket

/// Hears when a WebSocket opens or ends, and accepts the TV's self-signed certificate.
private final class TVSocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    /// Set before the task starts, called once: nil when the socket opened, the error otherwise.
    var opened: ((Error?) -> Void)?

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        opened?(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        opened?(error ?? ServiceFailure("The TV closed the connection"))
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        TVTrustingDelegate.answer(challenge, completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        TVTrustingDelegate.answer(challenge, completionHandler)
    }
}

/// A text WebSocket to a TV (Samsung's remote channel, LG's SSAP and pointer sockets), in its
/// own session so it can accept that TV's certificate and be torn down with it.
@MainActor
final class TVWebSocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    private init(session: URLSession, task: URLSessionWebSocketTask) {
        self.session = session
        self.task = task
    }

    /// Opens the socket; throws when the TV refuses or does not answer within `timeout`.
    static func open(_ url: URL, timeout: TimeInterval) async throws -> TVWebSocket {
        let delegate = TVSocketDelegate()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = timeout
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 8 << 20 // LG's list of apps is long
        let socket = TVWebSocket(session: session, task: task)
        let once = TVOnce()
        do {
            // Cancelling the task (a caller's timeout) ends the attempt: the delegate hears it.
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    delegate.opened = { error in
                        once.run {
                            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                        }
                    }
                    task.resume()
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                        once.run { continuation.resume(throwing: ServiceFailure("The TV did not answer at \(url.host ?? "")")) }
                    }
                }
            } onCancel: {
                task.cancel()
            }
        } catch {
            socket.close()
            throw error
        }
        return socket
    }

    var isOpen: Bool { task.state == .running && task.closeCode == .invalid }

    func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    /// The next message, as text; throws once the socket is closed.
    func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let text): return text
        case .data(let data): return String(decoding: data, as: UTF8.self)
        @unknown default: return ""
        }
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}
