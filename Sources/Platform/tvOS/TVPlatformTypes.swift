import AVKit
import SwiftUI
import UIKit

// The UIKit types behind the names shared code uses. `Platform/macOS` maps the same names to AppKit.

public typealias PlatformView = UIView
public typealias PlatformImage = UIImage
public typealias PlatformFont = UIFont

/// The frame rate and dynamic range a video asks the display for (tvOS "Match Content").
public typealias DisplayCriteria = AVDisplayCriteria

extension PlatformImage {
    static func decoded(_ cgImage: CGImage) -> PlatformImage { UIImage(cgImage: cgImage) }

    /// Memory the decoded bitmap takes, for the image cache's budget.
    nonisolated var decodedByteCount: Int { Int(size.width * size.height * scale * scale * 4) }
}

extension Image {
    init(platformImage: PlatformImage) { self.init(uiImage: platformImage) }
}

/// Points to pixels on the main screen, for sizing the video surface before it is on screen.
@MainActor
enum PlatformScreen {
    static var bounds: CGRect { UIScreen.main.bounds }
    static var scale: CGFloat { UIScreen.main.nativeScale }
}
