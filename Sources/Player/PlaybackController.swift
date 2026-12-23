import Foundation
import Observation

/// One open player: resolves the stream with PlaybackInfo, drives libmpv, reports progress, switches
/// releases, and knows what the viewer is waiting for. The player shows the moment this exists; the
/// work happens behind it, and every async step checks `generation` so a cancelled or replaced start
/// changes nothing.
@MainActor
@Observable
final class PlaybackController: Identifiable {
    enum Phase: Equatable {
        /// PlaybackInfo is running: Remux is ranking and probing releases.
        case findingRelease
        /// The stream is opening in libmpv; no frame yet.
        case opening
        case playing
        case failed
    }

    /// Why the current start began, which decides what the wait says and whether the old picture stays.
    enum StartKind: Equatable { case first, retry, sourceSwitch, nextEpisode, resume }

    /// A one-off message for the viewer ("That release didn't start. Playing … instead.").
    struct Notice: Equatable {
        let id = UUID()
        let text: String
    }

    /// libmpv stays initialised (Vulkan, decoder) across players; only the first one pays for it.
    static let sharedEngine = MPVPlaybackEngine()

    let id = UUID()
    /// What the viewer chose to play. `current` moves on when Up Next starts the next episode.
    let item: BaseItem
    private(set) var current: BaseItem
    let client: JellyfinClient
    let engine: any PlaybackEngine
    var onFinish: (() -> Void)?
    /// The player's bar is up: live server figures are worth fetching.
    var hudVisible = false

    private(set) var phase: Phase = .findingRelease
    private(set) var startKind: StartKind = .first
    private(set) var phaseStartedAt = Date()
    /// Advanced by the monitor twice a second, so waits measured against it redraw.
    private(set) var clock = Date()
    private(set) var failureMessage: String?
    /// The server's own words behind a failed start, for the error card's small detail line.
    private(set) var failureDetail: String?

    /// Every release PlaybackInfo listed for this item, in Remux's order (the first is the auto pick).
    private(set) var sources: [MediaSource] = []
    private(set) var isLoadingSources = false
    /// The release actually streaming.
    private(set) var playing: MediaSource?
    /// The release the viewer picked, or nil for Automatic.
    private(set) var requestedSourceId: String?
    private(set) var playSessionId: String?
    /// Where this start began; the position reported until playback proves itself.
    private(set) var startPosition: Double

    private(set) var remuxProgress: RemuxStartProgress?
    private(set) var remuxStats: RemuxSessionStats?
    private(set) var network = NetworkStats()
    private(set) var stalledSince: Date?
    private(set) var notice: Notice?

    private(set) var segments: [MediaSegment] = []
    private(set) var nextEpisode: BaseItem?
    /// The show's episodes in order (specials only when one is playing), for the player's Episodes
    /// row. Empty for a film, or until the list arrives.
    private(set) var episodeRun: [BaseItem] = []
    /// The player holds Up Next (the Episodes row is open, or it asks "Still Watching?"): the countdown
    /// waits, so it can't move on or be cancelled while the viewer decides.
    var holdsAutoNext = false
    private(set) var autoNext: AutoNextController
    private(set) var autoSwitchUsed = false
    private(set) var preferences: PlaybackPreferences
    /// A track chosen in the player becomes the preference for every title after it.
    var onPreferencesChanged: ((PlaybackPreferences) -> Void)?
    /// The viewer chose this release (on the page or in the Sources panel): a slow or failing start
    /// offers another source but never swaps it for one by itself.
    private var viewerPicked = false
    /// A stream that ended well short of the episode was reopened once where it stopped.
    private var reopenedAfterEarlyEnd = false
    private var frozenSince: Date?
    private var lastWatchedTime: Double = -1
    private var reloadedAudioForFreeze = false
    /// An automatic switch is choosing its release; the monitor leaves the failed or stalled stream alone.
    private var autoSwitchPending = false

    private let token: String
    private let queue: [BaseItem]
    private var generation = 0
    private var closed = false
    private var tried: Set<String> = []
    private var startTask: Task<Void, Never>?
    private var progressPollTask: Task<Void, Never>?
    private var statsPollTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?
    private var countdownTask: Task<Void, Never>?
    private var sourcesTask: Task<Void, Never>?
    private let automaticStartGuard = HeadphonePlayback()
    private var reportedPlaying = false
    /// A report reached the queue in this presentation, so the server's watch state may have changed.
    private var sentReport = false
    /// Monitor ticks a live stream has gone without a known duration (the placeholder check needs it).
    private var liveTicksWithoutDuration = 0
    private var lastReported: Double?
    /// The viewer sought and no report has carried where the seek landed yet. It lets that report move
    /// the server's position backwards, and the monitor sends it as soon as the seek lands.
    private var soughtSinceReport = false
    private var lastProgressReportAt = Date.distantPast
    private var lastNetworkSampleAt = Date.distantPast
    /// Remux routes this server doesn't have (404 or not JSON), remembered for the app session so
    /// nothing probes them again.
    private static var progressRouteMissing = false
    private static var statsRouteMissing = false
    private var extrasLoadedFor: String?
    /// "item/source" the segments were asked for: they are the playing release's when Remux knows them.
    private var segmentsLoadedFor: String?
    /// Tracks the viewer picked in the file playing (mpv ids), kept across reopening that file.
    private var pickedTracks: (release: String, audio: String?, subtitle: String?)?

    /// The file a release resolves to: its torrent and file name, whichever id it plays under
    /// (Automatic uses the item's id for whatever Remux picked). With either missing, the id too.
    private static func fileKey(_ source: MediaSource) -> String {
        let hash = PlaybackRules.infoHash(source) ?? "", name = source.remux?.providerInfo?.filename ?? ""
        return hash.isEmpty || name.isEmpty ? "\(source.id)|\(hash)|\(name)" : "\(hash)|\(name)"
    }
    /// Where Try Again resumes after a failure.
    private var retryPosition: Double?
    /// The app went to the background with this player open: where it stopped, and when.
    private(set) var parkedPosition: Double?
    private var parkedAt: Date?
    /// Back in the app, or automatically replacing a paused stream, nothing plays until the viewer
    /// presses Play. Each load opens paused, and Up Next doesn't move on by itself.
    private(set) var awaitingPlay = false
    /// Away longer than this, coming back lands on the title's page (with Resume) instead.
    static let parkLimit: TimeInterval = 4 * 60 * 60

    static let progressInterval: Double = 10

    init(
        item: BaseItem, client: JellyfinClient, token: String, startAt: Double, sourceId: String?, queue: [BaseItem],
        preferences: PlaybackPreferences = PlaybackPreferences(), upNextSeconds: Int = 10,
        engine: (any PlaybackEngine)? = nil
    ) {
        // No near-end rule: the countdown starts at the Outro segment or at a verified natural end.
        autoNext = AutoNextController(
            triggerProgressThreshold: 2, triggerRemainingSeconds: 0, countdownDurationSeconds: upNextSeconds
        )
        self.item = item
        self.current = item
        self.client = client
        self.token = token
        self.startPosition = max(0, startAt)
        self.requestedSourceId = sourceId
        self.viewerPicked = sourceId != nil
        self.queue = queue
        self.preferences = preferences
        self.engine = engine ?? Self.sharedEngine
    }

    // MARK: Start

    func start() {
        begin(at: startPosition, sourceId: requestedSourceId, kind: .first)
    }

    private func begin(at position: Double, sourceId: String?, kind: StartKind) {
        guard !closed else { return }
        generation += 1
        let gen = generation
        startTask?.cancel()
        progressPollTask?.cancel()
        statsPollTask?.cancel()
        countdownTask?.cancel()
        // A countdown whose timer is gone must start again from idle, or Up Next never comes back.
        autoNext.cancelCountdown()
        phase = .findingRelease
        startKind = kind
        phaseStartedAt = Date()
        clock = phaseStartedAt
        failureMessage = nil
        failureDetail = nil
        autoSwitchPending = false
        remuxProgress = nil
        remuxStats = nil
        network = NetworkStats()
        stalledSince = nil
        startPosition = position
        requestedSourceId = sourceId
        // A pick counts as tried once asked for, so a failure never offers it again as "another source".
        if let sourceId, sourceId != current.id { tried.insert(sourceId) }
        playSessionId = nil
        reportedPlaying = false
        lastReported = nil
        liveTicksWithoutDuration = 0
        soughtSinceReport = false
        lastProgressReportAt = .distantPast
        // An in-place start keeps the old picture, still, under the loading screen. A file that never
        // showed a picture, or a frozen or broken one being reopened, stops outright: its own retries
        // must not start it again (and take the audio back) under the new start.
        if kind != .first {
            if kind == .retry || engine.ttffMs == nil {
                engine.stop()
            } else {
                engine.holdForReplacement()
            }
        }
        startMonitor()
        pollStartProgress(gen)

        var itemId = current.id
        #if DEBUG
        // Simulator walkthroughs: `--ui-playbackinfo-item <id>` asks PlaybackInfo about another item
        // (a bad id shows the error screen).
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--ui-playbackinfo-item"), i + 1 < args.count { itemId = args[i + 1] }
        #endif
        // Only the return trip's pin (see unpark) may be swapped for another release: the viewer didn't pick it.
        let allowFallback = kind == .resume && !viewerPicked
        playbackLog.info("start \(String(describing: kind), privacy: .public) at \(position, format: .fixed(precision: 1)) source \(sourceId == nil ? "auto" : "picked", privacy: .public)")
        startTask = Task { [weak self] in
            guard let self else { return }
            // A server error (Remux's probe timing out as a 500) gets one more try before the error
            // screen: auto-next asks with nobody at the remote. Allow extra time for server restarts.
            let restartDeadline = Date().addingTimeInterval(45)
            var attempt = 0
            while true {
                defer { attempt += 1 }
                do {
                    let info = try await self.client.playbackInfo(
                        itemId: itemId, startSeconds: position, mediaSourceId: sourceId, allowFallback: allowFallback
                    )
                    guard gen == self.generation else { return }
                    self.streamResolved(info, requested: sourceId, position: position)
                    return
                } catch {
                    guard gen == self.generation, !Task.isCancelled, !Self.isCancellation(error) else { return }
                    if PlaybackRules.looksLikeServerRestart(error), Date() < restartDeadline {
                        playbackLog.info("PlaybackInfo: server unreachable; asking again in 5 s")
                        try? await Task.sleep(for: .seconds(5))
                        guard gen == self.generation, !Task.isCancelled else { return }
                        if Date() < restartDeadline { continue }
                    }
                    if attempt == 0, let status = (error as? JellyfinError)?.status, (500..<600).contains(status) {
                        playbackLog.info("PlaybackInfo HTTP \(status); asking once more")
                        try? await Task.sleep(for: .seconds(1))
                        guard gen == self.generation, !Task.isCancelled else { return }
                        continue
                    }
                    self.fail(PlaybackRules.startFailureMessage(for: error, host: self.client.host),
                              detail: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                    return
                }
            }
        }
    }

    private func streamResolved(_ info: PlaybackInfoResponse, requested: String?, position: Double) {
        progressPollTask?.cancel()
        remuxProgress = nil
        // The viewer's pick when the answer lists it anywhere, else what Remux put first.
        guard let first = info.mediaSources.first(where: { $0.id == requested }) ?? info.mediaSources.first else {
            fail("The server found no playable source.")
            return
        }
        // An automatic answer lists every release; an explicit pick may list only itself.
        if requested == nil || sources.isEmpty { sources = info.mediaSources }
        if viewerPicked, let requested, requested != current.id, first.id != requested {
            // Remux played something else in place of the viewer's choice: say so, don't swap it.
            let asked = sources.first { $0.id == requested }.map { SourceLabel($0).shortTitle } ?? "That release"
            fail("\(asked) didn't start. Try again, or pick another source.")
            return
        }
        if PlaybackRules.didFallBack(requested: requested, itemId: current.id, answered: first.id) {
            let asked = sources.first { $0.id == requested }.map { SourceLabel($0).shortTitle }
            showNotice((asked.map { "\($0) didn't start." } ?? "That release didn't start.")
                + " Playing \(SourceLabel(first).shortTitle) instead.")
        }
        tried.insert(first.id)
        playing = first
        playSessionId = info.playSessionId
        guard let url = client.directStreamURL(
            itemId: current.id, mediaSourceId: first.id, playSessionId: info.playSessionId, token: token
        ) else {
            fail("The server sent an address this app can't open.")
            return
        }
        phase = .opening
        phaseStartedAt = Date()
        lastNetworkSampleAt = .distantPast
        pollSessionStats(generation)
        // The static stream ignores StartTimeTicks; libmpv seeks to the position itself. Tracks are
        // chosen before the file opens, so a dual-audio release starts in the item's own language.
        engine.applyPreferences(preferences)
        var tracks = PlaybackRules.initialTracks(for: first, preferences: preferences)
        // Reopening the same release (a reconnect, or coming back to the app) keeps the exact tracks
        // the viewer picked in it, such as a commentary in their language.
        if let picked = pickedTracks, picked.release == Self.fileKey(first) {
            tracks = (picked.audio ?? tracks.audio, picked.subtitle ?? tracks.subtitle)
        } else {
            pickedTracks = nil
        }
        playbackLog.info("tracks aid \(tracks.audio, privacy: .public) sid \(tracks.subtitle, privacy: .public)")
        automaticStartGuard.recheckRoute()
        if awaitingPlay { engine.pauseNextLoad() }
        engine.load(url: url, headers: [:], startTime: position, audioTrack: tracks.audio, subtitleTrack: tracks.subtitle)
    }

    // MARK: Monitor

    private func startMonitor() {
        guard monitorTask == nil else { return }
        // The engine owns resume for its file. Keep listening across loads so a loss queued
        // at failure or EOF still blocks the controller's next automatic start.
        automaticStartGuard.startPauseOnly { [weak self] in
            guard let self else { return }
            self.awaitingPlay = true
            self.countdownTask?.cancel()
            self.autoNext.cancelCountdown()
        }
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, !self.closed else { return }
                self.tick()
            }
        }
    }

    private func stopMonitor() {
        monitorTask?.cancel()
        monitorTask = nil
        automaticStartGuard.stop()
    }

    private func tick() {
        let now = Date()
        clock = now
        if autoSwitchPending { return }
        switch phase {
        case .findingRelease, .failed:
            break
        case .opening:
            sampleNetwork(now)
            if case .failed(let detail) = engine.status {
                startFailed(detail)
            } else if engine.status == .ended, engine.ttffMs != nil {
                // A short clip can play to its end between two polls: it still gets the placeholder check.
                firstFrame()
            } else if engineIsLive {
                // The placeholder check needs the length; mpv knows it before the first frame, but a
                // stream that never says gets 5 s before it is accepted without one.
                if engine.duration > 0 || liveTicksWithoutDuration >= 10 {
                    firstFrame()
                } else {
                    liveTicksWithoutDuration += 1
                }
            } else if !viewerPicked,
                      StallAdvice.forStart(waitingFor: now.timeIntervalSince(phaseStartedAt), autoSwitchUsed: autoSwitchUsed) == .switchSource {
                autoSwitch(because: "didn't start")
            }
        case .playing:
            if awaitingPlay, engineIsLive, !engine.isPaused { awaitingPlay = false }
            if case .failed(let detail) = engine.status {
                // A cut stream (or a stuck audio route) gets one reopen where it stopped.
                if reopenedAfterEarlyEnd { playbackFailed(detail) } else { streamEndedEarly() }
                return
            }
            if watchForFreeze(now) { return }
            if endedEarly {
                streamEndedEarly()
                return
            }
            let stalled = engine.status == .buffering && !engine.isPaused
            if stalled {
                if stalledSince == nil { stalledSince = now }
                sampleNetwork(now)
            } else if stalledSince != nil {
                stalledSince = nil
            }
            if let since = stalledSince, !viewerPicked,
               StallAdvice.forStall(stalledFor: now.timeIntervalSince(since), autoSwitchUsed: autoSwitchUsed) == .switchSource {
                autoSwitch(because: "kept stalling")
                return
            }
            if soughtSinceReport, engine.pendingSeekTarget == nil {
                reportProgress()
            } else if now.timeIntervalSince(lastProgressReportAt) >= Self.progressInterval {
                reportProgress()
            }
            updateAutoNext()
        }
    }

    /// The engine shows a picture from this load: a first frame, and it is playing, paused or
    /// buffering (a stopped or failed engine is not, whatever it remembers).
    private var engineIsLive: Bool {
        guard engine.ttffMs != nil else { return false }
        switch engine.status {
        case .playing, .paused, .buffering: return true
        case .idle, .loading, .ended, .failed: return false
        }
    }

    private func sampleNetwork(_ now: Date) {
        guard now.timeIntervalSince(lastNetworkSampleAt) >= 1 else { return }
        lastNetworkSampleAt = now
        network = engine.networkStats()
    }

    private func firstFrame() {
        // The item's runtime, not the release's: a short clip may advertise its own length.
        let itemTicks = current.runTimeTicks.flatMap { $0 > 0 ? $0 : nil }
        let runtime = Ticks.seconds(itemTicks ?? playing?.runTimeTicks)
        let duration = engine.duration
        if PlaybackRules.isPlaceholderClip(duration: duration, runtime: runtime) {
            if engine.pauseRequested { awaitingPlay = true }
            engine.stop()
            startFailed("stream is \(Int(duration)) s of a \(Int(runtime)) s item (placeholder clip)")
            return
        }
        phase = .playing
        phaseStartedAt = Date()
        stalledSince = nil
        frozenSince = nil
        reloadedAudioForFreeze = false
        network = NetworkStats()
        playbackLog.info("first frame after \(self.engine.ttffMs ?? -1) ms")
        reportPlaying()
        loadExtrasIfNeeded()
    }

    private func startFailed(_ detail: String) {
        let label = playing.map { SourceLabel($0).shortTitle } ?? "This release"
        Task { await client.notePlaybackFailure("start", detail: "\(label): \(detail)") }
        if viewerPicked {
            fail("\(label) didn't start. Try again, or pick another source.")
        } else if !autoSwitchUsed {
            autoSwitch(because: "didn't start")
        } else {
            fail("\(label) wouldn't start either. Try again, or pick another source.")
        }
    }

    /// The file "ended" with much of the episode still to come, by the server's runtime and the file's
    /// own length: a torrent or link that closed early. Never the episode finishing, so nothing moves
    /// on or counts it watched.
    var endedEarly: Bool {
        engine.eofReached && engine.endReason == .verifiedAudioVideoEnd
            && PlaybackRules.isEarlyEnd(
                position: engine.confirmedPlayhead ?? engine.currentTime,
                runtime: Ticks.seconds(current.runTimeTicks), duration: engine.duration
            )
    }

    /// Reopens the same release where it stopped, once per episode; a second early end is an error.
    private func streamEndedEarly() {
        let position = resumePosition
        let label = playing.map { SourceLabel($0).shortTitle } ?? "This release"
        playbackLog.info("early end at \(position, format: .fixed(precision: 1)) of \(Ticks.seconds(self.current.runTimeTicks), format: .fixed(precision: 1)) (file \(self.engine.duration, format: .fixed(precision: 1)))")
        Task { await client.notePlaybackFailure("playback", detail: "\(label): ended early at \(Int(position)) s") }
        guard !reopenedAfterEarlyEnd else {
            fail("\(label) keeps stopping partway. Try again to pick up where it stopped, or pick another source.")
            return
        }
        reopenedAfterEarlyEnd = true
        showNotice("The stream stopped. Reconnecting…")
        if engine.pauseRequested { awaitingPlay = true }
        endSession()
        begin(at: position, sourceId: playing?.id ?? requestedSourceId, kind: .retry)
    }

    /// Playing, not buffering, not seeking, yet the picture hasn't moved: an audio output left stuck
    /// (AirPods connecting or dropping) holds the clock. After 5 s the audio output is reopened; after
    /// 12 s the stream reopens where it stopped, or the error screen offers Try Again. True when it acted.
    private func watchForFreeze(_ now: Date) -> Bool {
        let time = engine.currentTime
        let moving = engine.status != .playing || engine.isPaused || engine.pendingSeekTarget != nil
            || abs(time - lastWatchedTime) > 0.05
        lastWatchedTime = time
        guard !moving else {
            frozenSince = nil
            return false
        }
        let since = frozenSince ?? now
        frozenSince = since
        let frozenFor = now.timeIntervalSince(since)
        if frozenFor >= Self.freezeReopenSeconds {
            frozenSince = nil
            playbackLog.info("frozen for \(frozenFor, format: .fixed(precision: 1)) s at \(time, format: .fixed(precision: 1))")
            streamEndedEarly()
            return true
        }
        if frozenFor >= Self.freezeAudioSeconds, !reloadedAudioForFreeze {
            reloadedAudioForFreeze = true
            playbackLog.info("frozen at \(time, format: .fixed(precision: 1)): reopening the audio output")
            engine.reloadAudioOutput()
        }
        return false
    }

    static let freezeAudioSeconds: Double = 5
    static let freezeReopenSeconds: Double = 12

    private func playbackFailed(_ detail: String) {
        Task { await client.notePlaybackFailure("playback", detail: detail) }
        fail("The stream stopped partway. Try again to pick up where it stopped.")
    }

    /// Moves to the next good release once per play, saying so. Without one, a start ends in the error
    /// screen and a stall keeps offering the Sources panel.
    private func autoSwitch(because reason: String) {
        guard !autoSwitchUsed else { return }
        autoSwitchUsed = true
        autoSwitchPending = true
        let gen = generation
        let from = playing.map { SourceLabel($0).shortTitle } ?? "That release"
        Task { [weak self] in
            guard let self else { return }
            await self.loadSourcesIfNeeded()
            guard gen == self.generation, !self.closed else { return }
            self.autoSwitchPending = false
            // The stream came good while the list loaded.
            // A stopped engine (a rejected placeholder clip) remembers nothing and doesn't count.
            if self.engineIsLive, self.phase == .opening || self.engine.status == .playing { return }
            guard let next = self.offeredRelease else {
                if self.phase == .opening {
                    self.fail("\(from) \(reason), and there's no other release to try.")
                }
                return
            }
            self.showNotice("\(from) \(reason). Trying \(SourceLabel(next).shortTitle).")
            // The headphones may have disconnected while we waited for the release list. The
            // replacement has its own observers and must not start on the fallback speakers.
            if self.engine.pauseRequested { self.awaitingPlay = true }
            self.switchSource(to: next.id, byViewer: false)
        }
    }

    // MARK: Viewer actions

    /// Plays another release (nil: Automatic) from where the viewer is.
    func switchSource(to sourceId: String?, byViewer: Bool = true) {
        guard !closed else { return }
        viewerPicked = byViewer && sourceId != nil
        let position = resumePosition
        endSession()
        begin(at: position, sourceId: sourceId, kind: .sourceSwitch)
    }

    /// Switches to the release the player would offer. False when there is none to offer yet.
    @discardableResult
    func tryAnotherSource() -> Bool {
        guard let next = offeredRelease else { return false }
        switchSource(to: next.id)
        return true
    }

    func retry() {
        autoSwitchUsed = false
        // A failed return to the app asked for a release the viewer didn't pick: let Remux choose.
        let sourceId = startKind == .resume && !viewerPicked ? nil : requestedSourceId
        begin(at: retryPosition ?? startPosition, sourceId: sourceId, kind: .retry)
    }

    /// The release offered when the current one stalls or won't start: Remux's warm runner-up, else
    /// the next good one in its order.
    var offeredRelease: MediaSource? {
        PlaybackRules.nextRelease(
            in: sources, itemId: current.id, tried: tried, standbyId: remuxStats?.standby?.mediaSourceId
        )
    }

    /// Fills the release list when the player only knows one (an explicit pick lists only itself),
    /// from the same full item request the detail page uses.
    func loadSourcesIfNeeded() async {
        guard sources.count <= 1 else { return }
        if let sourcesTask {
            await sourcesTask.value
            return
        }
        let itemId = current.id
        isLoadingSources = true
        let task = Task { [weak self] in
            guard let self else { return }
            let full = try? await self.client.item(itemId, prewarm: true)
            if itemId == self.current.id, let list = full?.mediaSources, list.count > self.sources.count {
                self.sources = list
            }
            self.isLoadingSources = false
            self.sourcesTask = nil
        }
        sourcesTask = task
        await task.value
    }

    // MARK: Leaving and coming back to the app

    var isParked: Bool { parkedPosition != nil }

    /// The app went to the background: the server gets Stopped with the position, and the stream,
    /// decoder and audio output close, so nothing downloads or holds the speakers while it is away.
    /// The player stays, to reopen where it stopped. The error screen has nothing to release.
    func park() {
        guard !closed, parkedPosition == nil, phase != .failed else { return }
        let position = resumePosition
        if !engine.isPaused { engine.pause() }
        endSession()
        generation += 1
        for task in [startTask, progressPollTask, statsPollTask, countdownTask] { task?.cancel() }
        stopMonitor()
        autoNext.cancelCountdown()
        engine.stop()
        parkedPosition = position
        parkedAt = Date()
        playbackLog.info("parked at \(position, format: .fixed(precision: 1))")
    }

    /// Back in the app: the stream reopens where it stopped, behind the loading screen, and waits
    /// paused on that frame. False when it was away so long that the title's page is the better place
    /// to come back to.
    func unpark() -> Bool {
        guard let position = parkedPosition, let since = parkedAt else { return true }
        parkedPosition = nil
        parkedAt = nil
        guard Date().timeIntervalSince(since) < Self.parkLimit else { return false }
        playbackLog.info("back after \(Date().timeIntervalSince(since), format: .fixed(precision: 0)) s: reopening at \(position, format: .fixed(precision: 1))")
        awaitingPlay = true
        // The viewer's pick, else whatever was playing (Automatic, or a switch made for them), which
        // Remux may replace if it no longer starts.
        // Away before a switch resolved: `playing` is still the release being left, so ask again for
        // the one that was asked for.
        let pin = viewerPicked || phase == .findingRelease
            ? requestedSourceId : Self.listedId(of: playing, in: sources, itemId: current.id)
        begin(at: position, sourceId: pin, kind: .resume)
        return true
    }

    /// Automatic plays under the item's own id, which asks Remux to choose again; the same release is
    /// also listed under an id of its own (same torrent and file). Coming back reopens that one.
    static func listedId(of release: MediaSource?, in sources: [MediaSource], itemId: String) -> String? {
        guard let release else { return nil }
        guard release.id == itemId else { return release.id }
        // Only a fully named file matches: two unnamed files of one torrent are different releases.
        guard let hash = PlaybackRules.infoHash(release), !hash.isEmpty,
              let name = release.remux?.providerInfo?.filename, !name.isEmpty else { return nil }
        return sources.first {
            $0.id != itemId && PlaybackRules.infoHash($0) == hash && $0.remux?.providerInfo?.filename == name
        }?.id
    }

    /// The episode counts as watched: its real end, or its credits.
    private var reachedEnd: Bool {
        (engine.eofReached && !endedEarly)
            || (creditsStart.map { start in (cardPlayhead ?? 0) >= start - 1 } ?? false)
    }

    /// What Resume should start next, as this player leaves it: the title playing with the position it
    /// reports, or after a finished episode the next one. Home shows this until it has reloaded.
    var resumeTarget: BaseItem {
        let finished = reachedEnd
        if finished, let nextEpisode { return nextEpisode }
        var left = current
        // Also after an error or a return, which end the session: the last report stands.
        guard sentReport else { return left }
        var data = left.userData ?? UserItemData()
        data.playbackPositionTicks = finished ? 0 : Ticks.ticks(reportablePosition(forced: true))
        data.played = finished || current.isPlayed
        left.userData = data
        return left
    }

    func close() {
        guard !closed else { return }
        let position = reportablePosition(forced: true)
        let stopped = reportedPlaying ? report(at: position) : nil
        closed = true
        reportedPlaying = false
        generation += 1
        for task in [startTask, progressPollTask, statsPollTask, countdownTask, sourcesTask] { task?.cancel() }
        stopMonitor()
        engine.stop()
        playbackLog.info("close at \(position, format: .fixed(precision: 1)) reported \(stopped != nil)")
        if let stopped { send(.stopped, stopped) }
        // Pages reload only when this player could have changed what they show, and only once the
        // server has the final position.
        guard sentReport, let finish = onFinish else { return }
        ReportQueue.shared.add(.other) { finish() }
    }

    /// The viewer sought: the report that carries where the seek lands may move the server's position
    /// backwards. Sent now if the engine is already there (or refused the seek), else once it lands.
    func noteSeek() {
        soughtSinceReport = true
        if engine.pendingSeekTarget == nil { reportProgress() }
    }

    /// Pause, resume or a track change: tell the server now rather than at the next tick.
    func notePlaybackStateChanged() {
        reportProgress()
    }

    // MARK: Up Next

    func dismissUpNext() {
        autoNext.dismiss()
        countdownTask?.cancel()
    }


    func autoNextRewound() { autoNext.rewound() }
    func autoNextSeekSent() { autoNext.seekSent() }
    func autoNextRewindCancelled() { autoNext.rewindCancelled() }

    var countdownSeconds: Int? {
        if case .countdown(let seconds) = autoNext.state { return seconds }
        return nil
    }

    /// The Up Next card: during the countdown; at a verified end; and from the credits (the Outro
    /// segment, else the last 30 s) once the stream has really reached them, so the viewer can start it
    /// early. Never over a seek that hasn't landed, or after a seek past the end.
    var showsUpNext: Bool {
        guard nextEpisode != nil, phase == .playing, !endedEarly else { return false }
        switch autoNext.state {
        case .dismissed, .advancing: return false
        case .countdown: return true
        case .idle:
            if engine.eofReached { return true }
            guard let playhead = cardPlayhead, autoNext.rewind == .none else { return false }
            let duration = engine.displayDuration
            guard duration > 0 else { return false }
            if let creditsStart { return playhead >= creditsStart }
            // Credits with a scene after them: the scene plays, and the card waits for the end.
            if outro != nil { return false }
            return duration - playhead <= 30
        }
    }

    /// The landed playhead, or, back in the app paused where it stopped, that second (a paused file has
    /// played nothing to confirm it with), so a return into the credits shows the card and Play Next
    /// counts the episode finished.
    private var cardPlayhead: Double? {
        if let landedPlayhead { return landedPlayhead }
        guard awaitingPlay, engine.ttffMs != nil, engine.pendingSeekTarget == nil,
              engine.endReason != .seekedPastEnd else { return nil }
        return startPosition
    }

    /// Where the stream really is, when no seek is in flight and the last one didn't overshoot the end.
    private var landedPlayhead: Double? {
        guard engine.pendingSeekTarget == nil, engine.endReason != .seekedPastEnd else { return nil }
        return engine.confirmedPlayhead
    }

    /// The credits, from the server's Outro segment when it sits in the second half.
    private var outro: MediaSegment? {
        let duration = engine.displayDuration
        guard duration > 0 else { return nil }
        return segments.first { $0.type.lowercased() == "outro" && $0.start >= duration * 0.5 && $0.start < duration - 2 }
    }

    /// Credits that run to the end of the file. Credits with a scene after them are a skip instead.
    private var terminalOutro: MediaSegment? {
        guard let outro, outro.end >= engine.displayDuration - 2 else { return nil }
        return outro
    }

    /// Where the Up Next card appears: credits that run to the end (else the last 30 s).
    var creditsStart: Double? { terminalOutro?.start }

    /// Where the countdown starts: at credits that run to the end when they skip automatically; else
    /// nil, and only a verified natural end starts it (so a scene after the credits always plays).
    private var countdownStart: Double? {
        guard preferences.skipMode == .auto, let outro = terminalOutro,
              PlaybackRules.isPlausibleSkip(outro, duration: engine.displayDuration) else { return nil }
        return outro.start
    }

    /// The countdown started at the credits, so Back on the card means "watch the credits".
    var countdownSkipsCredits: Bool {
        guard let outro, let start = countdownStart else { return false }
        return start == outro.start
    }

    /// `automatic`: the countdown ran out on its own (logged).
    func playNext(automatic: Bool = false) {
        guard let next = nextEpisode else { return }
        play(episode: next, automatic: automatic)
    }

    /// Another episode of the show in this player, from its own bookmark (the Episodes row, Up Next).
    func play(episode next: BaseItem, automatic: Bool = false) {
        guard !closed, next.id != current.id, !next.isUnreleased else { return }
        reopenedAfterEarlyEnd = false
        viewerPicked = false
        pickedTracks = nil
        // Moving on from the credits (or the end) finishes this one, so it counts as watched even
        // when the credits are more than the last 10%.
        let reachedEnd = self.reachedEnd
        // Choosing the next episode is the Play a return was waiting for.
        awaitingPlay = false
        if reportedPlaying {
            var left = UserItemData()
            left.playbackPositionTicks = reachedEnd ? 0 : Ticks.ticks(reportablePosition(forced: true))
            left.played = reachedEnd || current.isPlayed
            localBookmarks[current.id] = left
            episodeRun = withLocalBookmarks(episodeRun)
        }
        endSession(finished: reachedEnd)
        playbackLog.info("next episode automatic \(automatic)")
        current = next
        nextEpisode = nil
        segments = []
        sources = []
        tried = []
        playing = nil
        autoSwitchUsed = false
        autoNext.resetForNewEpisode()
        var startAt = PlaybackRules.resumeSeconds(for: next)
        #if DEBUG
        // `--ui-next-start-at <seconds>`: walkthroughs reach the next episode's credits untouched.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--ui-next-start-at"), i + 1 < args.count, let s = Double(args[i + 1]) { startAt = s }
        #endif
        begin(at: startAt, sourceId: nil, kind: .nextEpisode)
    }

    private func updateAutoNext() {
        guard nextEpisode != nil, !awaitingPlay else { return }
        // A held countdown stays put: "Still Watching?" pauses playback, and that pause must not read
        // as the viewer cancelling (the kit would take it as an answer, resume and ask again).
        if holdsAutoNext, countdownSeconds != nil { return }
        let previous = autoNext.state
        // The countdown runs only from a landed playhead: a seek in flight holds it (as a pause does)
        // until it lands. AutoNextController never counts down after a seek past the end.
        let confirmedPlaying = engine.positionConfirmed && engine.status == .playing && engine.pendingSeekTarget == nil
        let effect = autoNext.update(
            currentTime: engine.confirmedPlayhead ?? engine.currentTime,
            duration: engine.duration,
            isPaused: engine.isPaused || !confirmedPlaying,
            eofReached: engine.eofReached,
            hasNextEpisode: true,
            autoPlayEnabled: preferences.autoPlayNext,
            endReason: engine.endReason,
            effectiveAudioVideoDuration: engine.effectiveAudioVideoDuration,
            creditsStart: countdownStart
        )
        if effect.shouldAdvanceNow {
            autoAdvance()
        } else if case .countdown = autoNext.state, previous == .idle {
            startCountdown()
        }
    }

    /// The countdown ran out: the next episode starts. The kit asks "Still Watching?" before that,
    /// when the countdown begins (`stillWatchingAfter`).
    private func autoAdvance() {
        automaticStartGuard.recheckRoute()
        guard !awaitingPlay else {
            // The last tick already moved Up Next to .advancing. Keep Play Next available.
            autoNext.resetForNewEpisode()
            return
        }
        playNext(automatic: true)
    }

    private func startCountdown() {
        countdownTask?.cancel()
        let gen = generation
        countdownTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled, gen == self.generation else { return }
                guard case .countdown = self.autoNext.state else { return }
                // A seek in flight holds the countdown, as the monitor does, so it can't win the last tick;
                // one that landed since the last poll (a scrub back) is judged before the tick.
                if self.engine.pendingSeekTarget != nil || self.holdsAutoNext { continue }
                if self.endedEarly { return }
                self.updateAutoNext()
                guard case .countdown = self.autoNext.state, gen == self.generation else { return }
                if self.autoNext.tickCountdownSecond().shouldAdvanceNow {
                    self.autoAdvance()
                    return
                }
            }
        }
    }

    // MARK: Segments and the next episode (after the first frame, never on the start path)

    private func loadExtrasIfNeeded() {
        let episode = current
        let sourceId = playing?.id
        // Per start, so an answer for an earlier start of the same release (A → B → A) is dropped.
        let segmentsKey = "\(episode.id)/\(sourceId ?? "")/\(generation)"
        if segmentsLoadedFor != segmentsKey {
            segmentsLoadedFor = segmentsKey
            // Another release's times may not fit this file: none until this one's arrive.
            segments = []
            Task { [weak self] in
                guard let self else { return }
                let found = await self.client.mediaSegments(
                    itemId: episode.id, mediaSourceId: sourceId, playSessionId: self.playSessionId
                )
                guard self.segmentsLoadedFor == segmentsKey else { return }
                playbackLog.info("segments \(found.map { "\($0.type) \(Int($0.start))-\(Int($0.end))" }.joined(separator: ", "), privacy: .public)")
                self.segments = found
            }
        }
        guard extrasLoadedFor != episode.id else { return }
        extrasLoadedFor = episode.id
        Task { [weak self] in
            guard let self else { return }
            let next = await self.findNextEpisode(after: episode)
            guard self.current.id == episode.id else { return }
            self.nextEpisode = next
        }
    }

    /// Where each episode left this player, kept over the server's list so the Episodes row resumes
    /// an episode just left at the right second even before (or racing) its Stopped report.
    private var localBookmarks: [String: UserItemData] = [:]

    private func withLocalBookmarks(_ run: [BaseItem]) -> [BaseItem] {
        run.map { episode in
            guard let local = localBookmarks[episode.id] else { return episode }
            var updated = episode
            var data = episode.userData ?? UserItemData()
            data.playbackPositionTicks = local.playbackPositionTicks
            data.played = local.played
            updated.userData = data
            return updated
        }
    }

    private func findNextEpisode(after episode: BaseItem) async -> BaseItem? {
        // An episode that hasn't aired has nothing to play: no Up Next for it.
        if let index = queue.firstIndex(where: { $0.id == episode.id }), index + 1 < queue.count {
            Task { await loadEpisodeRun(for: episode) }
            let next = withLocalBookmarks([queue[index + 1]])[0]
            return next.isUnreleased ? nil : next
        }
        let run = await loadEpisodeRun(for: episode)
        guard current.id == episode.id else { return nil }
        guard let index = run.firstIndex(where: { $0.id == episode.id }), index + 1 < run.count,
              !run[index + 1].isUnreleased else { return nil }
        return run[index + 1]
    }

    /// The show's episodes, fetched once per show and again on each episode so watched marks and
    /// bookmarks are current. Specials sit outside the run unless one is playing.
    @discardableResult
    private func loadEpisodeRun(for episode: BaseItem) async -> [BaseItem] {
        guard episode.kind == .episode, let seriesId = episode.seriesId else {
            episodeRun = []
            return []
        }
        guard let all = try? await client.episodes(seriesId: seriesId, seasonId: nil) else { return episodeRun }
        let run = withLocalBookmarks(all.filter { ($0.parentIndexNumber ?? 1) != 0 || (episode.parentIndexNumber ?? 1) == 0 })
        if current.seriesId == seriesId { episodeRun = run }
        return run
    }

    /// The intros, recaps, and credits with a scene after them that can be skipped. Credits that run to
    /// the end are Up Next's, not a skip.
    var skippableSegments: [MediaSegment] {
        guard phase == .playing else { return [] }
        let duration = engine.displayDuration
        return segments.filter { segment in
            ["intro", "recap"].contains(segment.type.lowercased())
                || (segment.type.lowercased() == "outro" && segment == outro && segment.end < duration - 2)
        }
    }

    // MARK: Waiting

    /// The loading screen's line, from Remux's progress, the chosen release, then the player's buffer.
    var waitStatus: PlaybackWaitStatus {
        switch phase {
        case .findingRelease:
            if startKind == .sourceSwitch, remuxProgress == nil, let id = requestedSourceId,
               let source = sources.first(where: { $0.id == id }) {
                return PlaybackWaitStatus(title: "Trying \(SourceLabel(source).shortTitle)…", detail: nil)
            }
            if startKind == .resume, remuxProgress == nil, clock.timeIntervalSince(phaseStartedAt) < 8 {
                return PlaybackWaitStatus(title: "Picking up where you left off…", detail: nil)
            }
            return WaitText.finding(elapsed: clock.timeIntervalSince(phaseStartedAt), remux: remuxProgress)
        case .opening:
            return WaitText.opening(stats: network, peers: remuxStats?.livePeers, isSwitch: startKind == .sourceSwitch)
        case .playing, .failed:
            return PlaybackWaitStatus(title: "", detail: nil)
        }
    }

    /// The buffering pill's line during a stall.
    var stallStatus: PlaybackWaitStatus {
        WaitText.stall(stats: network, peers: remuxStats?.livePeers)
    }

    var isStalled: Bool { phase == .playing && stalledSince != nil }

    var playingLabel: SourceLabel? { playing.map(SourceLabel.init) }

    // MARK: Tracks

    /// PlaybackInfo's name for one of libmpv's tracks ("English - EAC3 - 5.1"), matched by order within
    /// its type: mpv's first audio track is the source's first embedded audio stream.
    /// The viewer chose an audio track: its language plays in every title from now on.
    func rememberAudio(_ track: MediaTrack) {
        if let release = playing.map(Self.fileKey) {
            pickedTracks = (release, track.id, pickedTracks?.release == release ? pickedTracks?.subtitle : nil)
        }
        guard let code = PlaybackPreferences.code(for: track.languageCode ?? stream(for: track)?.language) else { return }
        updatePreferences { $0.audioLanguage = code }
    }

    /// The viewer chose subtitles, and that choice sticks: Off stays off, a forced track means foreign
    /// parts only, any other track means always, in its language.
    func rememberSubtitle(_ track: MediaTrack?) {
        if let release = playing.map(Self.fileKey) {
            pickedTracks = (release, pickedTracks?.release == release ? pickedTracks?.audio : nil, track?.id ?? "no")
        }
        guard let track else {
            updatePreferences { $0.subtitleMode = .off }
            return
        }
        let code = PlaybackPreferences.code(for: track.languageCode ?? stream(for: track)?.language)
        let forced = track.isForced || stream(for: track)?.isForced == true
        updatePreferences {
            $0.subtitleMode = forced ? .forced : .always
            if let code { $0.subtitleLanguage = code }
        }
    }

    private func updatePreferences(_ change: (inout PlaybackPreferences) -> Void) {
        var updated = preferences
        change(&updated)
        guard updated != preferences else { return }
        preferences = updated
        onPreferencesChanged?(updated)
    }

    /// The server's facts about a track (its own name, language, codec, channels), in the same format
    /// as every other track label, so the panel reads as one list.
    func streamTitle(for track: MediaTrack) -> String? {
        guard let match = stream(for: track) else { return nil }
        return MPVPlaybackEngine.trackLabel(
            title: match.title ?? "", lang: match.language ?? "", codec: match.codec ?? "",
            channels: track.isSubtitle ? 0 : match.channels ?? 0,
            forced: track.isSubtitle && (match.isForced ?? false),
            hearingImpaired: track.isSubtitle && PlaybackRules.isHearingImpaired(match),
            commentary: !track.isSubtitle && PlaybackRules.isCommentary(match),
            fallbackIndex: match.index
        )
    }

    private func stream(for track: MediaTrack) -> MediaStream? {
        let tracks = track.isSubtitle ? engine.subtitleTracks : engine.audioTracks
        let type: MediaStream.Kind = track.isSubtitle ? .subtitle : .audio
        guard playing?.remux?.source != "filename_guess" else { return nil }
        let streams = (playing?.mediaStreams ?? [])
            .filter { $0.type == type && $0.isExternal != true }
            .sorted { $0.index < $1.index }
        guard streams.count == tracks.count, let index = tracks.firstIndex(where: { $0.id == track.id }) else { return nil }
        return streams[index]
    }

    // MARK: Reporting

    /// Where the viewer is, for a switch or Try Again: the playhead once it is confirmed, else where
    /// this start began.
    /// A seek still in flight resumes from the last playhead the stream reached, not the target.
    private var resumePosition: Double {
        guard phase == .playing else { return lastReported ?? startPosition }
        return engine.confirmedPlayhead ?? lastReported ?? startPosition
    }

    private func reportablePosition(forced: Bool = false) -> Double {
        guard phase == .playing || forced else { return lastReported ?? startPosition }
        return PlaybackRules.reportablePosition(
            playhead: phase == .playing ? engine.confirmedPlayhead : nil,
            startPosition: startPosition, lastReported: lastReported, soughtSinceLastReport: soughtSinceReport
        )
    }

    private func report(at position: Double) -> ProgressReport {
        let audio = engine.audioTracks.first(where: \.isSelected).flatMap { stream(for: $0)?.index }
        let subtitle = engine.subtitleTracks.first(where: \.isSelected).flatMap { stream(for: $0)?.index }
        return ProgressReport(
            itemId: current.id, mediaSourceId: playing?.id, playSessionId: playSessionId,
            positionSeconds: position, isPaused: engine.isPaused,
            audioStreamIndex: audio, subtitleStreamIndex: subtitle ?? (engine.subtitleTracks.isEmpty ? nil : -1)
        )
    }

    private func reportPlaying() {
        guard !reportedPlaying else { return }
        reportedPlaying = true
        lastReported = startPosition
        lastProgressReportAt = Date()
        send(.playing, report(at: startPosition))
    }

    private func reportProgress() {
        // Never after Stopped: stopping the engine flips it to paused, which would report again.
        guard !closed, reportedPlaying, phase == .playing else { return }
        let position = reportablePosition()
        lastReported = position
        // A report during a seek carries the old playhead; the landed one still has to be sent.
        if engine.pendingSeekTarget == nil { soughtSinceReport = false }
        lastProgressReportAt = Date()
        send(.progress, report(at: position))
    }

    /// Ends the server's play session for this stream (before a switch or the next episode).
    private func endSession(finished: Bool = false) {
        guard reportedPlaying else { return }
        let position = reportablePosition(forced: true)
        let body = report(at: finished ? max(position, engine.displayDuration) : position)
        // Resume after an error starts where this report leaves the server, not at the one before.
        lastReported = position
        reportedPlaying = false
        send(.stopped, body)
    }

    /// Every report goes through one app-wide queue in the order it was made (see `ReportQueue`).
    private func send(_ kind: ReportQueue.Kind, _ body: ProgressReport) {
        // Walkthroughs on the real account run all of this; the client drops the request itself.
        sentReport = true
        let client = client
        ReportQueue.shared.add(kind, session: body.playSessionId ?? body.itemId) {
            switch kind {
            case .playing: await client.reportPlaying(body)
            case .progress: await client.reportProgress(body)
            case .stopped: await client.reportStopped(body)
            case .other: break
            }
        }
    }

    private func fail(_ message: String, detail: String? = nil) {
        retryPosition = resumePosition
        endSession()
        progressPollTask?.cancel()
        statsPollTask?.cancel()
        countdownTask?.cancel()
        stalledSince = nil
        phase = .failed
        failureMessage = message
        failureDetail = detail.flatMap { $0 == message ? nil : ($0.count > 160 ? $0.prefix(159) + "…" : $0) }
        stopMonitor()
        engine.stop()
        // The error screen plays nothing: give the speakers back to other apps.
        NowPlayingCoordinator.shared.releaseAudio()
    }

    private func showNotice(_ text: String) {
        notice = Notice(text: text)
    }

    // MARK: Remux progress and stats (optional routes; a 404 hides them for this player)

    private func pollStartProgress(_ gen: Int) {
        guard !Self.progressRouteMissing else { return }
        let itemId = current.id
        progressPollTask = Task { [weak self] in
            // A warm start answers within a second and never polls.
            try? await Task.sleep(for: .seconds(1))
            while !Task.isCancelled {
                guard let self, gen == self.generation, self.phase == .findingRelease else { return }
                do {
                    let progress = try await self.client.remuxStartProgress(itemId: itemId)
                    guard gen == self.generation, self.phase == .findingRelease else { return }
                    self.remuxProgress = progress
                } catch {
                    if Self.isMissingRoute(error) {
                        Self.progressRouteMissing = true
                        return
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func pollSessionStats(_ gen: Int) {
        guard !Self.statsRouteMissing, let session = playSessionId else { return }
        statsPollTask?.cancel()
        statsPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, gen == self.generation, self.phase == .opening || self.phase == .playing else { return }
                // Only while someone is looking at the figures: opening, stalled, or the bar is up.
                guard self.phase == .opening || self.isStalled || self.hudVisible else {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                do {
                    let stats = try await self.client.remuxSessionStats(playSessionId: session)
                    guard gen == self.generation else { return }
                    self.remuxStats = stats
                } catch {
                    if Self.isMissingRoute(error) {
                        Self.statsRouteMissing = true
                        return
                    }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// A route this server doesn't have: 404/405, or a page that isn't the expected JSON.
    nonisolated static func isMissingRoute(_ error: Error) -> Bool {
        if let status = (error as? JellyfinError)?.status, status == 404 || status == 405 { return true }
        return error is DecodingError
    }

    nonisolated static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}

extension SourceLabel {
    /// "Torrentio 4K", for sentences about a release.
    var shortTitle: String {
        let text = [addon, resolution].compactMap { $0 }.joined(separator: " ")
        return text.isEmpty ? "That release" : text
    }
}
