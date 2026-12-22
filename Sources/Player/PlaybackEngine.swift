import AVFoundation
import Foundation
import QuartzCore

/// Pluggable player backend. The app and every view talk to this protocol only: the engine owns its
/// video surface (`makeVideoSurface`), so an `AVPlayer` or an mpv handle never leaks into the UI and a
/// libmpv adapter can replace `AVPlayerPlaybackEngine` in `AppState.init` without touching the player UI.
/// Conforming classes are `@Observable`; views read these properties directly.
@MainActor
public protocol PlaybackEngine: AnyObject {
    var engineName: String { get }
    var status: PlaybackStatus { get }
    var currentTime: Double { get }
    var duration: Double { get }
    var isPaused: Bool { get }
    /// An automatic retry must honor a pause, but not a clock that stopped because playback failed.
    var pauseRequested: Bool { get }
    var eofReached: Bool { get }
    /// Why playback ended or stopped; distinguishes natural A/V end (even on subtitle-inflated MKVs)
    /// from truncated network streams, manual stops, and seeks past end.
    var endReason: PlaybackEndReason { get }
    /// True A/V track duration when known to be shorter than a subtitle-inflated container duration.
    var effectiveAudioVideoDuration: Double? { get }
    var audioTracks: [MediaTrack] { get }
    var subtitleTracks: [MediaTrack] { get }
    var ttffMs: Int? { get }
    /// True once this load's position means something to save: the playhead advanced under playback, or
    /// the viewer sought. Until then a reported position (often 0:00 after a failed start) must not
    /// replace the saved bookmark.
    var positionConfirmed: Bool { get }
    /// A seek sent but not yet landed. `currentTime` may already show it; it isn't a position the
    /// stream has reached, so nothing reports or resumes from it.
    var pendingSeekTarget: Double? { get }
    /// The last position the stream really reached (played, or a seek landed), never a pending seek's
    /// target. Nil until `positionConfirmed`. The only position that may be reported or resumed from.
    var confirmedPlayhead: Double? { get }
    /// While `status` is `.buffering`: how full the buffer is toward resuming, 0–100. Nil when the
    /// engine doesn't report it.
    var bufferingPercent: Int? { get }
    /// True while the engine is actively executing a seek.
    var isSeeking: Bool { get }
    var videoDimensions: String? { get }
    var lastError: String? { get }
    var rate: Float { get }
    /// Refresh rate and dynamic range of the loaded video, for tvOS "Match Content". Nil until known.
    var preferredDisplayCriteria: DisplayCriteria? { get }

    /// A new view that renders this engine's video. Called once per player presentation.
    func makeVideoSurface() -> PlatformView
    /// Pre-warms heavy GPU/decoder resources off the critical playback path (no-op if not needed).
    func warmup()
    func setRate(_ rate: Float)
    func load(url: URL, headers: [String: String], startTime: Double)
    func load(url: URL, headers: [String: String], startTime: Double, audioTrack: String, subtitleTrack: String)
    func networkStats() -> NetworkStats
    func play()
    func pause()
    func togglePlayPause()
    func seek(to seconds: Double)
    /// Programmatic seek initiated by skipping a marked intro/outro segment (not a manual viewer scrub).
    func seekForSkip(to seconds: Double)
    func seekRelative(by deltaSeconds: Double)
    func selectAudioTrack(id: String)
    func selectSubtitleTrack(id: String?)
    /// Lifts subtitles above the player's controls while they are on screen, as the system player does.
    func setSubtitlesRaised(_ raised: Bool)
    /// The viewer's languages (for tracks the engine picks itself) and speakers (stereo downmixes).
    func applyPreferences(_ preferences: PlaybackPreferences)
    /// Reopens the audio output after the route changed under it or the clock stopped.
    func reloadAudioOutput()
    /// Pauses a file another start is about to replace, keeping its picture; it retries nothing itself.
    func holdForReplacement()
    /// The next `load` opens paused on its first frame (coming back to the app), until `stop`.
    func pauseNextLoad()
    func stop()
}

public extension PlaybackEngine {
    /// Loads with the audio and subtitle tracks chosen up front (mpv `aid`/`sid` values).
    func load(url: URL, headers: [String: String], startTime: Double, audioTrack: String, subtitleTrack: String) {
        load(url: url, headers: headers, startTime: startTime)
    }
    /// The stream's network side, read on demand. Engines that can't tell return nothing.
    func networkStats() -> NetworkStats { NetworkStats() }
    func warmup() {}
    func setSubtitlesRaised(_ raised: Bool) {}
    func applyPreferences(_ preferences: PlaybackPreferences) {}
    func reloadAudioOutput() {}
    func holdForReplacement() { pause() }
    func pauseNextLoad() {}
    var positionConfirmed: Bool { ttffMs != nil }
    var pendingSeekTarget: Double? { nil }
    var confirmedPlayhead: Double? { positionConfirmed ? currentTime : nil }
    var bufferingPercent: Int? { nil }
    var isSeeking: Bool { false }
    /// True from `load` until the first frame of that video is on screen.
    var isAwaitingFirstFrame: Bool {
        ttffMs == nil && (status == .loading || status == .buffering)
    }
    func seekForSkip(to seconds: Double) { seek(to: seconds) }
    /// Display duration preferring verified A/V track duration over subtitle-inflated container metadata.
    var displayDuration: Double {
        if let av = effectiveAudioVideoDuration, av > 0 {
            return duration > 0 ? min(duration, av) : av
        }
        return duration
    }
}

/// Native AVFoundation implementation with accurate TTFF measurement, track selection, and EOF detection.
@MainActor
@Observable
public final class AVPlayerPlaybackEngine: PlaybackEngine {
    public let engineName = "AVFoundation (AVPlayer)"

    public private(set) var status: PlaybackStatus = .idle
    public private(set) var currentTime: Double = 0
    public private(set) var duration: Double = 0
    public private(set) var isPaused: Bool = true
    public private(set) var eofReached: Bool = false
    public private(set) var endReason: PlaybackEndReason = .none
    public private(set) var effectiveAudioVideoDuration: Double?
    public private(set) var audioTracks: [MediaTrack] = []
    public private(set) var subtitleTracks: [MediaTrack] = []
    public private(set) var ttffMs: Int?
    public private(set) var videoDimensions: String?
    public private(set) var lastError: String?
    public private(set) var rate: Float = 1.0
    public private(set) var preferredDisplayCriteria: DisplayCriteria?

    private let player = AVPlayer()
    private let headphones = HeadphonePlayback()
    // AVPlayer may already report .paused when tvOS tells us the headphones went away.
    public private(set) var pauseRequested = false
    private var nextLoadPaused = false

    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var loadStartedAt: Date?
    private var pendingStartTime: Double = 0

    public init() {
        player.automaticallyWaitsToMinimizeStalling = true
        installPeriodicObserver()
    }

    public func pauseNextLoad() { nextLoadPaused = true }

    public func load(url: URL, headers: [String: String] = [:], startTime: Double = 0) {
        cleanupItemObservers()
        pauseRequested = nextLoadPaused
        nextLoadPaused = false
        isPaused = pauseRequested
        if isPaused { player.pause() }
        loadStartedAt = Date()
        pendingStartTime = startTime
        ttffMs = nil
        lastError = nil
        eofReached = false
        endReason = .none
        effectiveAudioVideoDuration = nil
        currentTime = startTime
        duration = 0
        audioTracks = []
        subtitleTracks = []
        videoDimensions = nil
        preferredDisplayCriteria = nil
        status = .loading

        var options: [String: Any] = [:]
        if !headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 10

        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor [weak self] in
                self?.handleItemStatusChange(item)
            }
        }

        rateObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                self?.handleTimeControlStatus(player.timeControlStatus)
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, self.player.currentItem === item else { return }
                self.handleEOF()
            }
        }

        player.replaceCurrentItem(with: item)
        player.defaultRate = rate
        headphones.start(isPlaying: { [weak self, weak item] in
            guard let self, let item, self.player.currentItem === item,
                  item.status != .failed, self.player.status != .failed, !self.eofReached else { return nil }
            return !self.pauseRequested
        }, setPlaying: { [weak self] playing in
            if playing { self?.play() } else { self?.pause() }
        })
        if !pauseRequested { player.play() }
    }

    private func handleItemStatusChange(_ item: AVPlayerItem) {
        guard player.currentItem === item else { return }
        switch item.status {
        case .readyToPlay:
            let sec = item.duration.seconds
            if sec.isFinite && sec > 0 {
                duration = sec
            }
            if pendingStartTime > 0 {
                let target = CMTime(seconds: pendingStartTime, preferredTimescale: 600)
                pendingStartTime = 0
                player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            if item.presentationSize != .zero {
                videoDimensions = "\(Int(item.presentationSize.width))x\(Int(item.presentationSize.height))"
            }
            Task { await refreshTracks(for: item) }
            #if os(tvOS)
            Task { [weak self] in
                let criteria = try? await item.asset.load(.preferredDisplayCriteria)
                guard let self, self.player.currentItem === item else { return }
                self.preferredDisplayCriteria = criteria
            }
            #endif
        case .failed:
            let err = item.error?.localizedDescription ?? "AVPlayerItem failed to load"
            lastError = err
            status = .failed(err)
            headphones.stop()
            isPaused = true
        case .unknown:
            status = .loading
        @unknown default:
            break
        }
    }

    private func handleTimeControlStatus(_ tc: AVPlayer.TimeControlStatus) {
        guard player.currentItem != nil else { return }
        switch tc {
        case .playing:
            isPaused = false
            status = .playing
            if ttffMs == nil, let started = loadStartedAt {
                ttffMs = Int(Date().timeIntervalSince(started) * 1000)
            }
        case .paused:
            isPaused = true
            if !eofReached, case .failed = status {
                // keep failed
            } else if !eofReached {
                status = .paused
            }
        case .waitingToPlayAtSpecifiedRate:
            if case .failed = status { return }
            status = .buffering
        @unknown default:
            break
        }
    }

    private func handleEOF() {
        headphones.cancelResume()
        eofReached = true
        endReason = .verifiedAudioVideoEnd
        isPaused = true
        if duration > 0 {
            currentTime = duration
        }
        status = .ended
    }

    private func installPeriodicObserver() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let sec = time.seconds
                if sec.isFinite && sec >= 0 {
                    self.currentTime = sec
                    if self.ttffMs == nil && sec > 0.01, let started = self.loadStartedAt {
                        self.ttffMs = Int(Date().timeIntervalSince(started) * 1000)
                    }
                }
                if let item = self.player.currentItem {
                    let dur = item.duration.seconds
                    if dur.isFinite && dur > 0 {
                        self.duration = dur
                    }
                    if self.videoDimensions == nil && item.presentationSize != .zero {
                        self.videoDimensions = "\(Int(item.presentationSize.width))x\(Int(item.presentationSize.height))"
                    }
                }
            }
        }
    }

    private func refreshTracks(for item: AVPlayerItem) async {
        let asset = item.asset
        var audios: [MediaTrack] = []
        var subs: [MediaTrack] = []

        if let group = try? await asset.loadMediaSelectionGroup(for: .audible) {
            let selected = item.currentMediaSelection.selectedMediaOption(in: group)
            for (idx, opt) in group.options.enumerated() {
                audios.append(MediaTrack(
                    id: "audio-\(idx)",
                    title: opt.displayName,
                    languageCode: opt.extendedLanguageTag ?? opt.locale?.identifier,
                    isSelected: opt == selected,
                    isSubtitle: false
                ))
            }
        }

        if let group = try? await asset.loadMediaSelectionGroup(for: .legible) {
            let selected = item.currentMediaSelection.selectedMediaOption(in: group)
            for (idx, opt) in group.options.enumerated() {
                subs.append(MediaTrack(
                    id: "sub-\(idx)",
                    title: opt.displayName,
                    languageCode: opt.extendedLanguageTag ?? opt.locale?.identifier,
                    isSelected: opt == selected,
                    isSubtitle: true
                ))
            }
        }

        audioTracks = audios
        subtitleTracks = subs
    }

    public func makeVideoSurface() -> PlatformView {
        let view = PlayerLayerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    public func setRate(_ rate: Float) {
        self.rate = rate
        player.defaultRate = rate
        if !isPaused {
            player.rate = rate
        }
    }

    public func play() {
        headphones.cancelResume()
        pauseRequested = false
        player.defaultRate = rate
        player.play()
        isPaused = false
    }

    public func pause() {
        headphones.cancelResume()
        pauseRequested = true
        player.pause()
        isPaused = true
    }

    public func togglePlayPause() {
        if isPaused { play() } else { pause() }
    }

    public func seek(to seconds: Double) {
        let clamped = max(0, duration > 0 ? min(duration, seconds) : seconds)
        eofReached = false
        endReason = .none
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = clamped
    }

    public func seekRelative(by deltaSeconds: Double) {
        seek(to: currentTime + deltaSeconds)
    }

    public func selectAudioTrack(id: String) {
        guard let item = player.currentItem,
              let idx = Int(id.replacingOccurrences(of: "audio-", with: "")) else { return }
        Task {
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
                  group.options.indices.contains(idx) else { return }
            item.select(group.options[idx], in: group)
            await refreshTracks(for: item)
        }
    }

    public func selectSubtitleTrack(id: String?) {
        guard let item = player.currentItem else { return }
        Task {
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
            if let id, let idx = Int(id.replacingOccurrences(of: "sub-", with: "")),
               group.options.indices.contains(idx) {
                item.select(group.options[idx], in: group)
            } else {
                item.select(nil, in: group)
            }
            await refreshTracks(for: item)
        }
    }

    public func stop() {
        headphones.stop()
        nextLoadPaused = false
        pauseRequested = false
        player.pause()
        cleanupItemObservers()
        player.replaceCurrentItem(with: nil)
        status = .idle
        isPaused = true
        currentTime = 0
        duration = 0
        eofReached = false
        endReason = .userStopped
        effectiveAudioVideoDuration = nil
    }

    private func cleanupItemObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        rateObservation?.invalidate()
        rateObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }
}
