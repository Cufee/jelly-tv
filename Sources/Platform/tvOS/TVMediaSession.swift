import AVFoundation
import UIKit

/// tvOS side of `NowPlayingCoordinator`: the audio session, the idle timer and remote-control events.
@MainActor
enum PlatformMediaSession {
    static let mpvExclusiveAudio = true

    /// Exclusive long-form playback (no `.mixWithOthers`), so Bluetooth/AirPods buttons, CEC transport
    /// keys, Control Center, and iPhone Remote route to this app instead of background music.
    static func claimPlaybackAudio() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, policy: .longFormAudio, options: [])
        try? session.setActive(true)
    }

    /// libmpv draws through Metal, so tvOS can't see a video playing and would dim, start the screen
    /// saver and sleep (turning the TV off over HDMI) mid-film. The player holds the screen awake
    /// itself, only while something plays (the shared player's `PlayerUIModel.keepsScreenAwake`).
    static func keepScreenAwake(_ awake: Bool) {
        UIApplication.shared.isIdleTimerDisabled = awake
    }

    static func setPlaybackActive(_ active: Bool) {
        if !active { keepScreenAwake(false) }
        if active {
            UIApplication.shared.beginReceivingRemoteControlEvents()
        } else {
            UIApplication.shared.endReceivingRemoteControlEvents()
            releasePlaybackAudio()
        }
    }

    /// libmpv releases the session when its audio output closes, but a start that failed or was
    /// abandoned before any audio never opened one: hand the speakers back to other apps either way.
    /// (While libmpv's output is still closing this fails harmlessly, and libmpv releases it.)
    static func releasePlaybackAudio() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
