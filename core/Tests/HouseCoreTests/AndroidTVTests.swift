import XCTest
@testable import HouseCore

final class AndroidTVTests: XCTestCase {
    func testProtobufRoundTrip() {
        let p = Proto()
        p.int(1, 2).int(2, 200).message(10) { $0.string(1, "atvremote").string(2, "House Control") }
        var buffer = p.framed + p.framed.prefix(3)
        let messages = Proto.unframe(&buffer)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(buffer.count, 3)
        let f = Proto.parse(messages[0])
        XCTAssertEqual(f?.ints[2], 200)
        XCTAssertEqual(f?.message(10)?.string(2), "House Control")
    }

    func testCertificateIsValidAndCarriesItsKey() throws {
        let identity = try TLSIdentity.generate(commonName: "atvremote")
        XCTAssertNotNil(identity.certificate)
        XCTAssertNotNil(identity.privateKey)
        let numbers = try XCTUnwrap(identity.publicNumbers)
        XCTAssertEqual(numbers.modulus.count, 256)
        XCTAssertEqual(numbers.exponent, Data([1, 0, 1]))
        #if os(macOS)
        XCTAssertNoThrow(try identity.secIdentity())
        #endif
    }

    /// Pairs with a real Android TV: HOUSE_TEST_ATV_HOST=<address>, HOUSE_TEST_ATV_DIR=<folder>.
    /// The test waits for the code on the TV's screen in <folder>/code.txt, then keeps the
    /// identity in <folder>/identity.json for testRemote.
    @MainActor
    func testPairLive() async throws {
        guard let host = ProcessInfo.processInfo.environment["HOUSE_TEST_ATV_HOST"],
              let dir = ProcessInfo.processInfo.environment["HOUSE_TEST_ATV_DIR"],
              ProcessInfo.processInfo.environment["HOUSE_TEST_ATV_PAIR"] != nil else { throw XCTSkip("no TV") }
        let codeURL = URL(fileURLWithPath: dir).appendingPathComponent("code.txt")
        try? FileManager.default.removeItem(at: codeURL)
        let identity = try AndroidTVIdentity.make()
        let pairing = AndroidTVPairing(host: host, port: 6467, identity: identity)
        try await pairing.start(clientName: "House Control")
        try Data("waiting".utf8).write(to: URL(fileURLWithPath: dir).appendingPathComponent("waiting.txt"))
        var code: String?
        for _ in 0..<180 {
            if let text = try? String(contentsOf: codeURL, encoding: .utf8), text.trimmingCharacters(in: .whitespacesAndNewlines).count == 6 {
                code = text.trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        try await pairing.finish(code: try XCTUnwrap(code))
        let data = try JSONSerialization.data(withJSONObject: identity.secrets)
        try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("identity.json"))
        print("PAIRED")
    }

    /// Reads a paired TV's state (and with HOUSE_TEST_ATV_KEYS, presses those keys).
    @MainActor
    func testRemoteLive() async throws {
        guard let host = ProcessInfo.processInfo.environment["HOUSE_TEST_ATV_HOST"],
              let dir = ProcessInfo.processInfo.environment["HOUSE_TEST_ATV_DIR"],
              let data = try? Data(contentsOf: URL(fileURLWithPath: dir).appendingPathComponent("identity.json")),
              let secrets = try JSONSerialization.jsonObject(with: data) as? [String: String] else { throw XCTSkip("not paired") }
        let driver = AndroidTVDriver(record: TVRecord(id: "t", name: "TV", kind: "androidtv", host: host, secrets: secrets))
        var changes = 0
        driver.onChange = { changes += 1 }
        let reading = try await driver.read()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let later = try await driver.read()
        print("READING:", reading.tv ?? [:], "LATER:", later.tv ?? [:], "MODEL:", driver.model ?? "-", driver.vendor ?? "-", "changes:", changes)
        XCTAssertNotNil(later.tv?["on"])
        for step in (ProcessInfo.processInfo.environment["HOUSE_TEST_ATV_SEND"] ?? "").split(separator: ";") where !step.isEmpty {
            let parts = step.split(separator: "=", maxSplits: 1).map(String.init)
            var value: Any = parts[1]
            if let n = Double(parts[1]) { value = n } else if parts[1] == "true" || parts[1] == "false" { value = parts[1] == "true" }
            try await driver.send([parts[0]: value])
            try await Task.sleep(nanoseconds: 1_500_000_000)
            print("AFTER \(step):", try await driver.read().tv ?? [:])
        }
        driver.close()
    }
}
