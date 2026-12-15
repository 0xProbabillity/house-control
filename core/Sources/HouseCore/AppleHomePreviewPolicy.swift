import Foundation

/// Pure-Swift validation and capping for Apple Home live preview slots sent over the web bridge,
/// kept platform-independent so unit tests can exercise it on any host.
public enum AppleHomePreviewPolicy {
    public static let maxConcurrent = 2
    public static let minWidth = 40.0
    public static let minHeight = 24.0

    public struct SlotSpec: Equatable, Sendable {
        public let planID: String
        public let profileID: String
        public let x: Double
        public let y: Double
        public let width: Double
        public let height: Double
        public let cornerRadius: Double

        public init(planID: String, profileID: String, x: Double, y: Double, width: Double, height: Double, cornerRadius: Double) {
            self.planID = planID
            self.profileID = profileID
            self.x = x
            self.y = y
            self.width = width
            self.height = height
            self.cornerRadius = cornerRadius
        }
    }

    /// Filters, deduplicates by `profileID`, bounds-checks, and caps visible camera preview slots.
    public static func selectSlots(from rawSlots: [[String: Any]],
                                   boundsWidth: Double,
                                   boundsHeight: Double,
                                   resolveProfileID: (String) -> String?,
                                   limit: Int = maxConcurrent) -> [SlotSpec] {
        guard limit > 0, boundsWidth.isFinite, boundsHeight.isFinite, boundsWidth > 0, boundsHeight > 0 else { return [] }
        var seen = Set<String>()
        var out: [SlotSpec] = []
        for item in rawSlots {
            guard out.count < limit else { break }
            guard let planID = item["id"] as? String,
                  let profileID = resolveProfileID(planID),
                  let x = (item["x"] as? NSNumber)?.doubleValue,
                  let y = (item["y"] as? NSNumber)?.doubleValue,
                  let width = (item["width"] as? NSNumber)?.doubleValue,
                  let height = (item["height"] as? NSNumber)?.doubleValue,
                  [x, y, width, height].allSatisfy(\.isFinite),
                  width >= minWidth, height >= minHeight,
                  x >= -1, y >= -1, x + width <= boundsWidth + 1, y + height <= boundsHeight + 1,
                  seen.insert(profileID).inserted
            else { continue }

            let rawRadius = (item["radius"] as? NSNumber)?.doubleValue
            let cornerRadius = rawRadius.flatMap { $0.isFinite ? min(24.0, max(0.0, $0)) : nil } ?? 14.0
            out.append(SlotSpec(planID: planID, profileID: profileID, x: x, y: y,
                                width: width, height: height, cornerRadius: cornerRadius))
        }
        return out
    }
}
