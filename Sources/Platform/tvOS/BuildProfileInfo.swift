import Foundation

enum BuildProfileInfo {
    /// Locally signed builds have a provisioning deadline. No profile ships in the simulator.
    static var daysRemaining: Int? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8))?.lowerBound,
              let end = data.range(of: Data("</plist>".utf8))?.upperBound, start < end,
              let profile = try? PropertyListSerialization.propertyList(from: data[start..<end], format: nil) as? [String: Any],
              let expiry = profile["ExpirationDate"] as? Date else { return nil }
        return max(0, Int(ceil(expiry.timeIntervalSinceNow / 86_400)))
    }
}
