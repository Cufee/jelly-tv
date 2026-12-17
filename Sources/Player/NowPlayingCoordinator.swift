import Foundation
import MediaPlayer

/// Manages `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter`, and through `PlatformMediaSession` the
/// audio session and screen sleep, so hardware CEC/IR transport keys, Control Center, the iPhone Remote
/// and a Mac's media keys work reliably.
@MainActor
public final class NowPlayingCoordinator {
    public static let shared = NowPlayingCoordinator()
    private var registered = false
    private var sessionObserversInstalled = false
    private var lastCommandAt: [String: Date] = [:]
    private var commandHandler: ((RemoteCommand, RecordedRemoteEvent) -> Void)?

    private init() {}

    /// Claims the audio output for long-form playback where the platform has such a thing (tvOS's
    /// audio session), so transport keys and the iPhone remote reach this app instead of background music.
    public func reassertAudioSession() {
        PlatformMediaSession.claimPlaybackAudio()
    }

    public func activate(handler: @escaping (RemoteCommand, RecordedRemoteEvent) -> Void) {
        commandHandler = handler
        PlatformMediaSession.setPlaybackActive(true)
        // The audio session is claimed when a picture first plays, not while a release is still
        // being found: a start that fails never takes the speakers from other apps.
        registerCommandsIfNeeded()
        setCommandsEnabled(true)
        installAudioSessionObserversIfNeeded()
    }

    /// Hands the speakers back to other apps (the error screen, or leaving the player).
    public func keepScreenAwake(_ awake: Bool) {
        PlatformMediaSession.keepScreenAwake(awake)
    }

    public func releaseAudio() {
        PlatformMediaSession.releasePlaybackAudio()
    }

    public func deactivate() {
        commandHandler = nil
        PlatformMediaSession.setPlaybackActive(false)
        setCommandsEnabled(false)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    public func updateNowPlaying(
        title: String,
        subtitle: String?,
        currentTime: Double,
        duration: Double,
        isPlaying: Bool,
        rate: Float = 1.0
    ) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPMediaItemPropertyPlaybackDuration: max(0, duration),
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: rate,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
        ]
        if let subtitle { info[MPMediaItemPropertyAlbumTitle] = subtitle }
        if duration <= 0 {
            info.removeValue(forKey: MPMediaItemPropertyPlaybackDuration)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func setCommandsEnabled(_ enabled: Bool) {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.isEnabled = enabled
        cc.pauseCommand.isEnabled = enabled
        cc.togglePlayPauseCommand.isEnabled = enabled
        cc.stopCommand.isEnabled = enabled
        cc.nextTrackCommand.isEnabled = enabled
        cc.previousTrackCommand.isEnabled = enabled
        cc.skipForwardCommand.isEnabled = enabled
        cc.skipBackwardCommand.isEnabled = enabled
        cc.seekForwardCommand.isEnabled = enabled
        cc.seekBackwardCommand.isEnabled = enabled
        cc.changePlaybackPositionCommand.isEnabled = enabled
        cc.changePlaybackRateCommand.isEnabled = enabled
    }

    private func installAudioSessionObserversIfNeeded() {
        guard !sessionObserversInstalled else { return }
        sessionObserversInstalled = true
        PlatformMediaSession.observeInterruptions { [weak self] key, command in
            guard let self, self.commandHandler != nil else { return }
            // The session is taken back by the play that follows (engine.play reasserts it), never
            // here: the player may be on its error screen by now.
            if let command { self.emitDedup(key, command: command) }
        }
    }

    private func emitDedup(_ key: String, command: RemoteCommand, detail: String = "") {
        let now = Date()
        if let prev = lastCommandAt[key], now.timeIntervalSince(prev) < 0.15 {
            return
        }
        lastCommandAt[key] = now
        let rec = RecordedRemoteEvent(timestamp: now, channel: "MPRemoteCommand", name: key, detail: detail)
        commandHandler?(command, rec)
    }

    private func registerCommandsIfNeeded() {
        guard !registered else { return }
        registered = true
        let cc = MPRemoteCommandCenter.shared()

        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.emitDedup("play", command: .play) }
            return .success
        }

        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.emitDedup("pause", command: .pause) }
            return .success
        }

        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.emitDedup("togglePlayPause", command: .playPause) }
            return .success
        }

        cc.stopCommand.isEnabled = true
        cc.stopCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.emitDedup("stop", command: .stop) }
            return .success
        }

        cc.nextTrackCommand.isEnabled = true
        cc.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.emitDedup("nextTrack", command: .nextEpisode) }
            return .success
        }

        cc.previousTrackCommand.isEnabled = true
        cc.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.emitDedup("previousTrack", command: .previousEpisode) }
            return .success
        }

        cc.skipForwardCommand.isEnabled = true
        cc.skipForwardCommand.preferredIntervals = [10]
        cc.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor in self?.emitDedup("skipForward", command: .skipForward(seconds: interval), detail: "+\(Int(interval))s") }
            return .success
        }

        cc.skipBackwardCommand.isEnabled = true
        cc.skipBackwardCommand.preferredIntervals = [10]
        cc.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor in self?.emitDedup("skipBackward", command: .skipBackward(seconds: interval), detail: "-\(Int(interval))s") }
            return .success
        }

        cc.seekForwardCommand.isEnabled = true
        cc.seekForwardCommand.addTarget { [weak self] event in
            let isBegin = (event as? MPSeekCommandEvent)?.type == .beginSeeking
            Task { @MainActor in
                self?.emitDedup(isBegin ? "seekForward.begin" : "seekForward.end", command: isBegin ? .scanBegin(direction: 1) : .scanEnd)
            }
            return .success
        }

        cc.seekBackwardCommand.isEnabled = true
        cc.seekBackwardCommand.addTarget { [weak self] event in
            let isBegin = (event as? MPSeekCommandEvent)?.type == .beginSeeking
            Task { @MainActor in
                self?.emitDedup(isBegin ? "seekBackward.begin" : "seekBackward.end", command: isBegin ? .scanBegin(direction: -1) : .scanEnd)
            }
            return .success
        }

        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let ev = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in
                self?.emitDedup("changePosition", command: .seekAbsolute(seconds: ev.positionTime), detail: "\(Int(ev.positionTime))s")
            }
            return .success
        }

        cc.changePlaybackRateCommand.isEnabled = true
        cc.changePlaybackRateCommand.supportedPlaybackRates = [0.75, 1.0, 1.25, 1.5, 2.0]
        cc.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let ev = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            Task { @MainActor in
                self?.emitDedup("changeRate", command: .setPlaybackRate(ev.playbackRate), detail: "\(ev.playbackRate)x")
            }
            return .success
        }
    }
}
