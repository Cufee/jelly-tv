import Foundation

/// `GET /remux/playback/progress?ItemId=`: what Remux is doing while PlaybackInfo blocks (listing
/// releases, probing one, opening it). Coming in Remux; a 404 means this server doesn't have it yet.
struct RemuxStartProgress: Decodable, Equatable, Sendable {
    var phase: String?
    var attempt: Int?
    var of: Int?
    /// The release being tried, as a short label.
    var release: String?
    var peers: Int?
    var downloadBps: Double?
    var elapsed: Double?

    enum CodingKeys: String, CodingKey {
        case phase = "Phase", attempt = "Attempt", of = "Of", release = "Release", peers = "Peers"
        case downloadBps = "DownloadBps", elapsed = "Elapsed"
    }

    init(phase: String? = nil, attempt: Int? = nil, of: Int? = nil, release: String? = nil,
         peers: Int? = nil, downloadBps: Double? = nil, elapsed: Double? = nil) {
        self.phase = phase
        self.attempt = attempt
        self.of = of
        self.release = release
        self.peers = peers
        self.downloadBps = downloadBps
        self.elapsed = elapsed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        phase = try? c.decodeIfPresent(String.self, forKey: .phase)
        attempt = try? c.decodeIfPresent(Int.self, forKey: .attempt)
        of = try? c.decodeIfPresent(Int.self, forKey: .of)
        release = RemuxReleaseText.decode(c, .release)
        peers = RemuxPeers.decode(c, .peers)?.live
        downloadBps = try? c.decodeIfPresent(Double.self, forKey: .downloadBps)
        elapsed = try? c.decodeIfPresent(Double.self, forKey: .elapsed)
    }
}

/// `GET /remux/playback/{PlaySessionId}/stats`: the torrent behind a playing stream, and the runner-up
/// release Remux keeps warm. Coming in Remux; a 404 means this server doesn't have it yet.
struct RemuxSessionStats: Decodable, Equatable, Sendable {
    struct Standby: Equatable, Sendable {
        var mediaSourceId: String
        var release: String?
    }

    var kind: String?
    var livePeers: Int?
    var seenPeers: Int?
    var downloadBps: Double?
    var bufferedAheadBytes: Int64?
    var standby: Standby?

    enum CodingKeys: String, CodingKey {
        case kind = "Kind", peers = "Peers", downloadBps = "DownloadBps"
        case bufferedAheadBytes = "BufferedAheadBytes", standby = "Standby"
    }

    private enum StandbyKeys: String, CodingKey { case mediaSourceId = "MediaSourceId", release = "Release" }

    init(kind: String? = nil, livePeers: Int? = nil, seenPeers: Int? = nil, downloadBps: Double? = nil,
         bufferedAheadBytes: Int64? = nil, standby: Standby? = nil) {
        self.kind = kind
        self.livePeers = livePeers
        self.seenPeers = seenPeers
        self.downloadBps = downloadBps
        self.bufferedAheadBytes = bufferedAheadBytes
        self.standby = standby
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        let peers = RemuxPeers.decode(c, .peers)
        livePeers = peers?.live
        seenPeers = peers?.seen
        downloadBps = try? c.decodeIfPresent(Double.self, forKey: .downloadBps)
        bufferedAheadBytes = try? c.decodeIfPresent(Int64.self, forKey: .bufferedAheadBytes)
        if let s = try? c.nestedContainer(keyedBy: StandbyKeys.self, forKey: .standby),
           let id = try? s.decode(String.self, forKey: .mediaSourceId) {
            standby = Standby(mediaSourceId: id, release: RemuxReleaseText.decode(s, .release))
        }
    }
}

/// `Release` is a label string, or Remux's structured release; either way the player shows one line.
private enum RemuxReleaseText {
    static func decode<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> String? {
        if let text = try? c.decodeIfPresent(String.self, forKey: key) { return text }
        guard let release = try? c.decodeIfPresent(RemuxSourceInfo.Release.self, forKey: key) else { return nil }
        let parts = [release.addon, release.resolution, release.hdr.flatMap(SourceLabel.hdrName)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// `Peers` is `{Live, Seen}`, or a plain count.
private enum RemuxPeers {
    private enum Keys: String, CodingKey { case live = "Live", seen = "Seen" }

    static func decode<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> (live: Int?, seen: Int?)? {
        if let count = try? c.decodeIfPresent(Int.self, forKey: key) { return (count, nil) }
        guard let nested = try? c.nestedContainer(keyedBy: Keys.self, forKey: key) else { return nil }
        return (try? nested.decodeIfPresent(Int.self, forKey: .live), try? nested.decodeIfPresent(Int.self, forKey: .seen))
    }
}
