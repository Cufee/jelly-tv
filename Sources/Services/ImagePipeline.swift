import Foundation
import ImageIO
import SwiftUI

/// Downsampling, memory + disk cached image pipeline tuned for Apple TV 4K 60fps shelves.
public actor ImagePipeline {
    public static let shared = ImagePipeline()

    /// Decoded images. `NSCache` is thread-safe, so views read it directly without hopping to the actor.
    private nonisolated(unsafe) let cache = NSCache<NSString, PlatformImage>()
    private let session: URLSession
    private var inFlight: [String: Task<PlatformImage?, Never>] = [:]

    public init() {
        cache.countLimit = 400
        cache.totalCostLimit = 150 * 1024 * 1024 // 150 MB decoded bitmap budget

        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(
            memoryCapacity: 32 * 1024 * 1024,
            diskCapacity: 512 * 1024 * 1024,
            diskPath: "JellyTVImageCache"
        )
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpMaximumConnectionsPerHost = 6
        self.session = URLSession(configuration: config)
    }

    private nonisolated static func bucket(_ maxPixelSize: CGFloat) -> Int {
        Int((maxPixelSize / 100.0).rounded(.up) * 100.0)
    }

    /// An already decoded image, if there is one. Synchronous, so a view coming back on screen (a tab
    /// switch, a row scrolling back) draws its artwork in the same frame instead of flashing a placeholder.
    public nonisolated func cachedImage(for url: URL, maxPixelSize: CGFloat) -> PlatformImage? {
        cache.object(forKey: "\(url.absoluteString)#\(Self.bucket(maxPixelSize))" as NSString)
    }

    public func image(for url: URL, maxPixelSize: CGFloat) async -> PlatformImage? {
        let bucket = Self.bucket(maxPixelSize)
        let key = "\(url.absoluteString)#\(bucket)" as NSString

        if let hit = cache.object(forKey: key) {
            return hit
        }

        let keyStr = key as String
        if let existing = inFlight[keyStr] {
            return await existing.value
        }

        // Detached: downloading and decoding run off the actor, several at a time, instead of one decode
        // at a time behind every other image request.
        let task = Task.detached(priority: .userInitiated) { [session] () -> PlatformImage? in
            var req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 20)
            req.setValue(JellyfinClient.userAgent, forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                return nil
            }
            return Self.downsample(data: data, maxPixelSize: CGFloat(bucket))
        }

        inFlight[keyStr] = task
        let img = await task.value
        inFlight[keyStr] = nil

        if let img {
            let cost = img.decodedByteCount
            cache.setObject(img, forKey: key, cost: cost)
        }
        return img
    }

    public func prefetch(urls: [URL], maxPixelSize: CGFloat) {
        for url in urls.prefix(64) {
            Task { _ = await image(for: url, maxPixelSize: maxPixelSize) }
        }
    }

    public func clearAll() {
        cache.removeAllObjects()
        session.configuration.urlCache?.removeAllCachedResponses()
    }

    private nonisolated static func downsample(data: Data, maxPixelSize: CGFloat) -> PlatformImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return PlatformImage(data: data)
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, Int(maxPixelSize)),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return PlatformImage(data: data)
        }
        return PlatformImage.decoded(cgImage)
    }
}

/// Lightweight SwiftUI view backed by `ImagePipeline` with clean placeholder fallback.
public struct CachedArtworkView<Placeholder: View>: View {
    public let urlString: String?
    public let maxPixelSize: CGFloat
    public let contentMode: ContentMode
    @ViewBuilder public let placeholder: () -> Placeholder

    /// The image last loaded, with the address it belongs to.
    @State private var loaded: (urlString: String, image: PlatformImage)?

    public init(
        urlString: String?,
        maxPixelSize: CGFloat = 600,
        contentMode: ContentMode = .fill,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.urlString = urlString
        self.maxPixelSize = maxPixelSize
        self.contentMode = contentMode
        self.placeholder = placeholder
    }

    /// What to draw right now: the loaded image if it is for this address, otherwise whatever the memory
    /// cache already holds.
    private var image: PlatformImage? {
        guard let urlString else { return nil }
        if let loaded, loaded.urlString == urlString { return loaded.image }
        return URL(string: urlString).flatMap { ImagePipeline.shared.cachedImage(for: $0, maxPixelSize: maxPixelSize) }
    }

    public var body: some View {
        ZStack {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .task(id: urlString) {
            // Also when the memory cache already had the image: the cache drops entries under pressure,
            // and a view that only read from it would fall back to its placeholder with nothing to
            // bring the image back. Holding it here keeps it for as long as the view is on screen.
            guard let urlString, let url = URL(string: urlString), loaded?.urlString != urlString else { return }
            if let fetched = await ImagePipeline.shared.image(for: url, maxPixelSize: maxPixelSize) {
                loaded = (urlString, fetched)
            }
        }
    }
}
