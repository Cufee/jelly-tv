import Foundation

/// Which picture each surface shows for an item, at the pixel width that surface needs on a 4K TV
/// (2× the point size plus room for the focus lift). The image pipeline downsamples whatever arrives,
/// because Remux proxies remote originals at full size.
extension JellyfinClient {
    nonisolated func posterURL(_ item: BaseItem, width: Int = 600) -> String? {
        if item.kind == .episode, let series = item.seriesId, let tag = item.seriesPrimaryImageTag {
            return imageURL(itemId: series, type: "Primary", tag: tag, maxWidth: width)
        }
        guard let tag = item.imageTags?["Primary"] else { return nil }
        return imageURL(itemId: item.id, type: "Primary", tag: tag, maxWidth: width)
    }

    /// A 16:9 picture: the episode's own still, else a thumb or backdrop of the item or its series.
    nonisolated func thumbURL(_ item: BaseItem, width: Int = 1000) -> String? {
        if item.kind == .episode, let tag = item.imageTags?["Primary"] {
            return imageURL(itemId: item.id, type: "Primary", tag: tag, maxWidth: width)
        }
        if let tag = item.imageTags?["Thumb"] {
            return imageURL(itemId: item.id, type: "Thumb", tag: tag, maxWidth: width)
        }
        if let tag = item.backdropImageTags?.first {
            return imageURL(itemId: item.id, type: "Backdrop", tag: tag, maxWidth: width, index: 0)
        }
        if let id = item.parentThumbItemId, let tag = item.parentThumbImageTag {
            return imageURL(itemId: id, type: "Thumb", tag: tag, maxWidth: width)
        }
        if let id = item.parentBackdropItemId, let tag = item.parentBackdropImageTags?.first {
            return imageURL(itemId: id, type: "Backdrop", tag: tag, maxWidth: width, index: 0)
        }
        return nil
    }

    /// Full-screen art behind a page or the player's loading screen.
    nonisolated func backdropURL(_ item: BaseItem, width: Int = 3840) -> String? {
        if let tag = item.backdropImageTags?.first {
            return imageURL(itemId: item.id, type: "Backdrop", tag: tag, maxWidth: width, index: 0)
        }
        if let id = item.parentBackdropItemId, let tag = item.parentBackdropImageTags?.first {
            return imageURL(itemId: id, type: "Backdrop", tag: tag, maxWidth: width, index: 0)
        }
        if item.kind == .episode, let tag = item.imageTags?["Primary"] {
            return imageURL(itemId: item.id, type: "Primary", tag: tag, maxWidth: width)
        }
        return nil
    }

    nonisolated func logoURL(_ item: BaseItem, width: Int = 1200) -> String? {
        if let tag = item.imageTags?["Logo"] {
            return imageURL(itemId: item.id, type: "Logo", tag: tag, maxWidth: width)
        }
        if let id = item.parentLogoItemId, let tag = item.parentLogoImageTag {
            return imageURL(itemId: id, type: "Logo", tag: tag, maxWidth: width)
        }
        return nil
    }
}
