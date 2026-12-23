import AVFoundation
import XCTest
@testable import JellyTV

final class JellyTVTests: XCTestCase {
    // MARK: Helpers

    private func source(_ json: String) throws -> MediaSource {
        try JSONDecoder().decode(MediaSource.self, from: Data(json.utf8))
    }

    private func torrent(_ id: String, hash: String, seeders: Int) throws -> MediaSource {
        try source(#"{"Id":"\#(id)","Remux":{"ProviderInfo":{"source":"Torrentio","seeders":\#(seeders),"descriptor":{"Torrent":{"info_hash":"\#(hash)"}}}}}"#)
    }

    // MARK: Resume and progress

    @MainActor
    func testDisconnectWhileOpeningStaysPausedWhenTheFileLoads() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240000))
        silence.frameLength = silence.frameCapacity
        silence.floatChannelData?[0].update(repeating: 0, count: Int(silence.frameLength))
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: silence)

        let engines: [any PlaybackEngine] = [AVPlayerPlaybackEngine(), MPVPlaybackEngine()]
        for engine in engines {
            defer { engine.stop() }
            engine.load(url: url, headers: [:], startTime: 0)
            XCTAssertFalse(engine.isPaused, engine.engineName)
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil, userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            ])
            XCTAssertTrue(engine.isPaused, engine.engineName)
            let deadline = Date().addingTimeInterval(5)
            while engine.duration == 0, Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertGreaterThan(engine.duration, 0, engine.engineName)
            XCTAssertTrue(engine.isPaused, engine.engineName)
            // An explicit second pause supersedes the disconnect. An arrival can't undo it.
            engine.pause()
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil, userInfo: [
                AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.newDeviceAvailable.rawValue
            ])
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(engine.isPaused, engine.engineName)
            engine.play()
            XCTAssertFalse(engine.isPaused, engine.engineName)
        }
    }

    func testResumeOnlyBetweenFiveSecondsAndNinetyPercent() {
        XCTAssertEqual(PlaybackRules.resumeSeconds(saved: 4, runtime: 1680), 0)
        XCTAssertEqual(PlaybackRules.resumeSeconds(saved: 600, runtime: 1680), 600)
        XCTAssertEqual(PlaybackRules.resumeSeconds(saved: 1600, runtime: 1680), 0, "past 90% starts over")
        XCTAssertEqual(PlaybackRules.resumeSeconds(saved: 600, runtime: 0), 600, "unknown runtime still resumes")
    }

    func testUnconfirmedPositionNeverReplacesTheBookmark() {
        // A failed start has no confirmed playhead: the start position, or what was reported, stands.
        XCTAssertEqual(PlaybackRules.reportablePosition(
            playhead: nil, startPosition: 600, lastReported: nil, soughtSinceLastReport: false
        ), 600)
        XCTAssertEqual(PlaybackRules.reportablePosition(
            playhead: nil, startPosition: 600, lastReported: 640, soughtSinceLastReport: false
        ), 640)
    }

    func testAutomaticReportsOnlyMoveForwardUnlessTheViewerSought() {
        XCTAssertEqual(PlaybackRules.reportablePosition(
            playhead: 630, startPosition: 600, lastReported: 640, soughtSinceLastReport: false
        ), 640)
        XCTAssertEqual(PlaybackRules.reportablePosition(
            playhead: 120, startPosition: 600, lastReported: 640, soughtSinceLastReport: true
        ), 120)
        XCTAssertEqual(PlaybackRules.reportablePosition(
            playhead: 650, startPosition: 600, lastReported: 640, soughtSinceLastReport: false
        ), 650)
    }

    // MARK: Seeks (the engine's confirmed playhead and pending seek)

    func testASeekInFlightNeverMovesThePlayheadUntilItLands() {
        let t0 = Date()
        var seeks = SeekTracker()
        seeks.observed(700, at: t0)
        // Sought to 25:00 into pieces that aren't there yet; mpv reports the target while it waits.
        seeks.sent(to: 1500, manual: true, from: 700, at: t0)
        seeks.observed(1500, at: t0.addingTimeInterval(8))
        XCTAssertEqual(seeks.playhead, 700)
        XCTAssertEqual(seeks.pending?.target, 1500, "a slow seek is still in flight")
        // A newer seek replaces it; landing ends it.
        seeks.sent(to: 1200, manual: true, from: 700, at: t0.addingTimeInterval(9))
        seeks.landed(at: 1200.04, at: t0.addingTimeInterval(12))
        XCTAssertNil(seeks.pending)
        XCTAssertEqual(seeks.playhead, 1200.04)
        seeks.observed(1201, at: t0.addingTimeInterval(13))
        XCTAssertEqual(seeks.playhead, 1201)
        seeks.sent(to: 100, manual: true, from: 1201, at: t0.addingTimeInterval(14))
        seeks.reset()
        XCTAssertNil(seeks.pending, "a new load or stop ends it")
        XCTAssertNil(seeks.playhead)
    }

    func testASeekMpvIgnoredIsDroppedOncePlaybackCarriesOnFromTheOldSpot() {
        let t0 = Date()
        var seeks = SeekTracker()
        seeks.observed(700, at: t0)
        seeks.sent(to: 1500, manual: true, from: 700, at: t0)
        seeks.observed(701, at: t0.addingTimeInterval(1))
        XCTAssertEqual(seeks.pending?.target, 1500, "too soon to tell")
        XCTAssertEqual(seeks.playhead, 700)
        seeks.observed(703.1, at: t0.addingTimeInterval(3.1))
        XCTAssertNil(seeks.pending, "still playing from 11:40 after 3 s: mpv ignored the seek")
        XCTAssertEqual(seeks.playhead, 703.1)

        // A jump that isn't the old spot carrying on is never taken for an ignored seek.
        seeks.sent(to: 1500, manual: true, from: 703, at: t0.addingTimeInterval(4))
        seeks.observed(1499.5, at: t0.addingTimeInterval(9))
        seeks.observed(300, at: t0.addingTimeInterval(9))
        XCTAssertEqual(seeks.pending?.target, 1500)
    }

    func testAnEndDuringAnUnlandedSeekKeepsTheRealPlayhead() {
        let t0 = Date()
        var seeks = SeekTracker()
        seeks.observed(1200, at: t0)
        // Sought to the very end; the torrent delivers the end of file before the seek lands.
        seeks.sent(to: 1710, manual: true, from: 1200, at: t0)
        XCTAssertTrue(seeks.ended(at: 1710, at: t0.addingTimeInterval(6)), "the seek's end, not the episode's")
        XCTAssertNil(seeks.pending)
        XCTAssertEqual(seeks.playhead, 1200, "the end of file is never saved as the position")

        // Landed half a second ago: still the seek's.
        seeks.sent(to: 1710, manual: true, from: 1200, at: t0)
        seeks.landed(at: 1709.9, at: t0.addingTimeInterval(6))
        XCTAssertTrue(seeks.ended(at: 1710, at: t0.addingTimeInterval(6.5)))

        // Landed long ago and played to the end: a natural end, and its position stands.
        seeks.sent(to: 1690, manual: true, from: 1200, at: t0)
        seeks.landed(at: 1690, at: t0)
        seeks.observed(1709, at: t0.addingTimeInterval(19))
        XCTAssertFalse(seeks.ended(at: 1710, at: t0.addingTimeInterval(20)))
        XCTAssertEqual(seeks.playhead, 1710)

        // Skip Credits to the end finishes the episode.
        seeks.sent(to: 1710, manual: false, from: 1600, at: t0)
        XCTAssertFalse(seeks.ended(at: 1710, at: t0.addingTimeInterval(2)))
        XCTAssertNil(seeks.pending)

        // A seek to the middle doesn't explain an end.
        XCTAssertFalse(SeekTracker.isSeekCausedEnd(seekPending: true, secondsSinceLanding: nil, target: 900, position: 1710))
        XCTAssertFalse(SeekTracker.isSeekCausedEnd(seekPending: false, secondsSinceLanding: nil, target: nil, position: 1710))
    }

    // MARK: Releases

    func testFallbackIsDetectedOnlyForANamedRelease() {
        XCTAssertFalse(PlaybackRules.didFallBack(requested: nil, itemId: "item", answered: "item"))
        XCTAssertFalse(PlaybackRules.didFallBack(requested: "item", itemId: "item", answered: "other"))
        XCTAssertFalse(PlaybackRules.didFallBack(requested: "a", itemId: "item", answered: "a"))
        XCTAssertTrue(PlaybackRules.didFallBack(requested: "a", itemId: "item", answered: "b"))
    }

    func testNextReleaseSkipsTriedTorrentsAndThinSwarms() throws {
        let sources = [
            try torrent("item", hash: "AAA", seeders: 400),   // the auto pick, under the item's id
            try torrent("r1", hash: "aaa", seeders: 400),     // same torrent as the auto pick
            try torrent("r2", hash: "bbb", seeders: 3),       // thin swarm
            try torrent("r3", hash: "ccc", seeders: 80),
        ]
        let next = PlaybackRules.nextRelease(in: sources, itemId: "item", tried: ["item"])
        XCTAssertEqual(next?.id, "r3")
        XCTAssertEqual(PlaybackRules.nextRelease(in: sources, itemId: "item", tried: ["item", "r3"])?.id, "r2",
                       "a thin swarm is still better than nothing")
        XCTAssertEqual(PlaybackRules.nextRelease(in: sources, itemId: "item", tried: ["item"], standbyId: "r2")?.id, "r2",
                       "Remux's warm runner-up wins")
    }

    func testPlaceholderClipIsAFailedStart() {
        XCTAssertTrue(PlaybackRules.isPlaceholderClip(duration: 30, runtime: 9000))
        XCTAssertFalse(PlaybackRules.isPlaceholderClip(duration: 8900, runtime: 9000))
        XCTAssertFalse(PlaybackRules.isPlaceholderClip(duration: 30, runtime: 120), "short items are left alone")
    }

    func testReadOnlyWalkthroughsDropEveryAccountWrite() {
        for (method, path) in [("POST", "/Sessions/Playing/Progress"), ("POST", "/Sessions/Playing/Stopped"),
                               ("POST", "/UserPlayedItems/i"), ("DELETE", "/UserFavoriteItems/i"),
                               ("POST", "/Users/Configuration")] {
            XCTAssertTrue(JellyfinClient.isAccountWrite(method, path), "\(method) \(path) changes the account")
        }
        for (method, path) in [("POST", "/Items/i/PlaybackInfo"), ("POST", "/Users/AuthenticateByName"),
                               ("POST", "/QuickConnect/Initiate"), ("GET", "/Items/i")] {
            XCTAssertFalse(JellyfinClient.isAccountWrite(method, path), "\(method) \(path) is needed to browse and play")
        }
    }

    func testStartFailureMessages() {
        XCTAssertEqual(PlaybackRules.startFailureMessage(for: JellyfinError.http(status: 500, message: "stream probe failed"), host: "h"),
                       "None of the releases would start.")
        XCTAssertEqual(PlaybackRules.startFailureMessage(for: JellyfinError.http(status: 503, message: ""), host: "h"),
                       "The server's connection is down. Try again in a minute.")
        XCTAssertEqual(PlaybackRules.startFailureMessage(for: JellyfinError.http(status: 400, message: "Invalid URL: Cannot parse \"itemId\""), host: "h"),
                       "The server couldn't start this video.", "the server's own words never reach the main line")
    }

    // MARK: Waits

    func testStallThresholds() {
        XCTAssertEqual(StallAdvice.forStart(waitingFor: 19, autoSwitchUsed: false), .none)
        XCTAssertEqual(StallAdvice.forStart(waitingFor: 20, autoSwitchUsed: false), .offerAnotherSource)
        XCTAssertEqual(StallAdvice.forStart(waitingFor: 30, autoSwitchUsed: false), .switchSource)
        XCTAssertEqual(StallAdvice.forStart(waitingFor: 30, autoSwitchUsed: true), .offerAnotherSource, "switches once")
        XCTAssertEqual(StallAdvice.forStall(stalledFor: 14, autoSwitchUsed: false), .none)
        XCTAssertEqual(StallAdvice.forStall(stalledFor: 15, autoSwitchUsed: false), .offerAnotherSource)
        XCTAssertEqual(StallAdvice.forStall(stalledFor: 45, autoSwitchUsed: false), .switchSource)
        XCTAssertEqual(StallAdvice.forStall(stalledFor: 60, autoSwitchUsed: true), .offerAnotherSource)
    }

    func testRemuxStatusDecodesStructuredAndPlainShapes() throws {
        let progress = try JSONDecoder().decode(RemuxStartProgress.self, from: Data(
            #"{"Phase":"probing","Attempt":2,"Of":5,"Release":{"Addon":"Torrentio","Resolution":"4K","Hdr":"dv"},"Peers":34,"DownloadBps":6400000}"#.utf8
        ))
        XCTAssertEqual(progress.release, "Torrentio · 4K · Dolby Vision")
        XCTAssertEqual(WaitText.finding(elapsed: 3, remux: progress).title, "Checking release 2 of 5…")

        let stats = try JSONDecoder().decode(RemuxSessionStats.self, from: Data(
            #"{"Kind":"torrent","Peers":{"Live":12,"Seen":40},"DownloadBps":2100000,"Standby":{"MediaSourceId":"r9","Release":"Torrentio · 1080p"}}"#.utf8
        ))
        XCTAssertEqual(stats.livePeers, 12)
        XCTAssertEqual(stats.standby?.mediaSourceId, "r9")
        XCTAssertTrue(PlaybackController.isMissingRoute(JellyfinError.http(status: 404, message: "")))
        XCTAssertFalse(PlaybackController.isMissingRoute(JellyfinError.http(status: 500, message: "")))
    }

    // MARK: Default tracks

    /// HdHub's dual-audio files put Hindi first; Remux points DefaultAudioStreamIndex at English.
    private let dualAudio = #"""
    {"Id":"r1","DefaultAudioStreamIndex":2,"DefaultSubtitleStreamIndex":5,"Remux":{"Source":"ffprobe"},
     "MediaStreams":[
      {"Index":0,"Type":"Video","Codec":"h264"},
      {"Index":1,"Type":"Audio","Codec":"aac","Language":"hin"},
      {"Index":2,"Type":"Audio","Codec":"aac","Language":"eng"},
      {"Index":3,"Type":"Subtitle","Codec":"subrip","Language":"eng","IsExternal":true},
      {"Index":4,"Type":"Subtitle","Codec":"subrip","Language":"hin"},
      {"Index":5,"Type":"Subtitle","Codec":"subrip","Language":"eng"}
     ]}
    """#

    func testDefaultStreamIndexMapsToMpvTrackIds() throws {
        let release = try source(dualAudio)
        XCTAssertEqual(PlaybackRules.mpvTrackId(forStreamIndex: 2, type: .audio, in: release), 2)
        XCTAssertEqual(PlaybackRules.mpvTrackId(forStreamIndex: 1, type: .audio, in: release), 1)
        // The external subtitle isn't in the container: index 5 is mpv's second subtitle track.
        XCTAssertEqual(PlaybackRules.mpvTrackId(forStreamIndex: 5, type: .subtitle, in: release), 2)
        XCTAssertNil(PlaybackRules.mpvTrackId(forStreamIndex: 3, type: .subtitle, in: release))
        XCTAssertNil(PlaybackRules.mpvTrackId(forStreamIndex: 0, type: .audio, in: release), "video isn't audio")
        XCTAssertNil(PlaybackRules.mpvTrackId(forStreamIndex: 9, type: .audio, in: release))

        let tracks = PlaybackRules.initialTracks(for: release, preferences: PlaybackPreferences())
        XCTAssertEqual(tracks.audio, "2", "English, though Hindi comes first")
        XCTAssertEqual(tracks.subtitle, "no", "forced-only subtitles: these are full tracks")
    }

    /// Four Russian AC3 5.1 tracks, the first flagged default, then
    /// the only English track, DTS 5.1, at index 5.
    private let russianFirst = #"""
    {"Id":"b7","DefaultAudioStreamIndex":1,"Remux":{"Source":"ffprobe"},
     "MediaStreams":[
      {"Index":0,"Type":"Video","Codec":"h264"},
      {"Index":1,"Type":"Audio","Codec":"ac3","Language":"rus","Channels":6,"IsDefault":true},
      {"Index":2,"Type":"Audio","Codec":"ac3","Language":"rus","Channels":6},
      {"Index":3,"Type":"Audio","Codec":"ac3","Language":"rus","Channels":6},
      {"Index":4,"Type":"Audio","Codec":"ac3","Language":"rus","Channels":6},
      {"Index":5,"Type":"Audio","Codec":"dts","Language":"eng","Channels":6},
      {"Index":6,"Type":"Subtitle","Codec":"subrip","Language":"rus"},
      {"Index":7,"Type":"Subtitle","Codec":"subrip","Language":"eng","Title":"English SDH"},
      {"Index":8,"Type":"Subtitle","Codec":"subrip","Language":"eng"},
      {"Index":9,"Type":"Subtitle","Codec":"subrip","Language":"en","IsForced":true}
     ]}
    """#

    func testTracksFollowTheViewersLanguageSpeakersAndSubtitles() throws {
        var prefs = PlaybackPreferences()
        let release = try source(russianFirst)
        XCTAssertEqual(PlaybackRules.initialTracks(for: release, preferences: prefs).audio, "5",
                       "English over the container's Russian default")
        XCTAssertEqual(PlaybackRules.initialTracks(for: release, preferences: prefs).subtitle, "4", "forced English (\"en\")")

        prefs.subtitleMode = .always
        XCTAssertEqual(PlaybackRules.initialTracks(for: release, preferences: prefs).subtitle, "3", "full English, not SDH or forced")
        prefs.subtitleMode = .off
        XCTAssertEqual(PlaybackRules.initialTracks(for: release, preferences: prefs).subtitle, "no")

        prefs.audioLanguage = "rus"
        XCTAssertEqual(PlaybackRules.initialTracks(for: release, preferences: prefs).audio, "1")
        prefs.audioLanguage = "jpn"
        XCTAssertEqual(PlaybackRules.initialTracks(for: release, preferences: prefs).audio, "1",
                       "no Japanese: the release's default")

        // A 5.1 track, a stereo commentary, then a stereo mix, all English.
        var mixes = release
        mixes.mediaStreams = [
            MediaStream(index: 1, type: .audio, codec: "eac3", language: "eng", channels: 6),
            MediaStream(index: 2, type: .audio, codec: "aac", language: "eng", title: "Director's Commentary", channels: 2),
            MediaStream(index: 3, type: .audio, codec: "aac", language: "eng", channels: 2),
        ]
        prefs.audioLanguage = "eng"
        XCTAssertEqual(PlaybackRules.initialTracks(for: mixes, preferences: prefs).audio, "3", "stereo speakers: the stereo mix")
        prefs.speakers = .surround
        XCTAssertEqual(PlaybackRules.initialTracks(for: mixes, preferences: prefs).audio, "1", "surround: the 5.1")

        var guessed = release
        guessed.remux?.source = "filename_guess"
        XCTAssertEqual(PlaybackRules.initialTracks(for: guessed, preferences: prefs).audio, "auto",
                       "guessed streams aren't container order: mpv's alang decides")
    }

    // MARK: Up Next

    func testUpNextCountsDownFromTheCreditsAndStopsWhenRewound() {
        var next = AutoNextController(triggerProgressThreshold: 2, triggerRemainingSeconds: 0, countdownDurationSeconds: 10)
        func step(_ t: Double, credits: Double? = 1500) {
            _ = next.update(currentTime: t, duration: 1680, isPaused: false, eofReached: false,
                            hasNextEpisode: true, autoPlayEnabled: true, creditsStart: credits)
        }
        step(1670, credits: nil)
        XCTAssertEqual(next.state, .idle, "without credits, only a verified end starts the countdown")
        step(1400)
        XCTAssertEqual(next.state, .idle)
        step(1501)
        XCTAssertEqual(next.state, .countdown(secondsRemaining: 10))
        step(1400)
        XCTAssertEqual(next.state, .idle, "back before the credits")

        step(1501)
        next.rewound()
        step(1502)
        XCTAssertEqual(next.state, .idle, "a skip back stops the countdown while its seek is pending")
        next.rewindCancelled()
        step(1503)
        XCTAssertEqual(next.state, .countdown(secondsRemaining: 10), "a dropped skip back moved nothing")

        var ended = AutoNextController(triggerProgressThreshold: 2, triggerRemainingSeconds: 0, countdownDurationSeconds: 10)
        _ = ended.update(currentTime: 1300, duration: 1680, isPaused: true, eofReached: true, hasNextEpisode: true,
                         autoPlayEnabled: true, endReason: .networkInterruption)
        XCTAssertEqual(ended.state, .idle, "a cut stream never counts down")
        _ = ended.update(currentTime: 1680, duration: 1680, isPaused: true, eofReached: true, hasNextEpisode: true,
                         autoPlayEnabled: true, endReason: .verifiedAudioVideoEnd)
        XCTAssertEqual(ended.state, .countdown(secondsRemaining: 10))
    }

    // MARK: Labels

    func testSourceLabelReadsAudioAndKind() throws {
        let release = try source(dualAudio)
        XCTAssertEqual(SourceLabel(release).audio, "Hindi AAC, English AAC")
        let russian = try source(russianFirst)
        XCTAssertEqual(SourceLabel(russian).audio, "Russian AC3 5.1, English DTS 5.1", "each language once, with channels")
        XCTAssertNil(PlaybackPreferences().missingAudioNote(SourceLabel(russian)))
        var russianOnly = russian
        russianOnly.mediaStreams = russian.mediaStreams?.filter { $0.language != "eng" }
        XCTAssertEqual(PlaybackPreferences().missingAudioNote(SourceLabel(russianOnly)), "No English audio")
        let debrid = try source(#"{"Id":"d","Remux":{"ProviderInfo":{"source":"Torrentio","service_id":"realdebrid","service_cached":true}}}"#)
        XCTAssertEqual(SourceLabel(debrid).kind, .debrid(cached: true))
        let hdhub = try source(#"{"Id":"w","Remux":{"ProviderInfo":{"source":"HdHub","description":"[Sample] Film.mkv\nHindi\nSample | HdHub"}}}"#)
        XCTAssertEqual(SourceLabel(hdhub).audio, "Hindi")
        XCTAssertEqual(SourceLabel(hdhub).kind, .web)
    }
}

@MainActor
final class JellyfinClientTests: XCTestCase {
    func testPersonalLibraryBehindABasePath() async throws {
        StubURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let account = ServerSession(serverURL: "https://stub.test/media/", userId: "viewer", userName: "Viewer", token: "t")
        let client = JellyfinClient(baseURL: account.serverURL, session: account, deviceId: "d", urlSession: URLSession(configuration: config))
        StubURLProtocol.handler = { request in
            let url = request.url!
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard query.contains(URLQueryItem(name: "UserId", value: "viewer")) else { return (400, Data(), 0) }
            switch url.path {
            case "/media/UserViews": return (200, Data(#"{"Items":[{"Id":"library","Name":"Movies","CollectionType":"movies"}]}"#.utf8), 0)
            case "/media/Items" where query.contains(URLQueryItem(name: "ParentId", value: "library")):
                return (200, Data(#"{"Items":[{"Id":"film","Type":"Movie"}]}"#.utf8), 0)
            case "/media/Items/film": return (200, Data(#"{"Id":"film","Name":"Example"}"#.utf8), 0)
            case "/media/UserFavoriteItems/film" where request.httpMethod == "POST":
                return (200, Data(#"{"IsFavorite":true}"#.utf8), 0)
            default: return (404, Data(), 0)
            }
        }

        let libraries = try await client.views()
        let page = try await client.items(parentId: libraries.first?.id, types: [.movie])
        let film = try await client.item(XCTUnwrap(page.items.first?.id))
        XCTAssertEqual(film.title, "Example")
        let favorite = try await client.setFavorite(film.id, true)
        XCTAssertEqual(favorite.isFavorite, true)
    }
}

// MARK: - The start path, against a stubbed server and a fake engine

@MainActor
final class PlaybackControllerTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    private func makeController(
        sourceId: String? = nil, start: Double = 600, queue: [BaseItem] = [], preferences: PlaybackPreferences = PlaybackPreferences(),
        upNextSeconds: Int = 10
    ) -> (PlaybackController, FakeEngine) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = ServerSession(serverURL: "https://stub.test", userId: "u", userName: "u", token: "t")
        let client = JellyfinClient(
            baseURL: "https://stub.test", session: session, deviceId: "d", urlSession: URLSession(configuration: config)
        )
        let item = queue.first ?? BaseItem(id: "item", name: "Film", type: .movie, runTimeTicks: 60_000_000_000)
        let engine = FakeEngine()
        let controller = PlaybackController(
            item: item, client: client, token: "t", startAt: start, sourceId: sourceId, queue: queue,
            preferences: preferences, upNextSeconds: upNextSeconds, engine: engine
        )
        return (controller, engine)
    }

    private func playbackInfo(first id: String) -> Data {
        Data(#"{"MediaSources":[{"Id":"\#(id)","Remux":{"ProviderInfo":{"source":"Torrentio"}}}],"PlaySessionId":"ps"}"#.utf8)
    }

    private func waitUntil(_ condition: () -> Bool, timeout: Double = 3) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// PlaybackInfo answers with one release; Sessions routes accept; everything else is missing.
    private func serve(first id: String = "item", progressDelay: Double = 0) {
        let info = playbackInfo(first: id)
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/PlaybackInfo") { return (200, info, 0) }
            if path == "/Sessions/Playing/Progress" { return (204, Data(), progressDelay) }
            if path.hasPrefix("/Sessions") { return (204, Data(), 0) }
            return (404, Data(), 0)
        }
    }

    /// A controller whose stream is up and playing at `start`, with Playing already sent.
    private func playingController(
        start: Double = 600, queue: [BaseItem] = [], preferences: PlaybackPreferences = PlaybackPreferences(),
        upNextSeconds: Int = 10
    ) async throws -> (PlaybackController, FakeEngine) {
        let (controller, engine) = makeController(start: start, queue: queue, preferences: preferences, upNextSeconds: upNextSeconds)
        controller.start()
        try await waitUntil { !engine.loads.isEmpty }
        engine.duration = 6000
        engine.ttffMs = 50
        engine.status = .playing
        engine.positionConfirmed = true
        engine.currentTime = start
        engine.confirmedPlayhead = start
        try await waitUntil { StubURLProtocol.paths.contains("/Sessions/Playing") }
        return (controller, engine)
    }

    private func positionTicks(_ path: String) -> [Int] {
        StubURLProtocol.requests.filter { $0.path == path }.compactMap { $0.json?["PositionTicks"] as? Int }
    }

    func testBackDuringPlaybackInfoNeverLoadsOrReports() async throws {
        let info = playbackInfo(first: "item")
        StubURLProtocol.handler = { request in
            request.url!.path.hasSuffix("/PlaybackInfo") ? (200, info, 0.5) : (404, Data(), 0)
        }
        let (controller, engine) = makeController()
        var finished = false
        controller.onFinish = { finished = true }
        controller.start()
        try await Task.sleep(for: .milliseconds(100))
        controller.close()
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertTrue(engine.loads.isEmpty, "a cancelled start never opens the stream")
        XCTAssertFalse(StubURLProtocol.paths.contains { $0.hasPrefix("/Sessions/Playing") })
        XCTAssertFalse(finished, "nothing changed on the server, so pages don't reload")
    }

    func testARejectedPlaceholderClipFailsInsteadOfPlaying() async throws {
        serve()
        let (controller, engine) = makeController()
        controller.start()
        try await waitUntil { !engine.loads.isEmpty }
        // Remux's 30 s "no streams" clip for a 100 min film: the first frame arrives, then the
        // controller stops the engine. FakeEngine.stop() keeps its first-frame time, the worst case.
        engine.duration = 30
        engine.ttffMs = 50
        engine.status = .playing
        try await waitUntil { controller.phase == .failed }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(controller.phase, .failed, "a stopped engine is never taken for a recovered stream")
        XCTAssertFalse(StubURLProtocol.paths.contains("/Sessions/Playing"))
        XCTAssertEqual(engine.loads.count, 1)
    }

    func testAutomaticReconnectPreservesAPauseButNotAFailedClock() async throws {
        for paused in [false, true] {
            StubURLProtocol.reset()
            serve()
            let (controller, engine) = try await playingController()
            defer { controller.close() }
            if paused { engine.pause() }
            engine.isPaused = true
            engine.status = .failed("stream lost")
            try await waitUntil { engine.loads.count == 2 }
            XCTAssertEqual(engine.isPaused, paused)
        }
    }

    private nonisolated static func disconnectAndReconnect() {
        for reason in [AVAudioSession.RouteChangeReason.oldDeviceUnavailable, .newDeviceAvailable] {
            NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil, userInfo: [
                AVAudioSessionRouteChangeReasonKey: reason.rawValue
            ])
        }
    }

    func testLossDuringReconnect() async throws {
        for duringLookup in [false, true] {
            StubURLProtocol.reset()
            let info = playbackInfo(first: "item")
            StubURLProtocol.handler = { request in
                let path = request.url!.path
                guard path.hasSuffix("/PlaybackInfo") else { return (204, Data(), 0) }
                if duringLookup, StubURLProtocol.handledPaths.contains(path) { Self.disconnectAndReconnect() }
                return (200, info, 0)
            }
            let (controller, engine) = try await playingController()
            defer { controller.close() }
            engine.status = .failed("stream lost")
            engine.isPaused = true
            if !duringLookup { Self.disconnectAndReconnect() }
            try await waitUntil { engine.loads.count == 2 }
            XCTAssertTrue(engine.isPaused)
            XCTAssertTrue(controller.awaitingPlay)
        }
    }

    func testLossDuringPlaceholderLookup() async throws {
        let first = playbackInfo(first: "item")
        let alternate = playbackInfo(first: "alternate")
        let list = Data(#"{"Id":"item","Name":"Film","Type":"Movie","MediaSources":[{"Id":"item"},{"Id":"alternate"}]}"#.utf8)
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            if path == "/Items/item" {
                Self.disconnectAndReconnect()
                return (200, list, 0)
            }
            if path.hasSuffix("/PlaybackInfo") {
                return (200, StubURLProtocol.paths.contains("/Items/item") ? alternate : first, 0)
            }
            return (404, Data(), 0)
        }
        let (controller, engine) = makeController()
        defer { controller.close() }
        controller.start()
        try await waitUntil { !engine.loads.isEmpty }
        engine.duration = 30
        engine.ttffMs = 50
        engine.status = .playing
        try await waitUntil { engine.loads.count == 2 }
        XCTAssertEqual(controller.playing?.id, "alternate")
        XCTAssertTrue(engine.isPaused)
    }

    func testLossDuringEndCountdown() async throws {
        serve()
        let episode = BaseItem(id: "item", name: "Pilot", type: .episode, runTimeTicks: 60_000_000_000)
        let next = BaseItem(id: "next", name: "Second", type: .episode, runTimeTicks: 60_000_000_000)
        let (controller, engine) = try await playingController(start: 6000, queue: [episode, next], upNextSeconds: 1)
        defer { controller.close() }
        engine.eofReached = true
        engine.endReason = .verifiedAudioVideoEnd
        engine.isPaused = true
        engine.status = .ended
        try await waitUntil { controller.countdownSeconds == 1 }
        Self.disconnectAndReconnect()
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(engine.loads.count, 1)
        XCTAssertNil(controller.countdownSeconds)
        XCTAssertTrue(controller.showsUpNext)
        controller.playNext()
        try await waitUntil { engine.loads.count == 2 }
        XCTAssertFalse(engine.isPaused)
    }

    func testASeekThatHasntLandedIsNeitherReportedNorResumedFrom() async throws {
        serve()
        let (controller, engine) = try await playingController(start: 600)
        engine.currentTime = 700
        engine.confirmedPlayhead = 700

        // A seek to 25:00 into torrent pieces that aren't there: the engine shows the target.
        engine.currentTime = 1500
        engine.pendingSeekTarget = 1500
        controller.noteSeek()
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(positionTicks("/Sessions/Playing/Progress").contains(15_000_000_000))

        // Switching source now resumes where the stream really was.
        controller.switchSource(to: nil)
        try await waitUntil { engine.loads.count == 2 }
        XCTAssertEqual(engine.loads[1].start, 700)
        try await waitUntil { !self.positionTicks("/Sessions/Playing/Stopped").isEmpty }
        XCTAssertEqual(positionTicks("/Sessions/Playing/Stopped"), [7_000_000_000])
    }

    func testALandedSeekIsReportedWhenItLands() async throws {
        serve()
        let (controller, engine) = try await playingController(start: 600)
        engine.currentTime = 1500
        engine.pendingSeekTarget = 1500
        controller.noteSeek()
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(positionTicks("/Sessions/Playing/Progress").isEmpty)
        engine.pendingSeekTarget = nil   // mpv landed
        engine.confirmedPlayhead = 1500
        try await waitUntil { self.positionTicks("/Sessions/Playing/Progress").contains(15_000_000_000) }
        controller.close()
    }

    func testReportsReachTheServerInTheOrderTheyWereMade() async throws {
        serve(progressDelay: 0.4)
        let (controller, _) = try await playingController(start: 600)
        var stoppedHandledBeforeFinish = false
        controller.onFinish = { stoppedHandledBeforeFinish = StubURLProtocol.handledPaths.contains("/Sessions/Playing/Stopped") }
        controller.notePlaybackStateChanged()   // a Progress that is slow to arrive
        try await waitUntil { StubURLProtocol.paths.contains("/Sessions/Playing/Progress") }
        controller.close()                      // Back while it is on its way
        try await waitUntil { StubURLProtocol.handledPaths.contains("/Sessions/Playing/Stopped") }
        try await Task.sleep(for: .milliseconds(100))
        let handled = StubURLProtocol.handledPaths.filter { $0.hasPrefix("/Sessions/Playing") }
        XCTAssertEqual(handled, ["/Sessions/Playing", "/Sessions/Playing/Progress", "/Sessions/Playing/Stopped"])
        XCTAssertTrue(stoppedHandledBeforeFinish, "pages reload once the server has the final position")
    }

    func testARewindReportedOverDuringItsSlowSeekStillReachesTheServer() async throws {
        serve()
        let (controller, engine) = try await playingController(start: 1500)
        controller.notePlaybackStateChanged()
        // Rewind to 5:00 into pieces that take a while to arrive.
        engine.currentTime = 300
        engine.pendingSeekTarget = 300
        controller.noteSeek()
        controller.notePlaybackStateChanged()   // a pause while it waits: reports the old playhead
        try await Task.sleep(for: .milliseconds(300))
        let beforeLanding = positionTicks("/Sessions/Playing/Progress")
        XCTAssertFalse(beforeLanding.isEmpty)
        XCTAssertEqual(Set(beforeLanding), [15_000_000_000], "until it lands, reports carry the real playhead")
        engine.pendingSeekTarget = nil          // mpv landed
        engine.confirmedPlayhead = 300
        try await waitUntil { self.positionTicks("/Sessions/Playing/Progress").last == 3_000_000_000 }
        controller.close()
        try await waitUntil { !self.positionTicks("/Sessions/Playing/Stopped").isEmpty }
        XCTAssertEqual(positionTicks("/Sessions/Playing/Stopped"), [3_000_000_000], "the bookmark moves back to 5:00")
    }

    func testUpNextWaitsForALandedPlayheadAndNeverFollowsASeekPastTheEnd() async throws {
        let outro = Data(#"{"Items":[{"Type":"Outro","StartTicks":58000000000,"EndTicks":59990000000}]}"#.utf8)
        let info = playbackInfo(first: "item")
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/PlaybackInfo") { return (200, info, 0) }
            if path.hasPrefix("/MediaSegments") { return (200, outro, 0) }
            if path.hasPrefix("/Sessions") { return (204, Data(), 0) }
            return (404, Data(), 0)
        }
        let episode = BaseItem(id: "item", name: "Pilot", type: .episode, runTimeTicks: 60_000_000_000)
        let next = BaseItem(id: "next", name: "Second", type: .episode, runTimeTicks: 60_000_000_000)
        let (controller, engine) = try await playingController(start: 1000, queue: [episode, next])
        try await waitUntil { controller.nextEpisode != nil && controller.creditsStart != nil }

        // A slow seek past the credits (5:50 → 99:55): the bar shows the target, the stream is still at 16:40.
        engine.currentTime = 5995
        engine.pendingSeekTarget = 5995
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(controller.showsUpNext, "no card over a seek that hasn't landed")
        XCTAssertNil(controller.countdownSeconds, "no countdown either")

        // The end of file came from that seek: the engine stays at the real playhead.
        engine.pendingSeekTarget = nil
        engine.endReason = .seekedPastEnd
        engine.confirmedPlayhead = 5995
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(controller.showsUpNext, "a seek past the end never offers the next episode")
        XCTAssertNil(controller.countdownSeconds)

        // Landed in the end credits, playing: the card and the countdown.
        engine.endReason = .none
        try await waitUntil { controller.countdownSeconds != nil }
        XCTAssertTrue(controller.showsUpNext)

        // "Still Watching?" holds the countdown and pauses: that pause is not the viewer cancelling.
        // (It was: the question flickered on and off through the credits, resuming between asks.)
        let held = controller.countdownSeconds
        controller.holdsAutoNext = true
        engine.isPaused = true
        engine.status = .paused
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(controller.countdownSeconds, held, "a held countdown neither cancels nor ticks")
        controller.close()
    }

    /// A file that ends with most of the episode to come reopens where it stopped, without Up Next.
    func testAnEndWellShortOfTheEpisodeReopensInsteadOfMovingOn() async throws {
        serve()
        let episode = BaseItem(id: "item", name: "Pilot", type: .episode, runTimeTicks: 60_000_000_000)
        let next = BaseItem(id: "next", name: "Second", type: .episode, runTimeTicks: 60_000_000_000)
        let (controller, engine) = try await playingController(start: 1000, queue: [episode, next])
        try await waitUntil { controller.nextEpisode != nil }

        engine.currentTime = 2400
        engine.confirmedPlayhead = 2400
        engine.eofReached = true
        engine.endReason = .verifiedAudioVideoEnd
        engine.isPaused = true
        engine.status = .ended
        XCTAssertFalse(controller.showsUpNext, "no Up Next for a stream that stopped at 40%")
        try await waitUntil { engine.loads.count == 2 }
        XCTAssertEqual(engine.loads.last?.start, 2400, "reopened where it stopped")
        XCTAssertEqual(controller.current.id, "item", "still the same episode")

        // The reopened stream plays, then stops early again: an error, still not the next episode.
        engine.duration = 6000
        engine.ttffMs = 50
        engine.positionConfirmed = true
        engine.currentTime = 2400
        engine.confirmedPlayhead = 2400
        engine.endReason = .none
        engine.status = .playing
        engine.isPaused = false
        try await waitUntil { controller.phase == .playing }
        engine.eofReached = true
        engine.endReason = .verifiedAudioVideoEnd
        engine.status = .ended
        try await waitUntil { controller.phase == .failed }
        XCTAssertEqual(controller.current.id, "item")
        XCTAssertEqual(engine.loads.count, 2)
        controller.close()
        // Both sessions' Stopped reach the server before the next test starts.
        try await waitUntil { StubURLProtocol.paths.filter { $0 == "/Sessions/Playing/Stopped" }.count >= 2 }
    }

    func testReportsCoalesceSoTheQueueNeverFallsBehind() async throws {
        let queue = ReportQueue()
        var sent: [String] = []
        func add(_ kind: ReportQueue.Kind, _ session: String, _ name: String, delay: Double = 0) {
            queue.add(kind, session: session) {
                if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
                sent.append(name)
            }
        }
        add(.playing, "A", "playing A", delay: 0.3)   // a slow server
        add(.progress, "A", "progress A1")
        add(.progress, "A", "progress A2")
        add(.progress, "A", "progress A3")
        add(.stopped, "A", "stopped A")
        add(.playing, "B", "playing B")
        add(.progress, "B", "progress B1")
        add(.progress, "B", "progress B2")
        try await waitUntil({ sent.count == 4 }, timeout: 2)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sent, ["playing A", "stopped A", "playing B", "progress B2"])
    }

    /// Leaving reports Stopped at the playhead and stops the engine. Returning reopens the same file.
    /// Automatic plays under the item's id, so asking for that again let Remux choose another release;
    /// coming back asks for the same torrent and file by its own listed id, still allowing a fallback.
    func testLeavingTheAppStopsTheStreamAndComingBackReopensAtThePlayhead() async throws {
        let torrent = { (id: String, hash: String) in
            #"{"Id":"\#(id)","Remux":{"ProviderInfo":{"source":"Torrentio","filename":"f.mkv","descriptor":{"Torrent":{"info_hash":"\#(hash)"}}}}}"#
        }
        let info = Data(#"{"MediaSources":[\#(torrent("item", "aaa")),\#(torrent("other", "bbb")),\#(torrent("listed", "aaa"))],"PlaySessionId":"ps"}"#.utf8)
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/PlaybackInfo") { return (200, info, 0) }
            if path.hasPrefix("/Sessions") { return (204, Data(), 0) }
            return (404, Data(), 0)
        }
        let (controller, engine) = try await playingController(start: 600)
        engine.currentTime = 754
        engine.confirmedPlayhead = 754
        engine.isPaused = true

        controller.park()
        try await waitUntil { StubURLProtocol.paths.contains("/Sessions/Playing/Stopped") }
        let stopped = try XCTUnwrap(StubURLProtocol.requests.last { $0.path == "/Sessions/Playing/Stopped" })
        XCTAssertEqual(stopped.json?["PositionTicks"] as? Int, 7_540_000_000)
        XCTAssertEqual(engine.status, .idle, "nothing streams while the app is away")
        let reports = StubURLProtocol.requests.count
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(StubURLProtocol.requests.count, reports, "no reports while away")

        XCTAssertTrue(controller.unpark())
        try await waitUntil { engine.loads.count == 2 }
        XCTAssertEqual(engine.loads.last?.start, 754, "reopens where it stopped")
        let reopen = try XCTUnwrap(StubURLProtocol.requests.last { $0.path.hasSuffix("/PlaybackInfo") })
        XCTAssertEqual(reopen.json?["MediaSourceId"] as? String, "listed", "the same release, not a new choice")
        XCTAssertFalse(reopen.query.contains("RemuxNoFallback"), "a dead release still falls back")
        controller.close()
    }

    func testAPickAnsweredWithAnotherReleaseFailsInsteadOfPlayingIt() async throws {
        let info = playbackInfo(first: "other")
        StubURLProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/PlaybackInfo") { return (200, info, 0) }
            if path.hasPrefix("/Sessions") { return (204, Data(), 0) }
            return (404, Data(), 0)
        }
        let (controller, engine) = makeController(sourceId: "picked", start: 600)
        controller.start()
        try await waitUntil { controller.phase == .failed }

        let request = try XCTUnwrap(StubURLProtocol.requests.first { $0.path.hasSuffix("/PlaybackInfo") })
        XCTAssertTrue(request.query.contains("RemuxNoFallback=true"))
        XCTAssertEqual(request.json?["MediaSourceId"] as? String, "picked")
        XCTAssertTrue(engine.loads.isEmpty, "the viewer's pick is never swapped for another release")
        controller.close()
    }

    func testAStartThatNeverPlayedKeepsTheBookmark() async throws {
        serve(first: "auto")
        let (controller, engine) = makeController(start: 600)
        controller.start()
        try await waitUntil { !engine.loads.isEmpty }
        XCTAssertEqual(engine.loads[0].start, 600)

        // A first frame, but the playhead never advances: the position is unconfirmed.
        engine.duration = 6000
        engine.ttffMs = 50
        engine.status = .playing
        engine.currentTime = 0
        try await waitUntil { StubURLProtocol.paths.contains("/Sessions/Playing") }
        controller.close()
        try await waitUntil { StubURLProtocol.paths.contains("/Sessions/Playing/Stopped") }
        let stopped = try XCTUnwrap(StubURLProtocol.requests.last { $0.path == "/Sessions/Playing/Stopped" })
        XCTAssertEqual(stopped.json?["PositionTicks"] as? Int, 6_000_000_000, "0:00 never replaces the bookmark")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(StubURLProtocol.requests.last?.path, "/Sessions/Playing/Stopped", "nothing reports after Stopped")
    }
}

/// Answers every request from `handler` (status, body, delay) and records what was asked.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Recorded {
        let path: String
        let query: String
        let body: Data?
        var json: [String: Any]? { body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
    }

    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data, Double))?
    nonisolated(unsafe) private static var recorded: [Recorded] = []
    /// Paths in the order the "server" handled them (after each request's delay).
    nonisolated(unsafe) private static var handled: [String] = []
    private static let lock = NSLock()
    private let cancelLock = NSLock()
    private var cancelled = false

    static func reset() {
        lock.withLock {
            recorded = []
            handled = []
        }
        handler = nil
    }

    static var requests: [Recorded] { lock.withLock { recorded } }
    static var paths: [String] { requests.map(\.path) }
    static var handledPaths: [String] { lock.withLock { handled } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            stream.close()
            body = data
        }
        let url = request.url!
        Self.lock.withLock {
            Self.recorded.append(Recorded(path: url.path, query: url.query ?? "", body: body))
        }
        let (status, data, delay) = Self.handler?(request) ?? (404, Data(), 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            guard !cancelLock.withLock({ cancelled }) else { return }
            Self.lock.withLock { Self.handled.append(url.path) }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        cancelLock.withLock { cancelled = true }
    }
}

/// Records loads; the test sets what the player "shows".
@MainActor
final class FakeEngine: PlaybackEngine {
    struct Load { let url: String; let start: Double }

    let engineName = "fake"
    var status: PlaybackStatus = .idle
    var currentTime: Double = 0
    var duration: Double = 0
    var isPaused = false
    var pauseRequested = false
    private var nextLoadPaused = false
    var eofReached = false
    var endReason: PlaybackEndReason = .none
    var effectiveAudioVideoDuration: Double?
    var audioTracks: [MediaTrack] = []
    var subtitleTracks: [MediaTrack] = []
    var ttffMs: Int?
    var positionConfirmed = false
    var pendingSeekTarget: Double?
    var confirmedPlayhead: Double?
    var videoDimensions: String?
    var lastError: String?
    var rate: Float = 1
    var preferredDisplayCriteria: DisplayCriteria?
    private(set) var loads: [Load] = []

    func makeVideoSurface() -> PlatformView { PlatformView() }
    func setRate(_ rate: Float) { self.rate = rate }
    func pauseNextLoad() { nextLoadPaused = true }
    func load(url: URL, headers: [String: String], startTime: Double) {
        loads.append(Load(url: url.absoluteString, start: startTime))
        isPaused = nextLoadPaused
        pauseRequested = nextLoadPaused
        nextLoadPaused = false
        status = .loading
    }
    func play() { isPaused = false; pauseRequested = false }
    func pause() { isPaused = true; pauseRequested = true }
    func togglePlayPause() { if isPaused { play() } else { pause() } }
    func seek(to seconds: Double) { currentTime = seconds }
    func seekRelative(by deltaSeconds: Double) { currentTime += deltaSeconds }
    func selectAudioTrack(id: String) {}
    func selectSubtitleTrack(id: String?) {}
    /// Keeps `ttffMs`, as the engine did before it learned not to: the controller mustn't rely on it.
    func stop() {
        status = .idle
        isPaused = true
        pauseRequested = false
        nextLoadPaused = false
        currentTime = 0
        duration = 0
        eofReached = false
        endReason = .userStopped
        ttffMs = nil
        positionConfirmed = false
        confirmedPlayhead = nil
    }
}
