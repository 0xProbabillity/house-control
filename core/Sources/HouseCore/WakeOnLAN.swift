import Foundation

/// Wakes a TV that sleeps with its network card listening: the "magic packet", six 0xFF bytes
/// then the TV's MAC address sixteen times, broadcast over UDP. Nothing answers it, so it is sent
/// a few times, to the whole network and to the TV's own /24, and never fails loudly: a TV that
/// does not wake simply stays off.
enum WakeOnLAN {
    /// The magic packet for `mac` ("aa:bb:cc:dd:ee:ff", with dashes, dots or no separators).
    static func packet(mac: String) -> Data? {
        let hex = mac.filter { $0.isHexDigit }
        guard hex.count == 12 else { return nil }
        var address: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            address.append(byte)
            index = next
        }
        var out = Data(repeating: 0xFF, count: 6)
        for _ in 0..<16 { out.append(contentsOf: address) }
        return out
    }

    /// The broadcast address of `host`'s /24 ("192.168.1.255"), when it is an IPv4 address.
    static func broadcast(near host: String?) -> String? {
        guard let host else { return nil }
        let parts = host.split(separator: ".")
        guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else { return nil }
        return parts.prefix(3).joined(separator: ".") + ".255"
    }

    static func send(mac: String, host: String?) async {
        guard let packet = packet(mac: mac) else { return }
        var targets = ["255.255.255.255"]
        if let local = broadcast(near: host) { targets.append(local) }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                sendBlocking(packet, to: targets)
                continuation.resume()
            }
        }
    }

    private static func sendBlocking(_ packet: Data, to targets: [String]) {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let bytes = [UInt8](packet)
        for round in 0..<3 {
            if round > 0 { usleep(100_000) }
            for target in targets {
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = UInt16(9).bigEndian
                guard inet_pton(AF_INET, target, &address.sin_addr) == 1 else { continue }
                _ = withUnsafePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }
}
