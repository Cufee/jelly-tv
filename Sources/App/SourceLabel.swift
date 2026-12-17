import Foundation

/// Where a release comes from and what it is, in the viewer's words: "Torrentio · 1080p · HEVC · HDR10"
/// over "4.2 GB · 312 seeders · Torrent". Read from Remux's structured `Release` when the server sends
/// it, else from its provider info and the source's own streams, never from the display name alone.
struct SourceLabel: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case torrent, web, unknown
        /// Served through a debrid service; `cached` when the service already holds the file.
        case debrid(cached: Bool)
    }

    var addon: String?
    var kind: Kind
    var host: String?
    var resolution: String?
    var hdr: String?
    var codec: String?
    var sizeBytes: Int64?
    var seeders: Int?
    var filename: String?
    /// "EAC3 5.1 English + Hindi": the first audio track in full, then the other languages.
    var audio: String?
    /// Audio languages as the server tags or names them ("eng", "English"); empty when unknown.
    var audioLanguages: [String]
    var probed: Bool
    var remembered: Bool
    var standby: Bool

    init(_ source: MediaSource) {
        let release = source.remux?.release
        let info = source.remux?.providerInfo
        let video = source.mediaStreams?.first { $0.type == .video }
        let nameLines = (source.name ?? "").split(separator: "\n").map(String.init)

        addon = release?.addon ?? info?.source ?? nameLines.first
        switch release?.kind {
        case "torrent": kind = .torrent
        case "web": kind = .web
        default:
            if info?.descriptor?.torrent != nil {
                kind = .torrent
            } else if let service = info?.serviceId, !service.isEmpty {
                kind = .debrid(cached: info?.serviceCached ?? false)
            } else if info != nil {
                kind = .web
            } else {
                kind = .unknown
            }
        }
        // Some providers put the host in brackets before the file name.
        host = release?.host ?? nameLines.lazy.compactMap(Self.bracketedHost).first
        // Remux says "2160p"; the rest of the app says "4K".
        resolution = release?.resolution.map { Self.resolutionToken($0) ?? $0 }
            ?? video?.height.flatMap(Self.resolution(height:))
            ?? ([info?.filename] + nameLines.dropFirst().map(Optional.some)).lazy.compactMap { $0.flatMap(Self.resolutionToken) }.first
        hdr = (release?.hdr ?? video?.videoRange).flatMap(Self.hdrName)
        codec = (release?.videoCodec ?? video?.codec).map(Self.codecName)
        sizeBytes = release?.sizeBytes ?? source.size ?? info?.size
        seeders = release?.seeders ?? info?.seeders
        filename = info?.filename
        probed = release?.probed ?? (source.remux?.source.map { $0 != "filename_guess" } ?? false)
        // The release's own audio list when Remux gives one (probed, or guessed from the add-on and
        // name); else the source's streams.
        let releaseTracks = (release?.audioTracks ?? []).enumerated().map { offset, track in
            MediaStream(index: track.index ?? offset, type: .audio, codec: track.codec, language: track.language,
                        title: track.title, channels: track.channels)
        }
        let sourceTracks = source.mediaStreams?.filter { $0.type == .audio } ?? []
        let audioStreams = releaseTracks.isEmpty ? sourceTracks : releaseTracks
        let listed = release?.audioLanguages ?? []
        audio = Self.audioSummary(
            streams: audioStreams,
            languages: listed.isEmpty ? (info?.languages ?? []) : listed,
            description: info?.description
        )
        audioLanguages = !listed.isEmpty ? listed
            : audioStreams.isEmpty ? (info?.languages ?? []) : audioStreams.compactMap(\.language)
        remembered = release?.remembered ?? false
        standby = release?.standby ?? false
    }

    /// "Torrentio · 1080p · HEVC · Dolby Vision".
    var title: String {
        [addon, resolution, codec, hdr].compactMap { $0 }.joined(separator: " · ")
    }

    /// "4.2 GB · 312 seeders · Torrent".
    var detail: String {
        var parts: [String] = []
        if let sizeBytes, sizeBytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file))
        }
        if let seeders { parts.append(seeders == 1 ? "1 seeder" : "\(seeders) seeders") }
        switch kind {
        case .torrent: parts.append("Torrent")
        case .web: parts.append(host.map { "Web · \($0)" } ?? "Web link")
        case .debrid(let cached): parts.append(cached ? "Cached on debrid" : "Debrid")
        case .unknown: break
        }
        if let audio { parts.append(audio) }
        return parts.joined(separator: " · ")
    }

    /// True when the release's audio languages are known and `code` (ISO 639-2) isn't among them.
    func lacksAudio(in code: String) -> Bool {
        // "mul" (more than listed) or "und" (untagged) may be any language.
        guard !code.isEmpty, !audioLanguages.isEmpty,
              !audioLanguages.contains(where: { ["mul", "und"].contains($0.lowercased()) }) else { return false }
        return !audioLanguages.contains { PlaybackPreferences.language($0, is: code) }
    }

    /// Remux ranks releases under 25 seeders lower; they often stall.
    var isThinSwarm: Bool { kind == .torrent && (seeders ?? 0) < 25 }

    var kindSymbol: String {
        switch kind {
        case .torrent: "arrow.down.circle"
        case .web: "globe"
        case .debrid: "icloud"
        case .unknown: "film"
        }
    }

    /// "1080p" or "4K" out of a release name, never the whole line around it.
    static func resolutionToken(_ text: String) -> String? {
        guard let range = text.range(of: #"(?i)(?<![\p{L}\p{N}])(\d{3,4}p|4k)(?![\p{L}\p{N}])"#, options: .regularExpression) else { return nil }
        let token = text[range].lowercased()
        return token == "2160p" || token == "4k" ? "4K" : token
    }

    /// "PixelDrain" from a line that starts "[PixelDrain]".
    static func bracketedHost(_ line: String) -> String? {
        guard let range = line.range(of: #"^\[([A-Za-z][A-Za-z0-9 .-]{1,24})\]"#, options: .regularExpression) else { return nil }
        return String(line[range].dropFirst().dropLast())
    }

    static func resolution(height: Int) -> String? {
        switch height {
        case 2000...: "4K"
        case 1000..<2000: "1080p"
        case 700..<1000: "720p"
        case 1..<700: "\(height)p"
        default: nil
        }
    }

    static func hdrName(_ raw: String) -> String? {
        switch raw.lowercased() {
        case "dv", "dovi", "dolbyvision": "Dolby Vision"
        case "hdr10", "hdr": "HDR10"
        case "hdr10+", "hdr10plus": "HDR10+"
        case "hlg": "HLG"
        default: nil
        }
    }

    /// Each audio language once, with its first track's codec and channels: "English DTS 5.1,
    /// Russian AC3 5.1". Without probed tracks, the add-on's language list or the language lines of its
    /// description.
    static func audioSummary(streams: [MediaStream], languages: [String], description: String?) -> String? {
        if !streams.isEmpty {
            var seen: [String] = []
            var groups: [String] = []
            for stream in streams {
                let name = stream.language.flatMap(languageName)
                let key = name ?? "?"
                guard !seen.contains(key) else { continue }
                seen.append(key)
                groups.append([name, stream.codec.map(audioCodecName), stream.channels.map(channelLayout)]
                    .compactMap { $0 }.joined(separator: " "))
            }
            // Languages Remux lists beyond the tracks it knows (a guessed track, or "mul").
            for raw in languages {
                if raw.lowercased() == "mul" {
                    if !seen.contains("more") { seen.append("more"); groups.append("more") }
                } else if let name = languageName(raw), !seen.contains(name) {
                    seen.append(name)
                    groups.append(name)
                }
            }
            let shown = groups.filter { !$0.isEmpty }
            guard !shown.isEmpty else { return nil }
            return shown.prefix(3).joined(separator: ", ") + (shown.count > 3 ? " +\(shown.count - 3)" : "")
        }
        let listed = languages.compactMap(languageName)
        if !listed.isEmpty { return listed.prefix(3).joined(separator: ", ") }
        let lines = (description ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let named = lines.filter { Self.knownLanguages.contains($0.lowercased()) }
        return named.isEmpty ? nil : named.prefix(3).joined(separator: ", ")
    }

    private static let knownLanguages: Set<String> = [
        "english", "hindi", "tamil", "telugu", "malayalam", "kannada", "bengali", "spanish", "french", "german",
        "italian", "japanese", "korean", "chinese", "russian", "portuguese", "arabic", "turkish", "multi", "dual audio",
    ]

    static func languageName(_ raw: String) -> String? {
        let code = raw.trimmingCharacters(in: .whitespaces)
        guard !code.isEmpty, code.lowercased() != "und" else { return nil }
        if code.count > 3 { return code.prefix(1).uppercased() + code.dropFirst() }
        return Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code.uppercased()
    }

    static func audioCodecName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "truehd": "TrueHD"
        case "dts", "dca": "DTS"
        case "eac3": "EAC3"
        case "ac3": "AC3"
        case "aac": "AAC"
        case "flac": "FLAC"
        case "opus": "Opus"
        default: raw.uppercased()
        }
    }

    static func channelLayout(_ channels: Int) -> String {
        switch channels {
        case 1: "Mono"
        case 2: "Stereo"
        case 6: "5.1"
        case 8: "7.1"
        default: "\(channels) ch"
        }
    }

    static func codecName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "hevc", "h265", "x265": "HEVC"
        case "h264", "avc", "x264": "H.264"
        case "av1": "AV1"
        default: raw.uppercased()
        }
    }
}
