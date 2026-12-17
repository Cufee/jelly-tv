import AVKit
import UIKit

// MARK: - Match Content

/// The one place the app asks a window for its display manager (tvOS "Match Content").
@MainActor
enum DisplayMatching {
    /// `avDisplayManager` comes from an AVKit category on `UIWindow`. If AVKit were ever missing from the
    /// binary the property would raise "unrecognized selector", so it is only touched when the window
    /// answers to it; without it the app simply doesn't match content.
    static func manager(for window: UIWindow?) -> AVDisplayManager? {
        guard let window, window.responds(to: NSSelectorFromString("avDisplayManager")) else { return nil }
        return window.avDisplayManager
    }

    static var keyWindow: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
    }

    /// Whether the viewer turned on Match Content in tvOS Settings.
    static var isEnabled: Bool {
        manager(for: keyWindow)?.isDisplayCriteriaMatchingEnabled ?? false
    }

    static var settingsStatus: String { isEnabled ? "On" : "Off in tvOS Settings" }
}
