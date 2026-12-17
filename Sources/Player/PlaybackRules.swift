import Foundation

/// The decisions about a play that can go wrong quietly: where to start, what position the server may
/// be told, whether Remux answered with the release that was asked for, and when a wait needs help.
enum PlaybackRules {
    /// Resume past 5 s and before 90%; otherwise start at the beginning.
    static let resumeMinimumSeconds: Double = 5
    static let resumeMaximumFraction: Double = 0.90

    static func resumeSeconds(saved: Double, runtime: Double) -> Double {
        guard saved > resumeMinimumSeconds else { return 0 }
        if runtime > 0, saved >= runtime * resumeMaximumFraction { return 0 }
        return saved
    }

    static func resumeSeconds(for item: BaseItem) -> Double {
        resumeSeconds(saved: item.resumeSeconds, runtime: item.runtimeSeconds)
    }

    /// The position a progress or stop report may carry: the engine's confirmed playhead (nil until
    /// playback proved itself, and never a seek still in flight). Without one it is the last position
    /// already reported, else where the play started, so a failed start never replaces the bookmark.
    /// Automatic reports never go backwards unless the viewer sought since the last landed report.
    static func reportablePosition(
        playhead: Double?, startPosition: Double, lastReported: Double?, soughtSinceLastReport: Bool
    ) -> Double {
        guard let playhead, playhead.isFinite else { return lastReported ?? startPosition }
        if let lastReported, playhead < lastReported, !soughtSinceLastReport { return lastReported }
        return max(0, playhead)
    }

    /// True when the viewer named a release and Remux answered with a different one (its probe failed
    /// and Remux fell back to another of the same resolution). An automatic answer's first source
    /// carries the item's own id and is never a fallback.
    static func didFallBack(requested: String?, itemId: String, answered: String) -> Bool {
        guard let requested, requested != itemId else { return false }
        return answered != requested
    }

    /// Remux answers a dead link with a short "no streams" clip and status 200. A long item whose
    /// stream is under a quarter of its runtime, and under 3 minutes, is that clip (or a sample), not the
    /// film. The ceiling keeps a short special whose listed runtime is wrong from being rejected.
    static func isPlaceholderClip(duration: Double, runtime: Double) -> Bool {
        runtime > 600 && duration > 0 && duration < min(runtime * 0.25, 180)
    }

    /// An end of file with much of the episode still to come: before 80% of the server's runtime, and
    /// over 2 minutes short of the file's own length. A torrent or link that closed early, never the
    /// episode finishing. A file whose length a long subtitle inflates still ends near the runtime.
    static func isEarlyEnd(position: Double, runtime: Double, duration: Double) -> Bool {
        runtime > 600 && position < runtime * 0.8 && (duration <= 0 || position < duration - 120)
    }

    /// Segment times are the item's, not the release's, so they skip by themselves only when they
    /// look right for this file: an intro or recap of 10 s to 3 min in the first third, credits of
    /// at least 10 s in the second half.
    static func isPlausibleSkip(_ segment: MediaSegment, duration: Double) -> Bool {
        let length = segment.end - segment.start
        guard duration > 0, segment.start >= 0, segment.end <= duration + 2, length >= 10 else { return false }
        switch segment.type.lowercased() {
        case "intro", "recap": return length <= 180 && segment.start < duration / 3
        case "outro": return segment.start >= duration * 0.5
        default: return false
        }
    }

    /// The release to try when the current one won't start or keeps stalling: Remux's warm runner-up
    /// when it names one, else the next release in server order that hasn't been tried, isn't the same
    /// torrent, and has a healthy swarm (25+ seeders) or isn't a torrent. A thin swarm is the last resort.
    static func nextRelease(
        in sources: [MediaSource], itemId: String, tried: Set<String>, standbyId: String? = nil
    ) -> MediaSource? {
        let triedHashes = Set(sources.filter { tried.contains($0.id) }.compactMap(infoHash))
        let candidates = sources.filter { source in
            source.id != itemId && !tried.contains(source.id)
                && infoHash(source).map { !triedHashes.contains($0) } ?? true
        }
        if let standbyId, let standby = candidates.first(where: { $0.id == standbyId }) { return standby }
        return candidates.first { !SourceLabel($0).isThinSwarm } ?? candidates.first
    }

    /// mpv's track id (1-based, counting only that type, in container order) for a Jellyfin stream
    /// index (which counts every stream). Nil when the index isn't one of the source's embedded
    /// streams of that type. External subtitles aren't in the container, so they don't count.
    static func mpvTrackId(forStreamIndex index: Int?, type: MediaStream.Kind, in source: MediaSource) -> Int? {
        guard let index, index >= 0 else { return nil }
        let embedded = (source.mediaStreams ?? [])
            .filter { $0.type == type && $0.isExternal != true }
            .sorted { $0.index < $1.index }
        return embedded.firstIndex { $0.index == index }.map { $0 + 1 }
    }

    /// The `aid` and `sid` libmpv opens a release with, from the viewer's preferences.
    ///
    /// Audio: the preferred language's tracks (never a commentary while another exists), the stereo
    /// one first when the sound is stereo, else the most channels; with no track in that language (or
    /// "original language"), the release's DefaultAudioStreamIndex, which Remux sets to the item's own
    /// language. Subtitles: off; forced only (a forced track in the subtitle or audio language); or
    /// always (a full track in the subtitle language). Streams Remux guessed from the file name don't
    /// follow the container's order, so those leave both choices to mpv's alang/slang.
    static func initialTracks(for source: MediaSource, preferences: PlaybackPreferences) -> (audio: String, subtitle: String) {
        guard source.remux?.source != "filename_guess" else {
            return ("auto", preferences.subtitleMode == .off ? "no" : "auto")
        }
        let embedded = (source.mediaStreams ?? []).filter { $0.isExternal != true }
        let audioStreams = embedded.filter { $0.type == .audio }
        let audioPick = preferredAudio(in: audioStreams, preferences: preferences)
            ?? source.defaultAudioStreamIndex.flatMap { index in audioStreams.first { $0.index == index } }
        let audio = audioPick.flatMap { mpvTrackId(forStreamIndex: $0.index, type: .audio, in: source) }.map(String.init) ?? "auto"

        let subtitles = embedded.filter { $0.type == .subtitle }
        let wanted = preferences.subtitleLanguage
        let subtitlePick: MediaStream?
        switch preferences.subtitleMode {
        case .off:
            subtitlePick = nil
        case .forced:
            let audioLanguage = audioPick?.language
            subtitlePick = subtitles.first { $0.isForced == true && PlaybackPreferences.language($0.language, is: wanted) }
                ?? subtitles.first { $0.isForced == true && ($0.language == nil || $0.language == audioLanguage) }
        case .always:
            let matching = subtitles.filter { PlaybackPreferences.language($0.language, is: wanted) }
            subtitlePick = matching.first { $0.isForced != true && !isHearingImpaired($0) }
                ?? matching.first { $0.isForced != true } ?? matching.first
        }
        let subtitle = subtitlePick.flatMap { mpvTrackId(forStreamIndex: $0.index, type: .subtitle, in: source) }.map(String.init) ?? "no"
        return (audio, subtitle)
    }

    /// The audio track for the viewer's language and speakers, or nil when none is in that language.
    static func preferredAudio(in streams: [MediaStream], preferences: PlaybackPreferences) -> MediaStream? {
        let language = streams.filter { PlaybackPreferences.language($0.language, is: preferences.audioLanguage) }
        let main = language.filter { !isCommentary($0) }
        let candidates = main.isEmpty ? language : main
        guard !candidates.isEmpty else { return nil }
        let ordered = candidates.sorted { $0.index < $1.index }
        switch preferences.speakers {
        case .stereo:
            return ordered.first { ($0.channels ?? 0) == 2 } ?? ordered.first { $0.isDefault == true } ?? ordered.first
        case .surround:
            return ordered.max { ($0.channels ?? 0) < ($1.channels ?? 0) }
        }
    }

    static func isCommentary(_ stream: MediaStream) -> Bool {
        [stream.title, stream.displayTitle].compactMap { $0?.lowercased() }.contains { $0.contains("comment") }
    }

    static func isHearingImpaired(_ stream: MediaStream) -> Bool {
        stream.isHearingImpaired == true
            || [stream.title, stream.displayTitle].compactMap { $0?.lowercased() }.contains { $0.contains("sdh") || $0.contains("hearing") }
    }

    static func infoHash(_ source: MediaSource) -> String? {
        source.remux?.providerInfo?.descriptor?.torrent?.infoHash?.lowercased()
    }

    /// A gateway error or dropped connection can indicate a temporary server restart.
    static func looksLikeServerRestart(_ error: Error) -> Bool {
        if let status = (error as? JellyfinError)?.status { return [502, 503, 504, 530].contains(status) }
        guard let code = (error as? URLError)?.code else { return false }
        return [.cannotConnectToHost, .networkConnectionLost, .cannotParseResponse, .badServerResponse].contains(code)
    }

    /// One plain sentence for a failed PlaybackInfo. The server's own words go to the API log.
    static func startFailureMessage(for error: Error, host: String) -> String {
        if case JellyfinError.http(let status, let message) = error {
            switch status {
            case 500 where message.lowercased().contains("probe"):
                return "None of the releases would start."
            case 500:
                return "The server couldn't start this video."
            case 502, 503, 504, 530:
                return "The server's connection is down. Try again in a minute."
            case 404 where message.lowercased().contains("no longer listed"):
                return "That release is no longer listed. Pick another source."
            case 404:
                return "The server doesn't have this video any more."
            default:
                // The server's own words (a 400's parser error, say) go to the detail line, not here.
                return "The server couldn't start this video."
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return "The server took too long to find a release. Try again, or try another source."
            case .cannotParseResponse, .badServerResponse, .networkConnectionLost:
                // A connection cut while the server was still looking (seen on a cold pick at ~45 s).
                return "The server stopped answering while it looked for this release. Try again, or try another source."
            default:
                break
            }
        }
        return JellyfinError.viewerMessage(for: error, host: host)
    }
}

/// When a wait gets help. A start with no first frame offers another source after 20 s and switches
/// on its own after 30 s; a stall during playback offers after 15 s and switches after 45 s. The
/// automatic switch happens once per play.
enum StallAdvice: Equatable, Sendable {
    case none
    case offerAnotherSource
    case switchSource

    static let startOfferSeconds: Double = 20
    static let startSwitchSeconds: Double = 30
    static let stallOfferSeconds: Double = 15
    static let stallSwitchSeconds: Double = 45

    static func forStart(waitingFor seconds: Double, autoSwitchUsed: Bool) -> StallAdvice {
        if seconds >= startSwitchSeconds, !autoSwitchUsed { return .switchSource }
        return seconds >= startOfferSeconds ? .offerAnotherSource : .none
    }

    static func forStall(stalledFor seconds: Double, autoSwitchUsed: Bool) -> StallAdvice {
        if seconds >= stallSwitchSeconds, !autoSwitchUsed { return .switchSource }
        return seconds >= stallOfferSeconds ? .offerAnotherSource : .none
    }
}

/// The words for a wait, from what the server and the player report.
enum WaitText {
    /// "6.4 MB/s".
    static func speed(_ bytesPerSecond: Double?) -> String? {
        guard let bytesPerSecond, bytesPerSecond > 0 else { return nil }
        let mb = bytesPerSecond / 1_000_000
        if mb < 0.1 { return "\(max(1, Int(bytesPerSecond / 1000))) KB/s" }
        return mb >= 10 ? String(format: "%.0f MB/s", mb) : String(format: "%.1f MB/s", mb)
    }

    /// While PlaybackInfo runs: Remux's own progress when it reports one, else elapsed time.
    static func finding(elapsed: Double, remux: RemuxStartProgress?) -> PlaybackWaitStatus {
        if let remux, let phase = remux.phase?.lowercased() {
            let attempt = remux.attempt.map { a in remux.of.map { "\(a) of \($0)" } ?? "\(a)" }
            var detail = [remux.release].compactMap { $0 }
            if let peers = remux.peers { detail.append(peers == 1 ? "1 peer" : "\(peers) peers") }
            if let speed = speed(remux.downloadBps) { detail.append(speed) }
            let title: String = switch phase {
            case "listing": "Finding releases…"
            case "probing": attempt.map { "Checking release \($0)…" } ?? "Checking the release…"
            case "opening": "Opening the release…"
            case "ready": "Starting…"
            case "failed": attempt.map { "Release \($0) didn't start, trying the next…" } ?? "Trying the next release…"
            default: "Finding the best release…"
            }
            return PlaybackWaitStatus(title: title, detail: detail.isEmpty ? nil : detail.joined(separator: " · "))
        }
        return PlaybackWaitStatus(title: "Preparing video…", detail: elapsed < 8 ? nil : "\(Int(elapsed)) s")
    }

    /// After PlaybackInfo, until the first frame. The release itself is named on the line above.
    static func opening(stats: NetworkStats, peers: Int?, isSwitch: Bool) -> PlaybackWaitStatus {
        guard let rate = speed(stats.bytesPerSecond) else {
            if let peers, peers > 0 { return PlaybackWaitStatus(title: "Connecting to \(peers == 1 ? "1 peer" : "\(peers) peers")", detail: nil) }
            return PlaybackWaitStatus(title: isSwitch ? "Switching…" : "Connecting…", detail: nil)
        }
        let title = stats.fillPercent.map { "Buffering \($0)%" } ?? "Buffering"
        return PlaybackWaitStatus(title: title, detail: rate)
    }

    /// The buffering pill: "Buffering · 2.1 MB/s · 4 s ahead · 34 peers".
    static func stall(stats: NetworkStats, peers: Int?) -> PlaybackWaitStatus {
        var parts: [String] = []
        if let rate = speed(stats.bytesPerSecond) { parts.append(rate) }
        if let ahead = stats.secondsAhead, ahead >= 1 { parts.append("\(Int(ahead)) s ahead") }
        if let peers { parts.append(peers == 1 ? "1 peer" : "\(peers) peers") }
        let title = stats.fillPercent.map { "Buffering \($0)%" } ?? "Buffering"
        return PlaybackWaitStatus(title: title, detail: parts.isEmpty ? nil : parts.joined(separator: " · "))
    }
}
