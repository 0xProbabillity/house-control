import XCTest
import HouseCore
@testable import HouseSmartLife

/// Read-only: lists the real account's devices and dumps the infrared ones' specifications.
/// Runs only with HOUSE_TEST_SL_DIR (the app's data folder) and HOUSE_TEST_SL_OUT set.
final class SmartLifeLiveListing: XCTestCase {
    @MainActor
    func testListInfrared() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["HOUSE_TEST_SL_DIR"], let out = env["HOUSE_TEST_SL_OUT"] else { throw XCTSkip("live only") }
        let directory = URL(fileURLWithPath: dir)
        let cloud = SmartLifePlatform(directory: directory) { FileSecretStore(url: directory.appendingPathComponent("\($0).json")) }
        let devices = try await cloud.listDevices()
        let summary = devices.map { d -> [String: Any] in
            ["id": d["id"] ?? "", "name": d["name"] ?? "", "category": d["category"] ?? "", "product": d["product"] ?? "", "codes": d["codes"] ?? []]
        }
        let ir = devices.filter { ($0["category"] as? String ?? "").hasPrefix("infrared") || ($0["category"] as? String) == "wnykq" || ($0["category"] as? String) == "qt" }
            .compactMap { $0["id"] as? String }
        let diag = await cloud.diagnostics(for: ir)
        let scenes = (try? await cloud.smartLifeScenes()) ?? []
        let data = try JSONSerialization.data(withJSONObject: ["devices": summary, "infrared": diag, "scenes": scenes], options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: out))
    }
}
