import AVFoundation
import CoreMedia
import Foundation
import QuartzCore
import os
#if canImport(Libmpv)
import Libmpv
#else
import MPVKit
#endif

let playbackLog = Logger(subsystem: "JellyTV", category: "playback")

/// Guards MoltenVK against transient 1x1 drawable allocations during layout transitions.
final class MPVMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            if Int(newValue.width) > 1 && Int(newValue.height) > 1 {
                super.drawableSize = newValue
            }
        }
    }
}

/// Safe weak indirection for libmpv's C wakeup callback so asynchronous main-queue drains
/// can never dereference a deallocated engine.
private final class MPVWakeupBox: @unchecked Sendable {
    weak var engine: MPVPlaybackEngine?
    init(_ engine: MPVPlaybackEngine) { self.engine = engine }
}

/// Top-level nonisolated C callback invoked from libmpv's background threads (Swift 6 inserts a
/// MainActor assertion on closures defined inside a @MainActor type).
private func mpvWakeupCallback(_ ctx: UnsafeMutableRawPointer?) {
    guard let ctx else { return }
    let box = Unmanaged<MPVWakeupBox>.fromOpaque(ctx).takeUnretainedValue()
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            box.engine?.drainEvents()
        }
    }
}

/// Production libmpv playback engine backed by upstream MPVKit (`vo=gpu-next`, MoltenVK,
/// VideoToolbox hardware decode, and GPU-composited `libass` subtitle rendering).
///
/// Key properties:
/// - Lazy initialization: zero Vulkan/MoltenVK startup cost during app launch; initializes once
///   on first player presentation or `load()`, then stays warm across episode switches.
/// - Cleanly handles Matroska (.mkv), HEVC 10-bit, FLAC/Opus/E-AC-3/AAC, and styled ASS/SSA.
/// - Distinguishes verified natural A/V end (even on subtitle-inflated MKVs where `currentTime` is
///   ~50% of container duration) from truncated HTTP streams and manual seeks past end.
@MainActor
@Observable
public final class MPVPlaybackEngine: PlaybackEngine {
    public let engineName = "libmpv (gpu-next · VideoToolbox)"

    public private(set) var status: PlaybackStatus = .idle
    public private(set) var currentTime: Double = 0
    public private(set) var duration: Double = 0
    public private(set) var isPaused: Bool = true
    public private(set) var pauseRequested = false
    public private(set) var eofReached: Bool = false
    public private(set) var endReason: PlaybackEndReason = .none
    public private(set) var effectiveAudioVideoDuration: Double?
    public private(set) var audioTracks: [MediaTrack] = []
    public private(set) var subtitleTracks: [MediaTrack] = []
    public private(set) var ttffMs: Int?
    public private(set) var bufferingPercent: Int?
    public private(set) var isSeeking: Bool = false
    public private(set) var videoDimensions: String?
    public private(set) var lastError: String?
    public private(set) var rate: Float = 1.0
    public private(set) var preferredDisplayCriteria: DisplayCriteria?

    private let surfaceView: MPVMetalHostView
    private let headphones = HeadphonePlayback()
    private var mpv: OpaquePointer?
    private var wakeupBox: Unmanaged<MPVWakeupBox>?

    private var loadStartedAt: Date?
    private var loadedURL: URL?
    private var loadedHeaders: [String: String] = [:]
    private var loadedStartTime: Double = 0
    private var initialFileSize: Int64 = 0
    private var preFirstFrameRetryCount = 0
    private var preFirstFrameRetryTask: Task<Void, Never>?
    private var loadPending = false
    private var fileStarted = false
    /// FILE_LOADED arrived for the current load (an end before it belongs to the previous file).
    private var fileLoaded = false
    /// This load's `aid`/`sid`, passed with loadfile (and again on a pre-first-frame retry).
    private var loadedTrackOptions = "aid=auto,sid=auto"
    private var requestedTracks = (audio: "auto", subtitle: "auto")
    private var trackPreferences: PlaybackPreferences?
    /// A seek mpv accepted but hasn't started (MPV_EVENT_SEEK): a restart drained before then is an older seek's.
    private var awaitingSeekStart = false
    /// Seconds the playhead advanced under playback since the load, from small steps only (seek jumps
    /// don't count). The evidence that this load really played.
    private var playedSeconds: Double = 0
    private var lastProgressPos: Double?
    /// The viewer sought and mpv landed there (a seek that never lands confirms nothing).
    private var userSought = false
    public var positionConfirmed: Bool { playedSeconds >= 1.0 || userSought }
    /// The confirmed playhead and the seek in flight. `currentTime` shows a pending seek's target so
    /// the bar follows the viewer; only `seeks.playhead` is a position the stream reached.
    @ObservationIgnored private var seeks = SeekTracker()
    public var pendingSeekTarget: Double? { seeks.pending?.target }
    public var confirmedPlayhead: Double? { positionConfirmed ? seeks.playhead : nil }
    private var isActivePlayback = false
    private var lastTimePublishAt = Date.distantPast
    private var lastSkipSeekAt: Date?
    private var lastSkipSeekTarget: Double?
    private var lastNetworkErrorAt: Date?
    private var lastNetworkErrorDetail: String?
    private var videoWidth: Int = 0
    private var videoHeight: Int = 0
    private var containerFPS: Double = 0
    private var videoPrimaries: String = ""
    private var videoGamma: String = ""

    private enum PropTag: UInt64 {
        case timePos = 1
        case duration = 2
        case pause = 3
        case pausedForCache = 4
        case eofReached = 5
        case speed = 6
        case trackCount = 7
        case aid = 8
        case sid = 9
        case videoW = 10
        case videoH = 11
        case containerFPS = 12
        case primaries = 13
        case gamma = 14
        case cacheBufferingState = 15
        case seeking = 16
    }

    public init() {
        let bounds = PlatformScreen.bounds
        let initialFrame = bounds.width > 1 && bounds.height > 1
            ? bounds
            : CGRect(x: 0, y: 0, width: 1920, height: 1080)
        self.surfaceView = MPVMetalHostView(frame: initialFrame)
    }

    isolated deinit {
        stopObservingAudio()
        if let mpv {
            mpv_set_wakeup_callback(mpv, nil, nil)
            mpv_terminate_destroy(mpv)
        }
        wakeupBox?.release()
    }

    /// Explicitly destroys the underlying mpv instance (useful for short-lived diagnostic probes).
    public func shutdown() {
        stopObservingAudio()
        guard let mpv else { return }
        self.mpv = nil
        mpv_set_wakeup_callback(mpv, nil, nil)
        mpv_terminate_destroy(mpv)
        wakeupBox?.release()
        wakeupBox = nil
        isActivePlayback = false
        status = .idle
        isPaused = true
    }

    public func makeVideoSurface() -> PlatformView {
        ensureInitialized()
        if surfaceView.superview != nil {
            surfaceView.removeFromSuperview()
        }
        return surfaceView
    }

    public func warmup() {
        ensureInitialized()
    }

    // MARK: - Playback Controls

    public func load(url: URL, headers: [String: String] = [:], startTime: Double = 0) {
        load(url: url, headers: headers, startTime: startTime, audioTrack: "auto", subtitleTrack: "auto")
    }

    /// `audioTrack`/`subtitleTrack` are mpv `aid`/`sid` values ("2", "no", "auto") chosen before the
    /// file opens, so the first audio heard is already the right language. "auto" leaves the choice to
    /// alang/slang. Set on every load, so a track picked in the previous file never carries over.
    public func load(url: URL, headers: [String: String], startTime: Double, audioTrack: String, subtitleTrack: String) {
        ensureInitialized()
        // Per-file options: mpv applies them to this file alone, after it has reset the previous
        // file's track choice, so a track picked in one title never decides the next one's.
        loadedTrackOptions = "aid=\(audioTrack),sid=\(subtitleTrack)"
        requestedTracks = (audioTrack, subtitleTrack)
        let startPaused = nextLoadPaused
        nextLoadPaused = false
        guard let mpv else {
            stopObservingAudio()
            let msg = "Failed to initialize libmpv playback engine."
            lastError = msg
            status = .failed(msg)
            return
        }

        preFirstFrameRetryTask?.cancel()
        preFirstFrameRetryTask = nil
        preFirstFrameRetryCount = 0
        loadStartedAt = Date()
        loadedURL = url
        loadedHeaders = headers
        loadedStartTime = startTime
        initialFileSize = 0
        loadPending = true
        fileStarted = false
        fileLoaded = false
        playedSeconds = 0
        lastProgressPos = nil
        userSought = false
        isActivePlayback = true
        lastSkipSeekAt = nil
        lastSkipSeekTarget = nil
        seeks.reset()
        awaitingSeekStart = false
        lastNetworkErrorAt = nil
        lastNetworkErrorDetail = nil
        lastTimePublishAt = .distantPast

        ttffMs = nil
        bufferingPercent = nil
        isSeeking = false
        lastError = nil
        eofReached = false
        endReason = .none
        effectiveAudioVideoDuration = nil
        currentTime = max(0, startTime)
        duration = 0
        audioTracks = []
        subtitleTracks = []
        videoDimensions = nil
        preferredDisplayCriteria = nil
        videoWidth = 0
        videoHeight = 0
        containerFPS = 0
        videoPrimaries = ""
        videoGamma = ""
        isPaused = startPaused
        pauseRequested = startPaused
        status = .loading
        needsRouteReload = false
        observeAudioRoute()
        headphones.start(isPlaying: { [weak self] in
            guard let self, self.isActivePlayback, !self.eofReached else { return nil }
            switch self.status {
            case .idle, .failed, .ended: return nil
            case .loading, .playing, .buffering, .paused: return !self.pauseRequested && !self.isPaused
            }
        }, setPlaying: { [weak self] playing in
            if playing { self?.resumePlayback() } else { self?.pause() }
        })

        // Configure per-stream headers and native resume position before loadfile.
        if headers.isEmpty {
            mpv_set_property_string(mpv, "http-header-fields", "")
        } else {
            let formatted = headers
                .map { "\($0.key): \($0.value)" }
                .joined(separator: ",")
            mpv_set_property_string(mpv, "http-header-fields", formatted)
        }

        if startTime > 0.5 {
            mpv_set_property_string(mpv, "start", String(format: "+%.3f", startTime))
        } else {
            mpv_set_property_string(mpv, "start", "none")
        }
        playbackLog.info("load start=\(startTime, format: .fixed(precision: 1)) kind=\(url.path.contains("/Videos/") ? "remux" : url.isFileURL ? "file" : "http", privacy: .public)")

        var speedVal = Double(rate)
        mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &speedVal)

        runCommand(["loadfile", url.absoluteString, "replace", "-1", loadedTrackOptions])
        // Unpause AFTER loadfile (and again on FILE_LOADED) so keep-open=yes EOF pause on the
        // previous episode can never leave an in-place next episode paused at 0:00. A load coming
        // back to the app stays paused on its first frame instead.
        mpv_set_property_string(mpv, "pause", pauseRequested ? "yes" : "no")
    }

    private var nextLoadPaused = false

    public func pauseNextLoad() { nextLoadPaused = true }

    /// How the network side of the stream is doing, read on demand (about once a second while the
    /// player shows a wait) rather than observed, so playback's event loop carries no extra traffic.
    public func networkStats() -> NetworkStats {
        guard mpv != nil, isActivePlayback else { return NetworkStats() }
        let speed = optionalInt64("cache-speed").map(Double.init)
        let ahead = optionalDouble("demuxer-cache-duration")
        let fill = getFlag("paused-for-cache") ? optionalInt64("cache-buffering-state").map(Int.init) : nil
        return NetworkStats(
            bytesPerSecond: speed.flatMap { $0 >= 0 ? $0 : nil },
            secondsAhead: ahead.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
            fillPercent: fill.flatMap { (0...100).contains($0) ? $0 : nil }
        )
    }

    /// Languages for the tracks mpv picks itself (releases whose streams Remux only guessed), and the
    /// output: stereo speakers get a 5.1 or 7.1 track downmixed here, with the centre channel (dialogue)
    /// raised over the surrounds and the mix normalized so it never clips, instead of six channels
    /// handed to a TV that may fold them down badly or not at all.
    public func applyPreferences(_ preferences: PlaybackPreferences) {
        trackPreferences = preferences
        guard let mpv else { return }
        let alang = preferences.audioLanguage.isEmpty ? "" : Self.mpvLanguages(preferences.audioLanguage)
        mpv_set_property_string(mpv, "alang", alang)
        // Foreign parts only: no language match, so only a forced track can come on by itself.
        mpv_set_property_string(mpv, "slang", preferences.subtitleMode == .always ? Self.mpvLanguages(preferences.subtitleLanguage) : "")
        switch preferences.subtitleMode {
        case .off, .forced:
            // Only a forced track in the audio's language comes on by itself.
            mpv_set_property_string(mpv, "subs-fallback", "no")
            mpv_set_property_string(mpv, "subs-fallback-forced", "yes")
            mpv_set_property_string(mpv, "subs-with-matching-audio", "forced")
        case .always:
            mpv_set_property_string(mpv, "subs-fallback", "default")
            mpv_set_property_string(mpv, "subs-fallback-forced", "yes")
            mpv_set_property_string(mpv, "subs-with-matching-audio", "yes")
        }
        if preferences.speakers == .stereo {
            mpv_set_property_string(mpv, "audio-channels", "stereo")
            mpv_set_property_string(mpv, "audio-normalize-downmix", "yes")
            // libswresample's centre and surround levels (linear; 0.707 each by default). Measured on a
            // 5.1 tone: dialogue 3 dB over the front effects (the default puts it 3 dB under), surrounds
            // 6 dB below the fronts. Normalized, so the sum never clips: surround titles play about 9 dB
            // quieter than a stereo track (this ffmpeg build has no limiter to win that back safely).
            mpv_set_property_string(mpv, "audio-swresample-o", "center_mix_level=1.414,surround_mix_level=0.5")
        } else {
            mpv_set_property_string(mpv, "audio-channels", "auto-safe")
            mpv_set_property_string(mpv, "audio-normalize-downmix", "no")
            mpv_set_property_string(mpv, "audio-swresample-o", "")
        }
    }

    /// A track the viewer picked replaces the one asked for at load, so a retry of this file keeps it.
    private func noteTrackChoice(audio: String? = nil, subtitle: String? = nil) {
        requestedTracks = (audio ?? requestedTracks.audio, subtitle ?? requestedTracks.subtitle)
        loadedTrackOptions = "aid=\(requestedTracks.audio),sid=\(requestedTracks.subtitle)"
    }

    /// The tracks asked for at load, once the file is open. mpv applies per-file `aid`/`sid` before it
    /// resets track choices for a file whose layout differs from the last one, so a numeric choice can
    /// be lost; and for a release whose tracks Remux only guessed, "Foreign Parts Only" picks here: a
    /// forced track in the subtitle language, else in the audio's, else none.
    private func enforceRequestedTracks() {
        guard let mpv else { return }
        let (audio, subtitle) = requestedTracks
        playbackLog.info("tracks after load aid \(self.getString("aid"), privacy: .public) sid \(self.getString("sid"), privacy: .public) (asked \(audio, privacy: .public)/\(subtitle, privacy: .public))")
        if audio != "auto", getString("aid") != audio { mpv_set_property_string(mpv, "aid", audio) }
        if subtitle != "auto" {
            if getString("sid") != subtitle { mpv_set_property_string(mpv, "sid", subtitle) }
            return
        }
        guard let prefs = trackPreferences, prefs.subtitleMode == .forced else { return }
        var audioLanguage: String?
        var forced: [(id: String, lang: String)] = []
        for i in 0..<Int(getInt64("track-list/count")) {
            let type = getString("track-list/\(i)/type")
            if type == "audio", getFlag("track-list/\(i)/selected") { audioLanguage = getString("track-list/\(i)/lang") }
            if type == "sub", getFlag("track-list/\(i)/forced") {
                forced.append((getString("track-list/\(i)/id"), getString("track-list/\(i)/lang")))
            }
        }
        let audioCode = PlaybackPreferences.code(for: audioLanguage)
        let pick = forced.first { PlaybackPreferences.language($0.lang, is: prefs.subtitleLanguage) }
            ?? forced.first { audioCode != nil && PlaybackPreferences.code(for: $0.lang) == audioCode }
        let wanted = pick?.id ?? "no"
        if getString("sid") != wanted { mpv_set_property_string(mpv, "sid", wanted) }
    }

    /// Reopens the audio output, as after an AirPods connection or drop, when the clock it drives stops.
    public func reloadAudioOutput() {
        guard mpv != nil else { return }
        let result = runCommand(["ao-reload"])
        playbackLog.info("ao-reload \(result >= 0 ? "ok" : String(cString: mpv_error_string(result)), privacy: .public)")
    }

    /// Headphones joining can leave libmpv's audio unit writing to the old route, which freezes the
    /// picture with it. This observer only repairs the output; HeadphonePlayback owns transport.
    /// If still paused when the device joins, wait for an actual Play before reopening the output.
    ///
    /// Reopening the output reactivates the audio session, which interrupts whatever else is playing,
    /// and reconfigures the route, which posts more route changes. So it happens only while this app
    /// plays (a backgrounded player is paused), only for a device arriving (never for the
    /// configuration changes a reload itself causes), and at most once every few seconds.
    private func observeAudioRoute() {
        guard routeObserver == nil else { return }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            guard let reason = AVAudioSession.RouteChangeReason(rawValue: raw),
                  reason == .newDeviceAvailable
            else { return }
            MainActor.assumeIsolated {
                guard let self, self.isActivePlayback, self.fileLoaded, !self.eofReached else { return }
                self.needsRouteReload = true
                if !self.isPaused { self.reloadRouteIfNeeded() }
            }
        }
    }

    private var routeObserver: NSObjectProtocol?
    private var needsRouteReload = false
    private var lastRouteReload = Date.distantPast

    private func reloadRouteIfNeeded() {
        guard needsRouteReload else { return }
        needsRouteReload = false
        guard Date().timeIntervalSince(lastRouteReload) > 5 else { return }
        lastRouteReload = Date()
        reloadAudioOutput()
    }

    private func stopObservingAudio() {
        headphones.stop()
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        needsRouteReload = false
    }

    /// "eng" → "eng,en": mpv matches the tag the file carries, which is either.
    static func mpvLanguages(_ code: String) -> String {
        guard !code.isEmpty else { return "" }
        let twin = PlaybackPreferences.bibliographic[code]
        let two = Locale.Language(identifier: twin ?? code).languageCode?.identifier(.alpha2)
        return [code, twin, two].compactMap { $0 }.joined(separator: ",")
    }

    public func setRate(_ rate: Float) {
        self.rate = rate
        seeks.rateChanged(Double(rate))
        guard let mpv else { return }
        var speedVal = Double(rate)
        mpv_set_property(mpv, "speed", MPV_FORMAT_DOUBLE, &speedVal)
    }

    public func play() {
        headphones.cancelResume()
        // A stopped engine (the error screen) takes no audio from other apps. HeadphonePlayback
        // already activated and checked the route before calling resumePlayback itself.
        if isActivePlayback { NowPlayingCoordinator.shared.reassertAudioSession() }
        resumePlayback()
    }

    private func resumePlayback() {
        guard let mpv else { return }
        pauseRequested = false
        reloadRouteIfNeeded()
        if eofReached {
            // Replay from start if user hits Play after natural EOF.
            eofReached = false
            endReason = .none
            runCommand(["seek", "0", "absolute+exact"])
        }
        mpv_set_property_string(mpv, "pause", "no")
        isPaused = false
        if case .paused = status { status = .playing }
    }

    /// Pauses a file another start is about to replace, keeping its picture, and drops its own
    /// pending and future start retries so it can't unpause and reload under the new start.
    public func holdForReplacement() {
        stopObservingAudio()
        preFirstFrameRetryTask?.cancel()
        preFirstFrameRetryTask = nil
        preFirstFrameRetryCount = Int.max
        pause()
    }

    public func pause() {
        headphones.cancelResume()
        guard let mpv else { return }
        pauseRequested = true
        mpv_set_property_string(mpv, "pause", "yes")
        isPaused = true
        if isActivePlayback, !eofReached, case .failed = status {
            // keep failed
        } else if isActivePlayback, !eofReached {
            status = .paused
        }
    }

    public func togglePlayPause() {
        if isPaused { play() } else { pause() }
    }

    public func seek(to seconds: Double) {
        let clamped = max(0, duration > 0 ? min(duration, seconds) : seconds)
        guard sendSeek(to: clamped, manual: true) else { return }
        lastSkipSeekAt = nil
        lastSkipSeekTarget = nil
    }

    public func seekForSkip(to seconds: Double) {
        let effectiveMax = displayDuration > 0 ? displayDuration : duration
        let clamped = max(0, effectiveMax > 0 ? min(effectiveMax, seconds) : seconds)
        guard sendSeek(to: clamped, manual: false) else { return }
        lastSkipSeekAt = Date()
        lastSkipSeekTarget = clamped
        // If skipping to the very end of the A/V stream while paused, unpause so mpv reaches EOF cleanly.
        if effectiveMax > 0 && clamped >= effectiveMax - 1.5 && isPaused {
            play()
        }
    }

    public func seekRelative(by deltaSeconds: Double) {
        seek(to: currentTime + deltaSeconds)
    }

    /// Sends a seek and, only if mpv takes it, makes it the pending seek (replacing one in flight).
    /// Before the first frame, on a stream mpv can't seek in, or when mpv refuses the command, nothing
    /// changes and false is returned.
    private func sendSeek(to target: Double, manual: Bool) -> Bool {
        guard mpv != nil, fileLoaded, !loadPending else { return false }
        guard getFlag("seekable") || getFlag("partially-seekable") else {
            playbackLog.info("seek to \(target, format: .fixed(precision: 1)) skipped: stream isn't seekable")
            return false
        }
        let result = runCommand(["seek", String(format: "%.3f", target), "absolute+exact"])
        guard result >= 0 else {
            playbackLog.info("seek to \(target, format: .fixed(precision: 1)) refused: \(String(cString: mpv_error_string(result)), privacy: .public)")
            return false
        }
        seeks.sent(to: target, manual: manual, from: seeks.playhead ?? currentTime, rate: Double(rate), at: Date())
        awaitingSeekStart = true
        eofReached = false
        endReason = .none
        lastProgressPos = nil
        currentTime = target
        return true
    }

    public func selectAudioTrack(id: String) {
        guard let mpv else { return }
        mpv_set_property_string(mpv, "aid", id)
        noteTrackChoice(audio: id)
        refreshTracks()
    }

    public func setSubtitlesRaised(_ raised: Bool) {
        guard let mpv else { return }
        // Percent of the picture height for the bottom line of ordinary dialogue: 76 clears the title
        // and scrubber, which start at about 78% (y 845 of 1080). ASS events placed with \pos or
        // \move (signs) keep their authored position.
        mpv_set_property_string(mpv, "sub-pos", raised ? "76" : "100")
    }

    public func selectSubtitleTrack(id: String?) {
        guard let mpv else { return }
        mpv_set_property_string(mpv, "sid", id ?? "no")
        noteTrackChoice(subtitle: id ?? "no")
        refreshTracks()
    }

    public func stop() {
        stopObservingAudio()
        nextLoadPaused = false
        pauseRequested = false
        setSubtitlesRaised(false)
        preFirstFrameRetryTask?.cancel()
        preFirstFrameRetryTask = nil
        preFirstFrameRetryCount = 0
        isActivePlayback = false
        loadPending = false
        fileStarted = false
        endReason = .userStopped
        eofReached = false
        effectiveAudioVideoDuration = nil
        isPaused = true
        currentTime = 0
        duration = 0
        audioTracks = []
        subtitleTracks = []
        videoDimensions = nil
        preferredDisplayCriteria = nil
        bufferingPercent = nil
        isSeeking = false
        // A stopped engine has no first frame and no playhead: nothing may read it as a live stream.
        ttffMs = nil
        playedSeconds = 0
        userSought = false
        fileLoaded = false
        seeks.reset()
        awaitingSeekStart = false
        status = .idle
        guard let mpv else { return }
        mpv_set_property_string(mpv, "start", "none")
        runCommand(["stop"])
    }

    // MARK: - Initialization & Event Loop

    private func ensureInitialized() {
        guard mpv == nil else { return }
        guard let handle = mpv_create() else {
            lastError = "mpv_create() returned nil"
            return
        }

        mpv_request_log_messages(handle, "warn")

        var wid = Int64(Int(bitPattern: Unmanaged.passUnretained(surfaceView.metalLayer).toOpaque()))
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)

        setOption(handle, "vo", "gpu-next")
        setOption(handle, "gpu-api", "vulkan")
        setOption(handle, "gpu-context", "moltenvk")
        setOption(handle, "hwdec", "videotoolbox")
        setOption(handle, "hwdec-software-fallback", "yes")
        setOption(handle, "video-rotate", "no")
        setOption(handle, "keep-open", "yes")
        // Tell libmpv's ao_audiounit NOT to set AVAudioSessionCategoryOptionMixWithOthers (which it does
        // whenever audio-exclusive=no). MixWithOthers disqualifies the app from tvOS Now Playing ownership,
        // causing Bluetooth/AirPods play/pause buttons to resume background music instead of controlling this app.
        // On the Mac, exclusive means Core Audio hog mode, which takes the output from every other app.
        setOption(handle, "audio-exclusive", PlatformMediaSession.mpvExclusiveAudio ? "yes" : "no")

        // Respect MKV FlagDefault while preferring Japanese audio + English subtitles when unmarked.
        setOption(handle, "subs-match-os-language", "no")
        setOption(handle, "subs-fallback", "yes")
        setOption(handle, "alang", "eng,en")
        setOption(handle, "slang", "eng,en")

        // Keep a short window behind the playhead for backward seeks.
        setOption(handle, "cache", "yes")
        setOption(handle, "demuxer-max-bytes", "120MiB")
        setOption(handle, "demuxer-max-back-bytes", "40MiB")
        setOption(handle, "demuxer-readahead-secs", "30")
        setOption(handle, "network-timeout", "60")
        setOption(handle, "user-agent", JellyfinClient.userAgent)
        setOption(handle, "stream-lavf-o", "reconnect=1,reconnect_streamed=1,reconnect_on_network_error=1,reconnect_on_http_error=5xx,reconnect_delay_max=30")

        let initStatus = mpv_initialize(handle)
        guard initStatus >= 0 else {
            let err = String(cString: mpv_error_string(initStatus))
            lastError = "mpv_initialize failed: \(err)"
            mpv_terminate_destroy(handle)
            return
        }

        self.mpv = handle

        mpv_observe_property(handle, PropTag.timePos.rawValue, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropTag.duration.rawValue, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropTag.pause.rawValue, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, PropTag.pausedForCache.rawValue, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, PropTag.eofReached.rawValue, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, PropTag.speed.rawValue, "speed", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropTag.trackCount.rawValue, "track-list/count", MPV_FORMAT_INT64)
        mpv_observe_property(handle, PropTag.aid.rawValue, "aid", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.sid.rawValue, "sid", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.videoW.rawValue, "video-params/w", MPV_FORMAT_INT64)
        mpv_observe_property(handle, PropTag.videoH.rawValue, "video-params/h", MPV_FORMAT_INT64)
        mpv_observe_property(handle, PropTag.containerFPS.rawValue, "container-fps", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, PropTag.primaries.rawValue, "video-params/primaries", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.gamma.rawValue, "video-params/gamma", MPV_FORMAT_STRING)
        mpv_observe_property(handle, PropTag.cacheBufferingState.rawValue, "cache-buffering-state", MPV_FORMAT_INT64)
        mpv_observe_property(handle, PropTag.seeking.rawValue, "seeking", MPV_FORMAT_FLAG)

        let box = Unmanaged.passRetained(MPVWakeupBox(self))
        self.wakeupBox = box
        mpv_set_wakeup_callback(handle, mpvWakeupCallback, box.toOpaque())
    }

    fileprivate func drainEvents() {
        guard let mpv else { return }
        while true {
            guard let evPtr = mpv_wait_event(mpv, 0) else { return }
            let ev = evPtr.pointee
            switch ev.event_id {
            case MPV_EVENT_NONE:
                return

            case MPV_EVENT_SEEK:
                if isActivePlayback { awaitingSeekStart = false }

            case MPV_EVENT_START_FILE:
                if isActivePlayback {
                    fileStarted = true
                }

            case MPV_EVENT_FILE_LOADED:
                guard isActivePlayback else { break }
                // Reset one-shot start position so future loads start from 0 unless specified.
                mpv_set_property_string(mpv, "start", "none")
                fileLoaded = true
                if loadPending {
                    mpv_set_property_string(mpv, "pause", pauseRequested ? "yes" : "no")
                }
                let fSize = getInt64("file-size")
                if fSize > 0 { initialFileSize = fSize }
                let dur = getDouble("duration")
                if dur.isFinite && dur > 0 { duration = dur }
                enforceRequestedTracks()
                refreshTracks()
                playbackLog.info("file loaded duration=\(self.duration, format: .fixed(precision: 1)) pos=\(self.getDouble("time-pos"), format: .fixed(precision: 1)) size=\(fSize)")

            case MPV_EVENT_PLAYBACK_RESTART:
                guard isActivePlayback, fileLoaded else { break }
                if loadPending {
                    loadPending = false
                    if ttffMs == nil, let started = loadStartedAt {
                        ttffMs = Int(Date().timeIntervalSince(started) * 1000)
                    }
                } else if seeks.pending != nil, !awaitingSeekStart, !getFlag("seeking") {
                    // The seek landed: mpv decoded a frame there, so the position is real. A restart
                    // before the pending seek started, or while mpv is still seeking, belongs to a seek
                    // the newer one replaced.
                    let pos = getDouble("time-pos")
                    let landed = pos.isFinite && pos >= 0 ? pos : nil
                    seeks.landed(at: landed, at: Date())
                    playbackLog.info("seek landed at \(landed ?? -1, format: .fixed(precision: 1))")
                    userSought = true
                    if let landed { currentTime = landed }
                }
                refreshTracks()
                playbackLog.info("audio \(self.getString("audio-codec-name"), privacy: .public) \(self.getString("audio-params/hr-channels"), privacy: .public) → out \(self.getString("audio-out-params/hr-channels"), privacy: .public)")
                let paused = getFlag("pause")
                let buffering = getFlag("paused-for-cache")
                isPaused = paused
                if buffering {
                    status = .buffering
                } else {
                    status = paused ? .paused : .playing
                }
                if !paused {
                    NowPlayingCoordinator.shared.reassertAudioSession()
                }

            case MPV_EVENT_END_FILE:
                guard isActivePlayback, fileStarted,
                      let dataPtr = ev.data?.assumingMemoryBound(to: mpv_event_end_file.self) else { break }
                let reason = dataPtr.pointee.reason
                let errCode = dataPtr.pointee.error
                playbackLog.info("end-file reason=\(reason.rawValue) error=\(errCode) pos=\(self.getDouble("time-pos"), format: .fixed(precision: 1)) since-load=\(self.loadStartedAt.map { Date().timeIntervalSince($0) } ?? -1, format: .fixed(precision: 1))")
                if reason == MPV_END_FILE_REASON_ERROR {
                    let errStr = errCode < 0
                        ? String(cString: mpv_error_string(errCode))
                        : (lastNetworkErrorDetail ?? "Stream failed to open.")
                    if attemptPreFirstFrameTorrentRetry() {
                        break
                    }
                    handlePlaybackError(errStr)
                } else if reason == MPV_END_FILE_REASON_EOF {
                    handleEOFReached()
                }

            case MPV_EVENT_PROPERTY_CHANGE:
                guard isActivePlayback,
                      let propPtr = ev.data?.assumingMemoryBound(to: mpv_event_property.self),
                      let tag = PropTag(rawValue: ev.reply_userdata) else { break }
                handlePropertyChange(tag: tag, prop: propPtr.pointee)

            case MPV_EVENT_LOG_MESSAGE:
                guard let msgPtr = ev.data?.assumingMemoryBound(to: mpv_event_log_message.self) else { break }
                let prefix = String(cString: msgPtr.pointee.prefix)
                let text = String(cString: msgPtr.pointee.text).trimmingCharacters(in: .whitespacesAndNewlines)
                inspectLogMessage(prefix: prefix, text: text)

            default:
                break
            }
        }
    }

    private func handlePropertyChange(tag: PropTag, prop: mpv_event_property) {
        switch tag {
        case .timePos:
            guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return }
            let val = data.assumingMemoryBound(to: Double.self).pointee
            guard val.isFinite && val >= 0 else { return }
            // A position before this load's FILE_LOADED is the previous file's: it neither shows nor
            // starts anything.
            guard fileLoaded else { return }
            let now = Date()
            if now.timeIntervalSince(lastTimePublishAt) >= 0.10 || abs(val - currentTime) >= 0.25 {
                lastTimePublishAt = now
                currentTime = val
            }
            // A start at a saved position reads that second as soon as the file opens, long before
            // a frame is decoded there (a cold torrent: 3–12 s). Only a playhead moving past the start
            // stands in for PLAYBACK_RESTART; otherwise the loading screen left for a frozen frame.
            if ttffMs == nil && val > loadedStartTime + 0.5, let started = loadStartedAt {
                ttffMs = Int(Date().timeIntervalSince(started) * 1000)
                loadPending = false
            }
            if !loadPending, !isSeeking {
                if let last = lastProgressPos, val > last, val - last <= 1.5 {
                    let before = playedSeconds
                    playedSeconds += val - last
                    if before < 1, playedSeconds >= 1 {
                        playbackLog.info("playing: advanced to \(val, format: .fixed(precision: 1)) from start \(self.loadedStartTime, format: .fixed(precision: 1))")
                    }
                }
                lastProgressPos = val
            } else {
                lastProgressPos = nil
            }
            // After a seek past the end the playhead stays where the stream really was.
            if !loadPending, !isSeeking, endReason != .seekedPastEnd {
                seeks.observed(val, at: now)
            }

        case .duration:
            guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return }
            let val = data.assumingMemoryBound(to: Double.self).pointee
            if val.isFinite && val > 0 {
                duration = val
            }

        case .pause:
            // Before the first frame, only play/pause can change intent. A queued property event
            // from the replaced file must not unpause this file at FILE_LOADED or on retry.
            guard !loadPending, prop.format == MPV_FORMAT_FLAG else { return }
            if case .failed = status { return }
            if eofReached { return }
            isPaused = getFlag("pause")
            status = isPaused ? .paused : (getFlag("paused-for-cache") ? .buffering : .playing)

        case .pausedForCache:
            guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return }
            let buffering = data.assumingMemoryBound(to: Int32.self).pointee != 0
            if case .failed = status { return }
            if eofReached { return }
            if buffering {
                status = .buffering
            } else if !loadPending {
                bufferingPercent = nil
                status = isPaused ? .paused : .playing
            }

        case .cacheBufferingState:
            guard prop.format == MPV_FORMAT_INT64, let data = prop.data else { return }
            let percent = Int(data.assumingMemoryBound(to: Int64.self).pointee)
            // Only meaningful during a stall; mpv leaves the last figure in place afterwards.
            bufferingPercent = status == .buffering && (0...100).contains(percent) ? percent : nil

        case .seeking:
            // A seek into a part of the stream that isn't downloaded yet can take many seconds. It is
            // a stall like any other, so the viewer is told; PLAYBACK_RESTART ends it.
            guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return }
            let seeking = data.assumingMemoryBound(to: Int32.self).pointee != 0
            isSeeking = seeking
            if seeking, !loadPending, !eofReached, status == .playing {
                bufferingPercent = nil
                status = .buffering
            } else if !seeking, !loadPending, !eofReached, status == .buffering, !getFlag("paused-for-cache") {
                status = isPaused ? .paused : .playing
            }

        case .eofReached:
            guard prop.format == MPV_FORMAT_FLAG, let data = prop.data else { return }
            let reached = data.assumingMemoryBound(to: Int32.self).pointee != 0
            if reached {
                handleEOFReached()
            } else if eofReached {
                eofReached = false
                endReason = .none
            }

        case .speed:
            guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return }
            let val = data.assumingMemoryBound(to: Double.self).pointee
            if val.isFinite && val > 0 {
                rate = Float(val)
            }

        case .trackCount, .aid, .sid:
            refreshTracks()

        case .videoW:
            guard prop.format == MPV_FORMAT_INT64, let data = prop.data else { return }
            videoWidth = Int(data.assumingMemoryBound(to: Int64.self).pointee)
            updateVideoMetadata()

        case .videoH:
            guard prop.format == MPV_FORMAT_INT64, let data = prop.data else { return }
            videoHeight = Int(data.assumingMemoryBound(to: Int64.self).pointee)
            updateVideoMetadata()

        case .containerFPS:
            guard prop.format == MPV_FORMAT_DOUBLE, let data = prop.data else { return }
            let fps = data.assumingMemoryBound(to: Double.self).pointee
            if fps.isFinite && fps > 0 {
                containerFPS = fps
                updateVideoMetadata()
            }

        case .primaries:
            guard prop.format == MPV_FORMAT_STRING, let data = prop.data,
                  let cStr = data.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee else { return }
            videoPrimaries = String(cString: cStr)
            updateVideoMetadata()

        case .gamma:
            guard prop.format == MPV_FORMAT_STRING, let data = prop.data,
                  let cStr = data.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee else { return }
            videoGamma = String(cString: cStr)
            updateVideoMetadata()
        }
    }

    // MARK: - EOF vs Truncated Network Stream Discrimination

    private func inspectLogMessage(prefix: String, text: String) {
        let lower = text.lowercased()
        let isNetworkError =
            lower.contains("http error 4") ||
            lower.contains("http error 5") ||
            lower.contains("error reading http response") ||
            lower.contains("connection reset") ||
            lower.contains("connection refused") ||
            lower.contains("broken pipe") ||
            lower.contains("timed out") ||
            lower.contains("i/o error") ||
            (prefix == "ffmpeg" && lower.contains("http:") && lower.contains("end of file"))

        if isNetworkError {
            lastNetworkErrorAt = Date()
            // FFmpeg's raw message can include the authenticated stream URL.
            lastNetworkErrorDetail = "The connection to the video stream failed."
        }
    }

    private func handleEOFReached() {
        guard isActivePlayback else { return }
        // Before this load's FILE_LOADED, an end is the previous file's arriving late.
        guard fileLoaded else { return }
        if loadPending {
            // The new file ended before its first frame: a failed start.
            failStart("end before the first frame")
            return
        }
        let pos = getDouble("time-pos")
        if pos.isFinite && pos >= 0 {
            currentTime = pos
        }

        // 1. Check whether the viewer manually sought past the end of A/V tracks. The end clears the
        //    seek; one that never landed leaves the playhead (and the bar) where the stream really was.
        if seeks.ended(at: currentTime, at: Date()) {
            if let playhead = seeks.playhead { currentTime = playhead }
            endReason = .seekedPastEnd
            eofReached = false
            isPaused = true
            status = .paused
            return
        }

        // 2. Check for truncated HTTP stream (e.g. HTTP 503/network cut mid-episode where libmpv reports
        //    eof-reached=yes even though byte position stopped well short of the file-size recorded at load).
        let recentNetErr = lastNetworkErrorAt.map { Date().timeIntervalSince($0) < 15.0 } ?? false
        let streamPos = getInt64("stream-pos")
        let fileSize = max(initialFileSize, getInt64("file-size"))
        let isHTTP = loadedURL?.scheme?.lowercased().hasPrefix("http") == true
        let incompleteFile = fileSize > 0 && streamPos > 0 && Double(streamPos) < Double(fileSize) * 0.92
        let effectiveDur = effectiveAudioVideoDuration ?? duration
        // A healthy skip-to-end seek can hit EOF directly via container cues without streaming every tail byte;
        // still treat any recent network error as `.networkInterruption`.
        let skipReachedEnd = lastSkipSeekAt.map { Date().timeIntervalSince($0) < 3.0 } == true
            && effectiveDur > 0
            && (lastSkipSeekTarget ?? 0) >= max(0.5, effectiveDur - 2.0)

        if (isHTTP && incompleteFile && !skipReachedEnd) || (recentNetErr && (incompleteFile || currentTime < max(1.0, effectiveDur * 0.85))) {
            let detail = lastNetworkErrorDetail ?? "Stream interrupted before the episode finished."
            handlePlaybackError(detail)
            return
        }

        // 3. An end with no playback behind it, short of the known A/V end, is a failed start (for example
        //    a resume into torrent pieces that aren't there yet), never the episode finishing.
        let knownEnd = effectiveAudioVideoDuration ?? (duration > 0 ? duration : nil)
        if !skipReachedEnd, !userSought,
           Self.isFailedStart(position: currentTime, playedSeconds: playedSeconds, knownEnd: knownEnd) {
            failStart("end without playback (pos \(String(format: "%.1f", currentTime)), known end \(knownEnd.map { String(format: "%.1f", $0) } ?? "none"))")
            return
        }
        playbackLog.info("end verified: pos \(self.currentTime, format: .fixed(precision: 1)) played \(self.playedSeconds, format: .fixed(precision: 1)) known end \(knownEnd ?? -1, format: .fixed(precision: 1))")

        // 4. Verified natural end of A/V streams (handles normal episodes AND subtitle-inflated MKVs
        //    where genuine A/V end happens at ~50% of container duration).
        if duration > 0 && currentTime > 1.0 && currentTime < duration * 0.85 {
            effectiveAudioVideoDuration = effectiveAudioVideoDuration ?? currentTime
        }
        endReason = .verifiedAudioVideoEnd
        headphones.cancelResume()
        eofReached = true
        isPaused = true
        status = .ended
    }

    /// True when an end can't be the episode finishing: the playhead never advanced under playback and
    /// isn't at the known A/V end (within 2 s). Neither time since load nor a share of the duration
    /// verifies a finish on its own.
    nonisolated static func isFailedStart(position: Double, playedSeconds: Double, knownEnd: Double?) -> Bool {
        if let knownEnd, knownEnd > 0, position >= knownEnd - 2.0 { return false }
        return playedSeconds < 1.0
    }

    private func failStart(_ why: String) {
        playbackLog.info("failed start: \(why, privacy: .public)")
        // Keep the requested start as the position, so nothing downstream reads the failed 0:00 as progress.
        currentTime = max(currentTime, loadedStartTime)
        if attemptPreFirstFrameTorrentRetry() { return }
        handlePlaybackError("The stream ended before playback started.")
    }

    private func attemptPreFirstFrameTorrentRetry() -> Bool {
        guard playedSeconds < 1.0,
              let url = loadedURL,
              url.path.contains("/Videos/"),
              preFirstFrameRetryCount < 2 else {
            return false
        }
        let delaySeconds: Double = preFirstFrameRetryCount == 0 ? 1.0 : 3.0
        preFirstFrameRetryCount += 1
        status = .loading
        fileStarted = false
        fileLoaded = false
        loadPending = true
        lastProgressPos = nil
        // Each attempt proves itself: two that each play half a second are still a failed start.
        playedSeconds = 0
        ttffMs = nil
        playbackLog.info("retrying start (attempt \(self.preFirstFrameRetryCount)) at \(self.loadedStartTime, format: .fixed(precision: 1))")
        let retryURL = url
        let retryStart = loadedStartTime
        let retryHeaders = loadedHeaders
        preFirstFrameRetryTask?.cancel()
        preFirstFrameRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard let self, !Task.isCancelled, self.isActivePlayback, self.loadedURL == retryURL,
                  let mpv = self.mpv else { return }
            if retryHeaders.isEmpty {
                mpv_set_property_string(mpv, "http-header-fields", "")
            } else {
                let formatted = retryHeaders.map { "\($0.key): \($0.value)" }.joined(separator: ",")
                mpv_set_property_string(mpv, "http-header-fields", formatted)
            }
            if retryStart > 0.5 {
                mpv_set_property_string(mpv, "start", String(format: "+%.3f", retryStart))
            } else {
                mpv_set_property_string(mpv, "start", "none")
            }
            mpv_set_property_string(mpv, "pause", self.pauseRequested ? "yes" : "no")
            self.runCommand(["loadfile", retryURL.absoluteString, "replace", "-1", self.loadedTrackOptions])
        }
        return true
    }

    private func handlePlaybackError(_ detail: String) {
        stopObservingAudio()
        endReason = .networkInterruption
        eofReached = false
        isPaused = true
        loadPending = false
        lastError = detail
        status = .failed(detail)
    }

    // MARK: - Tracks & Match Content Metadata

    private func refreshTracks() {
        let count = Int(getInt64("track-list/count"))
        guard count > 0 else { return }

        var audios: [MediaTrack] = []
        var subs: [MediaTrack] = []
        var maxAVTrackDuration: Double = 0

        for i in 0..<count {
            let type = getString("track-list/\(i)/type")
            if type == "video" || type == "audio" {
                let rawDur = getString("track-list/\(i)/metadata/DURATION")
                let altDur = rawDur.isEmpty ? getString("track-list/\(i)/metadata/duration") : rawDur
                if let parsed = Self.parseMatroskaDuration(altDur), parsed > maxAVTrackDuration {
                    maxAVTrackDuration = parsed
                }
            }
            guard type == "audio" || type == "sub" else { continue }
            let id = getString("track-list/\(i)/id")
            guard !id.isEmpty else { continue }

            let rawTitle = getString("track-list/\(i)/title")
            let lang = getString("track-list/\(i)/lang")
            let codec = getString("track-list/\(i)/codec").uppercased()
            let selected = getFlag("track-list/\(i)/selected")

            let channels = type == "audio" ? Int(getInt64("track-list/\(i)/demux-channel-count")) : 0
            let forced = type == "sub" && getFlag("track-list/\(i)/forced")
            let displayTitle = Self.trackLabel(
                title: rawTitle, lang: lang, codec: codec, channels: channels, forced: forced, fallbackIndex: i + 1
            )
            let track = MediaTrack(
                id: id,
                title: displayTitle,
                languageCode: lang.isEmpty ? nil : lang,
                isSelected: selected,
                isSubtitle: type == "sub",
                isForced: forced
            )
            if type == "audio" {
                audios.append(track)
            } else {
                subs.append(track)
            }
        }

        audioTracks = audios
        subtitleTracks = subs

        // If Matroska per-track A/V metadata reports a true duration meaningfully shorter than a
        // subtitle-inflated container duration (e.g. 23:40 A/V vs 47:16 container), publish it at load
        // so 50% preload, 85% progress, and scrubber length all use the real episode duration.
        if maxAVTrackDuration > 1.0, duration > 0, maxAVTrackDuration < duration * 0.95 {
            effectiveAudioVideoDuration = maxAVTrackDuration
        }
    }

    /// Parses Matroska/FFmpeg track `DURATION` tags (`HH:MM:SS.fffffffff` or plain seconds).
    static func parseMatroskaDuration(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let plain = Double(trimmed), plain.isFinite, plain > 0 { return plain }
        let parts = trimmed.split(separator: ":")
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]) else { return nil }
        let total = hours * 3600 + minutes * 60 + seconds
        return total.isFinite && total > 0 ? total : nil
    }

    /// "Stereo", "5.1", "7.1" from a channel count.
    static func channelLabel(_ channels: Int) -> String? {
        switch channels {
        case 1: "Mono"
        case 2: "Stereo"
        case 6: "5.1"
        case 8: "7.1"
        case 3...: "\(channels) ch"
        default: nil
        }
    }

    /// One label format for every track, from libmpv or the server: "Amedia · Russian · Dolby Digital · 5.1",
    /// "English · SRT · Forced".
    static func trackLabel(
        title: String, lang: String, codec: String, channels: Int, forced: Bool, hearingImpaired: Bool = false,
        commentary: Bool = false, fallbackIndex: Int
    ) -> String {
        var label = formatTrackTitle(title: title, lang: lang, codec: codec.uppercased(), fallbackIndex: fallbackIndex)
        if let layout = channelLabel(channels) { label += " · " + layout }
        if hearingImpaired, !title.localizedCaseInsensitiveContains("sdh"),
           !title.localizedCaseInsensitiveContains("hearing") { label += " · SDH" }
        if commentary, !title.localizedCaseInsensitiveContains("comment") { label += " · Commentary" }
        if forced, !title.localizedCaseInsensitiveContains("forced") { label += " · Forced" }
        return label
    }

    private static func formatTrackTitle(title: String, lang: String, codec: String, fallbackIndex: Int) -> String {
        let langName: String? = lang.isEmpty
            ? nil
            : Locale.current.localizedString(forLanguageCode: lang)?.localizedCapitalized ?? lang.uppercased()

        var parts: [String] = []
        if !title.isEmpty {
            parts.append(title)
            if let langName, !title.localizedCaseInsensitiveContains(langName) {
                parts.append(langName)
            }
        } else if let langName {
            parts.append(langName)
        } else {
            parts.append("Track \(fallbackIndex)")
        }

        if !codec.isEmpty {
            let prettyCodec = codec
                .replacingOccurrences(of: "SUBRIP", with: "SRT")
                .replacingOccurrences(of: "HDMV_PGS_SUBTITLE", with: "PGS")
                .replacingOccurrences(of: "EAC3", with: "Dolby Digital+")
                .replacingOccurrences(of: "AC3", with: "Dolby Digital")
            parts.append(prettyCodec)
        }
        return parts.joined(separator: " · ")
    }

    private func updateVideoMetadata() {
        if videoWidth > 0 && videoHeight > 0 {
            videoDimensions = "\(videoWidth)x\(videoHeight)"
        }
        guard videoWidth > 0, videoHeight > 0, containerFPS > 1.0 else { return }

        var extensions: [CFString: Any] = [:]
        switch videoPrimaries.lowercased() {
        case "bt.2020":
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        case "display-p3", "dci-p3":
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_P3_D65
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        default:
            extensions[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        }

        switch videoGamma.lowercased() {
        case "pq", "smpte-st-2084":
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
        case "hlg", "arib-std-b67":
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
        default:
            extensions[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_709_2
        }

        var formatDesc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_HEVC,
            width: Int32(videoWidth),
            height: Int32(videoHeight),
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &formatDesc
        )
        if status == noErr, let formatDesc {
            preferredDisplayCriteria = DisplayCriteria(
                refreshRate: Float(containerFPS),
                formatDescription: formatDesc
            )
        }
    }

    // MARK: - libmpv C Helpers

    private func setOption(_ handle: OpaquePointer, _ key: String, _ value: String) {
        _ = mpv_set_option_string(handle, key, value)
    }

    /// mpv's result: 0 or more when it took the command, a negative `mpv_error` when it refused it.
    @discardableResult
    private func runCommand(_ args: [String]) -> Int32 {
        guard let mpv else { return MPV_ERROR_UNINITIALIZED.rawValue }
        var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
        defer { for ptr in cArgs where ptr != nil { free(ptr) } }
        return cArgs.withUnsafeMutableBufferPointer { buf in
            buf.baseAddress?.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buf.count) {
                mpv_command(mpv, $0)
            } ?? MPV_ERROR_INVALID_PARAMETER.rawValue
        }
    }

    private func getString(_ name: String) -> String {
        guard let mpv, let cStr = mpv_get_property_string(mpv, name) else { return "" }
        defer { mpv_free(cStr) }
        return String(cString: cStr)
    }

    private func getDouble(_ name: String) -> Double {
        guard let mpv else { return .nan }
        var val = Double.nan
        mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &val)
        return val
    }

    private func getInt64(_ name: String) -> Int64 {
        guard let mpv else { return 0 }
        var val: Int64 = 0
        mpv_get_property(mpv, name, MPV_FORMAT_INT64, &val)
        return val
    }

    private func optionalInt64(_ name: String) -> Int64? {
        guard let mpv else { return nil }
        var val: Int64 = 0
        return mpv_get_property(mpv, name, MPV_FORMAT_INT64, &val) >= 0 ? val : nil
    }

    private func optionalDouble(_ name: String) -> Double? {
        guard let mpv else { return nil }
        var val = Double.nan
        return mpv_get_property(mpv, name, MPV_FORMAT_DOUBLE, &val) >= 0 ? val : nil
    }

    private func getFlag(_ name: String) -> Bool {
        guard let mpv else { return false }
        var val: Int32 = 0
        mpv_get_property(mpv, name, MPV_FORMAT_FLAG, &val)
        return val != 0
    }
}
