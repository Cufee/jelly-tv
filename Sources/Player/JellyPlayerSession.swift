import Foundation

/// JellyTV's libmpv engine as the shared player sees it. Viewer seeks and track picks pass through
/// here so the controller keeps its report bookkeeping (a sought position may move the bookmark back)
/// and remembers the viewer's languages; Play also answers "Still watching?".
@MainActor
final class JellyPlayerEngine: PlayerEngine {
    unowned let controller: PlaybackController
    private var engine: any PlaybackEngine { controller.engine }

    init(controller: PlaybackController) {
        self.controller = controller
    }

    /// mpv can report a paused stream as buffering; the viewer paused it, so it isn't a stall.
    var status: PlaybackStatus {
        let status = engine.status
        return status == .buffering && engine.isPaused ? .paused : status
    }
    var currentTime: Double { engine.currentTime }
    var displayDuration: Double { engine.displayDuration }
    var isPaused: Bool { engine.isPaused }
    var eofReached: Bool { engine.eofReached }
    /// Remux has answered and libmpv is opening the stream (the search before is `isStartingStream`).
    var isAwaitingFirstFrame: Bool { controller.phase == .opening }
    var bufferingPercent: Int? { engine.bufferingPercent }
    var preferredDisplayCriteria: DisplayCriteria? { engine.preferredDisplayCriteria }
    var audioTracks: [MediaTrack] { engine.audioTracks.map(shown) }
    var subtitleTracks: [MediaTrack] { engine.subtitleTracks.map(shown) }

    func makeVideoSurface() -> PlayerSurfaceView { engine.makeVideoSurface() }

    func play() {
        // At the end of the file with Up Next counting down (such as answering "Still Watching?"),
        // Play carries on: the countdown starts the next episode instead of the file replaying from 0.
        if engine.eofReached, controller.countdownSeconds != nil { return }
        engine.play()
    }

    func pause() { engine.pause() }

    func togglePlayPause() {
        if engine.isPaused { play() } else { pause() }
    }

    func seek(to seconds: Double) {
        engine.seek(to: seconds)
        controller.noteSeek()
    }

    func seekForSkip(to seconds: Double) {
        engine.seekForSkip(to: seconds)
        controller.noteSeek()
    }

    func seekRelative(by deltaSeconds: Double) {
        engine.seekRelative(by: deltaSeconds)
        controller.noteSeek()
    }

    /// A track picked here sticks: it becomes the language for every title after this one.
    func selectAudioTrack(id: String) {
        engine.selectAudioTrack(id: id)
        if let track = engine.audioTracks.first(where: { $0.id == id }) { controller.rememberAudio(track) }
        controller.notePlaybackStateChanged()
    }

    func selectSubtitleTrack(id: String?) {
        engine.selectSubtitleTrack(id: id)
        controller.rememberSubtitle(id.flatMap { id in engine.subtitleTracks.first { $0.id == id } })
        controller.notePlaybackStateChanged()
    }

    func setSubtitlesRaised(_ raised: Bool) { engine.setSubtitlesRaised(raised) }

    /// The server's facts for a track ("English · Dolby Digital · 5.1") when it knows them and no sibling
    /// track shares them, else libmpv's (which carries the track's own title, such as "Commentary").
    private func shown(_ track: MediaTrack) -> MediaTrack {
        MediaTrack(
            id: track.id, title: title(track), languageCode: track.languageCode, isSelected: track.isSelected,
            isSubtitle: track.isSubtitle, isForced: track.isForced
        )
    }

    private func title(_ track: MediaTrack) -> String {
        let siblings = track.isSubtitle ? engine.subtitleTracks : engine.audioTracks
        if let title = controller.streamTitle(for: track), !title.isEmpty,
           !siblings.contains(where: { $0.id != track.id && controller.streamTitle(for: $0) == title }) {
            return title
        }
        let own = track.title.isEmpty ? (track.languageCode ?? "Track") : track.title
        let twins = siblings.filter { ($0.title.isEmpty ? ($0.languageCode ?? "Track") : $0.title) == own }
        guard twins.count > 1, let n = twins.firstIndex(where: { $0.id == track.id }) else { return own }
        return "\(own) (\(n + 1))"
    }
}

/// JellyTV's playback (`PlaybackController` against Remux) as the shared player sees it.
@MainActor
final class JellyPlayerSession: PlayerSession {
    let controller: PlaybackController
    let engine: any PlayerEngine
    private weak var appState: AppState?
    private var remoteHandler: (@MainActor (RemoteCommand) -> Void)?

    init(controller: PlaybackController, appState: AppState) {
        self.controller = controller
        self.engine = JellyPlayerEngine(controller: controller)
        self.appState = appState
    }

    private var current: BaseItem { controller.current }

    // MARK: What is on screen

    var playingItemID: String? { current.id }

    var playingTitles: PlayerTitles? {
        Self.titles(current, detail: controller.playingLabel?.title)
    }

    /// While the release opens, its add-on, quality and seeders sit under the title.
    var startingTitles: PlayerTitles {
        let label = controller.phase == .opening ? controller.playingLabel : nil
        let detail = label.map { label in
            [label.title, label.seeders.map { $0 == 1 ? "1 seeder" : "\($0) seeders" }].compactMap { $0 }.joined(separator: " · ")
        }
        return Self.titles(current, detail: detail)
    }

    /// Series name over episode number and title, or the film's year over its title.
    static func titles(_ item: BaseItem, detail: String?) -> PlayerTitles {
        if item.kind == .episode {
            return PlayerTitles(
                title: item.seriesName,
                subtitle: [item.episodeLabel, item.title].compactMap { $0 }.joined(separator: " · "),
                detail: detail
            )
        }
        return PlayerTitles(title: item.productionYear.map(String.init), subtitle: item.title, detail: detail)
    }

    var errorContext: String? {
        let titles = Self.titles(current, detail: nil)
        return [titles.title, titles.subtitle].compactMap { $0 }.joined(separator: "  ·  ")
    }

    /// Full-size art: Remux serves original backdrops when asked for more than 1280 px. Softened like a
    /// still, so it reads as a backdrop and can't be mistaken for a frozen picture.
    var backdrop: TVArtwork? {
        controller.client.backdropURL(current).map { TVArtwork(url: $0, isStill: true) }
    }

    var isStartingStream: Bool { controller.phase == .findingRelease }
    var loadingStatus: PlaybackWaitStatus { controller.waitStatus }
    var bufferingStatus: PlaybackWaitStatus { controller.stallStatus }

    // MARK: Errors

    var errorMessage: String? {
        guard controller.phase == .failed else { return nil }
        return controller.failureMessage ?? "The stream stopped. Try again to pick up where it stopped."
    }

    var errorDetail: String? { controller.phase == .failed ? controller.failureDetail : nil }
    var errorTitle: String { current.kind == .episode ? "Couldn't Play This Episode" : "Couldn't Play This Movie" }
    func retry() { controller.retry() }

    // MARK: Sources

    /// Automatic is always a choice, so the Sources circle is always on the bar.
    var canChangeSource: Bool { true }
    var notice: PlayerNotice? { controller.notice.map { PlayerNotice(id: $0.id.uuidString, text: $0.text) } }
    func sourcesPanelOpened() { Task { await controller.loadSourcesIfNeeded() } }

    /// A slow start opens the list; a long stall and the error card go straight to the release on offer.
    func changeSourceRequested(from origin: PlayerChangeSourceOrigin) -> Bool {
        origin == .loading ? false : controller.tryAnotherSource()
    }

    /// A cold torrent often needs this long, and Automatic already tries the next release once.
    var loadingChangeSourceDelay: Double { 20 }
    /// The wait counts from when Remux has answered: while it is still searching, another release
    /// would only restart the search.
    var offersChangeSourceWhileFinding: Bool { false }
    var stallChangeSourceDelay: Double { 15 }

    // MARK: Episodes

    var hasEpisodes: Bool { !controller.episodeRun.isEmpty }

    var upNext: PlayerUpNext? {
        guard let next = controller.nextEpisode, !controller.endedEarly else { return nil }
        let backHint = (controller.countdownSkipsCredits && controller.countdownSeconds != nil ? "Back to watch credits" : "Back to dismiss")
        return PlayerUpNext(
            title: [next.episodeLabel, next.title].compactMap { $0 }.joined(separator: " · "),
            shortLabel: next.episodeLabel ?? "the next episode",
            artwork: TVArtwork(url: controller.client.thumbURL(next)),
            backHint: backHint
        )
    }

    private var previousEpisode: BaseItem? {
        guard let index = controller.episodeRun.firstIndex(where: { $0.id == current.id }), index > 0 else { return nil }
        return controller.episodeRun[index - 1]
    }

    var previousShortLabel: String? { previousEpisode?.episodeLabel }
    func playNext() { controller.playNext() }

    func playPreviousOrRestart() {
        if let previous = previousEpisode {
            controller.play(episode: previous)
        } else {
            engine.seek(to: 0)
        }
    }

    var autoNextPhase: PlayerAutoNextPhase {
        switch controller.autoNext.state {
        case .idle: .idle
        case .countdown(let seconds): .countdown(secondsRemaining: seconds)
        case .dismissed: .dismissed
        case .advancing: .advancing
        }
    }

    /// The kit asks "Still Watching?" once this many episodes in a row started by themselves.
    var stillWatchingAfter: Int? {
        let prefs = controller.preferences
        return prefs.asksStillWatching ? prefs.stillWatchingEpisodes : nil
    }
    /// From the credits (the Outro, else the last 30 s) the card offers the next episode early.
    var upNextOffered: Bool? { controller.showsUpNext }
    func autoNextRewound() { controller.autoNextRewound() }
    func autoNextSeekSent() { controller.autoNextSeekSent() }
    func autoNextRewindCancelled() { controller.autoNextRewindCancelled() }

    func dismissAutoNext() { controller.dismissUpNext() }

    // MARK: Skipping

    var skipMode: PlayerSkipMode {
        switch controller.preferences.skipMode {
        case .off: .off
        case .button: .button
        case .auto: .auto
        }
    }

    /// With skipping automatic, only segments that look right skip by themselves: a bad segment that
    /// covers half the episode stays a button, so it can't throw the viewer past it.
    var skipSegments: [PlayerSkipSegment] {
        let duration = engine.displayDuration
        return controller.skippableSegments.map { segment in
            PlayerSkipSegment(
                key: "\(current.id)/\(segment.startTicks)", start: segment.start,
                end: duration > 0 ? min(segment.end, duration) : segment.end,
                title: "Skip \(Self.segmentName(segment))",
                autoSkips: PlaybackRules.isPlausibleSkip(segment, duration: duration)
            )
        }
    }

    /// Every intro, recap and credits segment Remux knows, also credits that run to the end.
    var timelineMarkers: [PlayerTimelineMarker] {
        controller.segments
            .filter { ["intro", "outro", "recap"].contains($0.type.lowercased()) }
            .map { PlayerTimelineMarker(start: $0.start, end: $0.end) }
    }

    static func segmentName(_ segment: MediaSegment) -> String {
        switch segment.type.lowercased() {
        case "recap": "Recap"
        case "outro": "Credits"
        default: "Intro"
        }
    }

    var autoSkipUndoSeconds: Double? { 8 }

    // MARK: Preferences

    var playbackRate: Float { controller.engine.rate }
    func setPlaybackRate(_ rate: Float) { controller.engine.setRate(rate) }

    // MARK: Lifecycle and system

    func noteViewerActivity() {}
    func closePlayer() { appState?.closePlayer() }

    func activateRemoteCommands(_ handler: @escaping @MainActor (RemoteCommand) -> Void) {
        remoteHandler = handler
        NowPlayingCoordinator.shared.activate { command, _ in handler(command) }
    }

    func deactivateRemoteCommands() { NowPlayingCoordinator.shared.deactivate() }

    func updateNowPlaying(currentTime: Double, duration: Double, isPlaying: Bool) {
        let titles = Self.titles(current, detail: nil)
        NowPlayingCoordinator.shared.updateNowPlaying(
            title: current.kind == .episode ? (current.seriesName ?? current.title) : current.title,
            subtitle: current.kind == .episode ? titles.subtitle : nil,
            currentTime: currentTime,
            duration: duration,
            isPlaying: isPlaying && controller.phase == .playing,
            rate: controller.engine.rate
        )
    }

    func setKeepAwake(_ awake: Bool) {
        playbackLog.info("screen stays awake: \(awake ? "yes" : "no", privacy: .public)")
        NowPlayingCoordinator.shared.keepScreenAwake(awake)
    }

    func playbackDidStart() { NowPlayingCoordinator.shared.reassertAudioSession() }

    /// Away, the TV leaves HDR or 24 Hz for whatever else it shows.
    var holdsDisplayMode: Bool { !controller.isParked }
    /// The error card is the menu's mode too: the next release may not match the failed one's.
    var releasesDisplayModeOnError: Bool { true }
    /// Back from Home the player waits paused; the TV may sleep until Play.
    var sleepsUntilPlayAfterReturn: Bool { true }

    /// A panel is open (the Episodes row, Sources, Settings, Playback Speed): Up Next's countdown waits, so it
    /// can't move on while the viewer chooses.
    func autoNextHeldChanged(_ held: Bool) { controller.holdsAutoNext = held }

    /// Away, nothing streams or holds the speakers: the server gets Stopped with the position, the
    /// stream closes, and the audio goes back to other apps. Back, the stream reopens at the same second,
    /// paused; after a long absence, the title's page with Resume opens instead.
    func appActiveChanged(_ isActive: Bool) {
        guard let appState else { return }
        if !isActive {
            if !controller.engine.isPaused { controller.engine.pause() }
            controller.park()
            appState.noteParked(controller)
            NowPlayingCoordinator.shared.deactivate()
            return
        }
        appState.clearParked()
        if controller.unpark() {
            if let remoteHandler { activateRemoteCommands(remoteHandler) }
        } else {
            let id = current.id
            appState.closePlayer()
            appState.launchDetailId = id
        }
    }
}
