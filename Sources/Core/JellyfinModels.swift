import Foundation

/// Jellyfin's 100-nanosecond ticks.
enum Ticks {
    static let perSecond: Double = 10_000_000
    static func seconds(_ ticks: Int64?) -> Double { Double(ticks ?? 0) / perSecond }
    static func ticks(_ seconds: Double) -> Int64 { Int64((max(0, seconds) * perSecond).rounded()) }
}

enum ItemKind: String, Codable, Sendable {
    case movie = "Movie"
    case series = "Series"
    case season = "Season"
    case episode = "Episode"
    case boxSet = "BoxSet"
    case collectionFolder = "CollectionFolder"
    case userView = "UserView"
    case folder = "Folder"
    case playlist = "Playlist"
    case video = "Video"
    case person = "Person"
    case other

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ItemKind(rawValue: raw) ?? .other
    }

    var isPlayable: Bool { self == .movie || self == .episode || self == .video }
}

struct UserItemData: Codable, Hashable, Sendable {
    var playbackPositionTicks: Int64?
    var playCount: Int?
    var isFavorite: Bool?
    var played: Bool?
    var playedPercentage: Double?
    var unplayedItemCount: Int?

    enum CodingKeys: String, CodingKey {
        case playbackPositionTicks = "PlaybackPositionTicks"
        case playCount = "PlayCount"
        case isFavorite = "IsFavorite"
        case played = "Played"
        case playedPercentage = "PlayedPercentage"
        case unplayedItemCount = "UnplayedItemCount"
    }
}

struct MediaStream: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case video = "Video", audio = "Audio", subtitle = "Subtitle", embeddedImage = "EmbeddedImage", data = "Data", other
        init(from decoder: Decoder) throws {
            self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
        }
    }

    var index: Int
    var type: Kind
    var codec: String?
    var language: String?
    var displayTitle: String?
    var title: String?
    var isDefault: Bool?
    var isForced: Bool?
    var isHearingImpaired: Bool?
    var isExternal: Bool?
    var deliveryUrl: String?
    var deliveryMethod: String?
    var channels: Int?
    var width: Int?
    var height: Int?
    var videoRange: String?

    enum CodingKeys: String, CodingKey {
        case index = "Index", type = "Type", codec = "Codec", language = "Language"
        case displayTitle = "DisplayTitle", title = "Title", isDefault = "IsDefault", isForced = "IsForced"
        case isHearingImpaired = "IsHearingImpaired"
        case isExternal = "IsExternal", deliveryUrl = "DeliveryUrl", deliveryMethod = "DeliveryMethod"
        case channels = "Channels", width = "Width", height = "Height", videoRange = "VideoRange"
    }
}

struct MediaSource: Codable, Hashable, Sendable {
    var id: String
    var name: String?
    var container: String?
    var supportsDirectPlay: Bool?
    var supportsDirectStream: Bool?
    var transcodingUrl: String?
    var mediaStreams: [MediaStream]?
    var defaultAudioStreamIndex: Int?
    var defaultSubtitleStreamIndex: Int?
    var runTimeTicks: Int64?
    var bitrate: Int?
    var size: Int64?
    var remux: RemuxSourceInfo?

    enum CodingKeys: String, CodingKey {
        case bitrate = "Bitrate", size = "Size", remux = "Remux"
        case id = "Id", name = "Name", container = "Container"
        case supportsDirectPlay = "SupportsDirectPlay", supportsDirectStream = "SupportsDirectStream"
        case transcodingUrl = "TranscodingUrl", mediaStreams = "MediaStreams"
        case defaultAudioStreamIndex = "DefaultAudioStreamIndex"
        case defaultSubtitleStreamIndex = "DefaultSubtitleStreamIndex", runTimeTicks = "RunTimeTicks"
    }
}

/// Remux's extensions on a MediaSource: where the release comes from and whether it has been probed.
/// `release` is the structured label Remux is adding; until it ships, labels come from `providerInfo`.
struct RemuxSourceInfo: Codable, Hashable, Sendable {
    struct ProviderInfo: Codable, Hashable, Sendable {
        struct Descriptor: Codable, Hashable, Sendable {
            struct Torrent: Codable, Hashable, Sendable {
                var infoHash: String?
                enum CodingKeys: String, CodingKey { case infoHash = "info_hash" }
            }
            var torrent: Torrent?
            enum CodingKeys: String, CodingKey { case torrent = "Torrent" }
        }

        var source: String?
        var filename: String?
        var name: String?
        var description: String?
        var seeders: Int?
        var size: Int64?
        var descriptor: Descriptor?
        var languages: [String]?
        /// Set when a debrid service serves the release; `serviceCached` when it already holds it.
        var serviceId: String?
        var serviceCached: Bool?

        enum CodingKeys: String, CodingKey {
            case source, filename, name, description, seeders, size, descriptor, languages
            case serviceId = "service_id", serviceCached = "service_cached"
        }

        /// Add-on payloads vary; a field in an unexpected shape is dropped rather than failing the
        /// whole PlaybackInfo answer.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            source = try? c.decodeIfPresent(String.self, forKey: .source)
            filename = try? c.decodeIfPresent(String.self, forKey: .filename)
            name = try? c.decodeIfPresent(String.self, forKey: .name)
            description = try? c.decodeIfPresent(String.self, forKey: .description)
            seeders = try? c.decodeIfPresent(Int.self, forKey: .seeders)
            size = try? c.decodeIfPresent(Int64.self, forKey: .size)
            descriptor = try? c.decodeIfPresent(Descriptor.self, forKey: .descriptor)
            languages = try? c.decodeIfPresent([String].self, forKey: .languages)
            serviceId = (try? c.decodeIfPresent(String.self, forKey: .serviceId))
                ?? (try? c.decodeIfPresent(Int.self, forKey: .serviceId)).map { String($0) }
            serviceCached = try? c.decodeIfPresent(Bool.self, forKey: .serviceCached)
        }
    }

    struct Release: Codable, Hashable, Sendable {
        var addon: String?
        var kind: String?
        var host: String?
        var resolution: String?
        var hdr: String?
        var videoCodec: String?
        var sizeBytes: Int64?
        var seeders: Int?
        var bitrateEstimate: Int?
        var probed: Bool?
        var remembered: Bool?
        var standby: Bool?
        /// ISO 639-2/B codes in track order: "mul" means more audio than listed, "und" an untagged track.
        var audioLanguages: [String]?
        /// From the probe for a probed release, else one track guessed from the release name.
        var audioTracks: [AudioTrack]?

        struct AudioTrack: Codable, Hashable, Sendable {
            var index: Int?
            var language: String?
            var codec: String?
            var channels: Int?
            var title: String?
            enum CodingKeys: String, CodingKey {
                case index = "Index", language = "Language", codec = "Codec", channels = "Channels", title = "Title"
            }
        }

        enum CodingKeys: String, CodingKey {
            case addon = "Addon", kind = "Kind", host = "Host", resolution = "Resolution", hdr = "Hdr"
            case videoCodec = "VideoCodec", sizeBytes = "SizeBytes", seeders = "Seeders"
            case bitrateEstimate = "BitrateEstimate", probed = "Probed", remembered = "Remembered", standby = "Standby"
            case audioLanguages = "AudioLanguages", audioTracks = "AudioTracks"
        }
    }

    var providerInfo: ProviderInfo?
    /// "ffprobe" or "remux_db" when probed; "filename_guess" when tracks are guessed from the name.
    var source: String?
    var release: Release?

    enum CodingKeys: String, CodingKey { case providerInfo = "ProviderInfo", source = "Source", release = "Release" }
}

struct Person: Codable, Hashable, Sendable {
    var id: String
    var name: String
    var role: String?
    var type: String?
    var primaryImageTag: String?

    enum CodingKeys: String, CodingKey {
        case id = "Id", name = "Name", role = "Role", type = "Type", primaryImageTag = "PrimaryImageTag"
    }
}

/// One Jellyfin item. Lists and detail pages decode the same shape; fields a request didn't ask for are nil.
struct BaseItem: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var name: String?
    var type: ItemKind?
    var collectionType: String?
    var overview: String?
    var taglines: [String]?
    var genres: [String]?
    var productionYear: Int?
    var premiereDate: String?
    var endDate: String?
    var status: String?
    var officialRating: String?
    var communityRating: Double?
    var criticRating: Double?
    var runTimeTicks: Int64?
    var indexNumber: Int?
    var parentIndexNumber: Int?
    var childCount: Int?
    var seriesId: String?
    var seriesName: String?
    var seasonId: String?
    var seasonName: String?
    var parentId: String?
    var imageTags: [String: String]?
    var backdropImageTags: [String]?
    var parentBackdropItemId: String?
    var parentBackdropImageTags: [String]?
    var parentThumbItemId: String?
    var parentThumbImageTag: String?
    var parentLogoItemId: String?
    var parentLogoImageTag: String?
    var seriesPrimaryImageTag: String?
    var primaryImageAspectRatio: Double?
    var userData: UserItemData?
    var people: [Person]?
    var mediaStreams: [MediaStream]?
    var mediaSources: [MediaSource]?

    enum CodingKeys: String, CodingKey {
        case id = "Id", name = "Name", type = "Type", collectionType = "CollectionType", overview = "Overview"
        case taglines = "Taglines", genres = "Genres", productionYear = "ProductionYear"
        case premiereDate = "PremiereDate", endDate = "EndDate", status = "Status"
        case officialRating = "OfficialRating", communityRating = "CommunityRating", criticRating = "CriticRating"
        case runTimeTicks = "RunTimeTicks", indexNumber = "IndexNumber", parentIndexNumber = "ParentIndexNumber"
        case childCount = "ChildCount", seriesId = "SeriesId", seriesName = "SeriesName", seasonId = "SeasonId"
        case seasonName = "SeasonName", parentId = "ParentId", imageTags = "ImageTags"
        case backdropImageTags = "BackdropImageTags", parentBackdropItemId = "ParentBackdropItemId"
        case parentBackdropImageTags = "ParentBackdropImageTags", parentThumbItemId = "ParentThumbItemId"
        case parentThumbImageTag = "ParentThumbImageTag", parentLogoItemId = "ParentLogoItemId"
        case parentLogoImageTag = "ParentLogoImageTag", seriesPrimaryImageTag = "SeriesPrimaryImageTag"
        case primaryImageAspectRatio = "PrimaryImageAspectRatio", userData = "UserData", people = "People"
        case mediaStreams = "MediaStreams", mediaSources = "MediaSources"
    }

    var title: String { name ?? "" }
    var kind: ItemKind { type ?? .other }
    var runtimeSeconds: Double { Ticks.seconds(runTimeTicks) }
    var resumeSeconds: Double { Ticks.seconds(userData?.playbackPositionTicks) }
    var isPlayed: Bool { userData?.played ?? false }
    var isFavorite: Bool { userData?.isFavorite ?? false }

    /// The premiere: a movie's release, an episode's air date.
    var releaseDate: Date? {
        guard let raw = premiereDate, raw.count >= 10 else { return nil }
        return Self.dayFormatter.date(from: String(raw.prefix(10)))
    }

    /// A movie or episode that isn't out yet: whatever a torrent index matches for it is something else.
    var isUnreleased: Bool {
        guard kind == .movie || kind == .episode, let releaseDate else { return false }
        return releaseDate > Date()
    }

    /// "Coming Feb 2028" (a movie card), "Airs Dec 20" (an episode), nil once it's out.
    var comingLabel: String? {
        guard isUnreleased, let releaseDate else { return nil }
        let sameYear = Calendar.current.isDate(releaseDate, equalTo: Date(), toGranularity: .year)
        if kind == .episode {
            return "Airs " + releaseDate.formatted(sameYear ? .dateTime.month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year())
        }
        return "Coming " + releaseDate.formatted(.dateTime.month(.abbreviated).year())
    }

    /// Remux looked this movie or episode up and found nothing to play: it answers with one stand-in
    /// source by that name.
    var hasNoStreams: Bool {
        guard let sources = mediaSources, sources.count == 1 else { return false }
        return sources[0].name == "No streams found" && sources[0].id == id
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        // The calendar day, as the viewer's own: "2028-02-17" is February 17 here, not the 16th.
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// How far through the item the viewer is, 0–1, or nil when it hasn't been started.
    var progress: Double? {
        guard runtimeSeconds > 0, resumeSeconds > 0 else { return nil }
        return min(1, resumeSeconds / runtimeSeconds)
    }

    /// "S1, E4" for an episode.
    var episodeLabel: String? {
        guard kind == .episode else { return nil }
        switch (parentIndexNumber, indexNumber) {
        case let (s?, e?): return "S\(s), E\(e)"
        case let (nil, e?): return "E\(e)"
        default: return nil
        }
    }
}

struct ItemsResponse: Codable, Sendable {
    var items: [BaseItem]
    var totalRecordCount: Int?

    enum CodingKeys: String, CodingKey { case items = "Items", totalRecordCount = "TotalRecordCount" }
}

struct PlaybackInfoResponse: Codable, Sendable {
    var mediaSources: [MediaSource]
    var playSessionId: String?
    var errorCode: String?

    enum CodingKeys: String, CodingKey {
        case mediaSources = "MediaSources", playSessionId = "PlaySessionId", errorCode = "ErrorCode"
    }
}

struct MediaSegment: Codable, Sendable, Hashable {
    var type: String
    var startTicks: Int64
    var endTicks: Int64

    enum CodingKeys: String, CodingKey { case type = "Type", startTicks = "StartTicks", endTicks = "EndTicks" }

    var start: Double { Ticks.seconds(startTicks) }
    var end: Double { Ticks.seconds(endTicks) }
}

struct MediaSegmentsResponse: Codable, Sendable {
    var items: [MediaSegment]
    enum CodingKeys: String, CodingKey { case items = "Items" }
}

struct AuthenticationResult: Codable, Sendable {
    struct User: Codable, Sendable {
        var id: String
        var name: String
        enum CodingKeys: String, CodingKey { case id = "Id", name = "Name" }
    }

    var accessToken: String
    var user: User

    enum CodingKeys: String, CodingKey { case accessToken = "AccessToken", user = "User" }
}

struct QuickConnectState: Codable, Sendable {
    var secret: String
    var code: String
    var authenticated: Bool

    enum CodingKeys: String, CodingKey { case secret = "Secret", code = "Code", authenticated = "Authenticated" }
}

/// The signed-in account for one server.
struct ServerSession: Codable, Hashable, Sendable {
    var serverURL: String
    var userId: String
    var userName: String
    var token: String
}
