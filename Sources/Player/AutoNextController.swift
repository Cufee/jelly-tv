import Foundation

/// Distinguishes a verified natural end of audio/video playback from abnormal termination or user actions.
/// A long subtitle packet can make the container appear longer than the audio and video.
public enum PlaybackEndReason: Equatable, Sendable {
    case none
    /// Verified natural end of A/V streams (no network/demux error, not user-stopped, not seeked past end).
    case verifiedAudioVideoEnd
    /// Network drop, HTTP read error, stall timeout, or demuxer error — must trigger recovery, never auto-next.
    case networkInterruption
    /// Viewer explicitly stopped/exited playback — must never auto-advance or mark complete.
    case userStopped
    /// Immediate end right after a manual seek past the end of A/V — must not falsely auto-advance or mark watched.
    case seekedPastEnd
}

/// Preloads the next episode without advancing on a network failure, stop or seek past the end.
public struct AutoNextController: Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case countdown(secondsRemaining: Int)
        case advancing
        case dismissed
    }

    public struct StepEffect: Equatable, Sendable {
        public var shouldPreloadNext: Bool = false
        public var shouldAdvanceNow: Bool = false
    }

    public let preloadThreshold: Double
    public let triggerProgressThreshold: Double
    public let triggerRemainingSeconds: Double
    public let countdownDurationSeconds: Int

    public private(set) var state: State = .idle
    public private(set) var hasRequestedPreload = false
    public private(set) var triggeredAtProgress: Double?
    /// After the viewer skips back during the countdown, Up Next waits for the seek to be sent, then for
    /// the player to leave the old end behind, then shows again only at the real end of the episode.
    public enum Rewind: Equatable, Sendable {
        case none
        /// Skipped back; the seek hasn't been sent yet, so every update still describes the old position.
        case awaitingSeek
        /// The seek was sent; an end-of-file report may still be the old one until a position before it.
        case awaitingClear
        /// Back inside the episode: Up Next waits for a fresh end of the file.
        case awaitingEnd
    }
    public private(set) var rewind = Rewind.none

    public init(
        preloadThreshold: Double = 0.50,
        triggerProgressThreshold: Double = 0.92,
        triggerRemainingSeconds: Double = 12.0,
        countdownDurationSeconds: Int = 5
    ) {
        self.preloadThreshold = preloadThreshold
        self.triggerProgressThreshold = triggerProgressThreshold
        self.triggerRemainingSeconds = triggerRemainingSeconds
        self.countdownDurationSeconds = countdownDurationSeconds
    }

    public mutating func resetForNewEpisode() {
        state = .idle
        hasRequestedPreload = false
        triggeredAtProgress = nil
        rewind = .none
    }

    /// The countdown's timer stopped (a new load): back to idle so it can start again.
    public mutating func cancelCountdown() {
        if case .countdown = state { state = .idle }
    }

    /// The viewer skipped back: stop a running countdown at once, and show Up Next again only at the end.
    public mutating func rewound() {
        guard case .countdown = state else { return }
        state = .idle
        rewind = .awaitingSeek
    }

    /// The player was told to seek (the skip coalesces, so this comes a moment after `rewound()`).
    public mutating func seekSent() {
        if rewind == .awaitingSeek { rewind = .awaitingClear }
    }

    /// The backward skip was dropped before it reached the player: nothing moved, so Up Next may count
    /// down again where it is.
    public mutating func rewindCancelled() {
        if rewind == .awaitingSeek { rewind = .none }
    }

    public mutating func dismiss() {
        state = .dismissed
    }

    public mutating func advanceImmediately() -> StepEffect {
        state = .advancing
        return StepEffect(shouldPreloadNext: false, shouldAdvanceNow: true)
    }

    public mutating func update(
        currentTime: Double,
        duration: Double,
        isPaused: Bool,
        eofReached: Bool,
        hasNextEpisode: Bool,
        autoPlayEnabled: Bool,
        endReason: PlaybackEndReason = .none,
        effectiveAudioVideoDuration: Double? = nil,
        creditsStart: Double? = nil
    ) -> StepEffect {
        var effect = StepEffect()
        guard hasNextEpisode else { return effect }

        // Never auto-advance on abnormal termination, explicit user stop, or seeking past end.
        let blockedEnd = (endReason == .networkInterruption || endReason == .userStopped || endReason == .seekedPastEnd)
        if blockedEnd {
            if case .countdown = state {
                state = .idle
            }
            return effect
        }

        // Verified end of A/V tracks (either explicit or legacy eofReached with endReason == .none)
        let verifiedEOF = (endReason == .verifiedAudioVideoEnd) || (endReason == .none && eofReached)

        // Prefer true A/V track duration when smaller than a subtitle-inflated container duration.
        let effectiveDuration: Double
        if let avDur = effectiveAudioVideoDuration, avDur > 0 {
            effectiveDuration = duration > 0 ? min(duration, avDur) : avDur
        } else {
            effectiveDuration = duration
        }

        let progress = effectiveDuration > 0 ? min(1.0, max(0.0, currentTime / effectiveDuration)) : (verifiedEOF ? 1.0 : 0.0)
        let remaining = effectiveDuration > 0 ? max(0.0, effectiveDuration - currentTime) : 0.0

        // 1. Preload next episode once we cross 50% (or at verified A/V end if inflated duration delayed preload)
        if !hasRequestedPreload && (progress >= preloadThreshold || verifiedEOF) {
            hasRequestedPreload = true
            effect.shouldPreloadNext = true
        }

        guard autoPlayEnabled else { return effect }
        if state == .dismissed || state == .advancing { return effect }
        switch rewind {
        case .awaitingSeek:
            return effect
        case .awaitingClear:
            guard !verifiedEOF else { return effect }
            rewind = .awaitingEnd
        case .none, .awaitingEnd:
            break
        }

        // 2. Trigger auto-next at near-end OR verified A/V end (even when container duration is subtitle-inflated
        //    so progress appears to be ~50%, and even though players set isPaused = true at EOF).
        // A known credits marker (the server's Outro segment) replaces the near-end rule: the countdown
        // starts when the credits do, while frames are really playing.
        let inCredits = creditsStart.map { start in
            currentTime >= start && (effectiveDuration <= 0 || currentTime < effectiveDuration)
        } ?? false
        let nearEnd = creditsStart != nil
            ? inCredits
            : effectiveDuration > 0 && progress >= triggerProgressThreshold && remaining <= triggerRemainingSeconds
        let shouldShowCountdown = verifiedEOF || (nearEnd && !isPaused && rewind == .none)

        switch state {
        case .idle:
            if shouldShowCountdown {
                triggeredAtProgress = progress
                if countdownDurationSeconds <= 0 {
                    state = .advancing
                    effect.shouldAdvanceNow = true
                } else {
                    state = .countdown(secondsRemaining: countdownDurationSeconds)
                }
            }
        case .countdown:
            // Cancel countdown ONLY if user explicitly paused BEFORE verified EOF or scrubbed back
            if isPaused && !verifiedEOF {
                state = .idle
            } else if !verifiedEOF, let creditsStart {
                if currentTime < creditsStart - 1 { state = .idle }
            } else if !verifiedEOF && effectiveDuration > 0 && progress < triggerProgressThreshold - 0.05 {
                state = .idle
            }
        case .advancing, .dismissed:
            break
        }

        return effect
    }

    public mutating func tickCountdownSecond() -> StepEffect {
        guard case .countdown(let sec) = state else { return StepEffect() }
        if sec <= 1 {
            state = .advancing
            return StepEffect(shouldPreloadNext: false, shouldAdvanceNow: true)
        } else {
            state = .countdown(secondsRemaining: sec - 1)
            return StepEffect()
        }
    }
}

/// Watch continuity: when to report progress and when an item counts as watched.
/// - Periodic continuity sync every 15 seconds + flush on pause/exit
/// - Single-shot progress update at >= 85% completion OR verified end of audio/video tracks
/// - Resume if saved position > 5s and < 90%
public struct ContinuityController: Sendable {
    public struct Action: Equatable, Sendable {
        public var shouldSyncContinuity: Bool = false
        public var shouldMarkProgressComplete: Bool = false
    }

    public let syncIntervalSeconds: Double
    public let completionThreshold: Double
    public let resumeMaxFraction: Double

    public private(set) var lastSyncWallTime: TimeInterval?
    public private(set) var hasMarkedComplete = false

    public init(
        syncIntervalSeconds: Double = 15.0,
        completionThreshold: Double = 0.85,
        resumeMaxFraction: Double = 0.90
    ) {
        self.syncIntervalSeconds = syncIntervalSeconds
        self.completionThreshold = completionThreshold
        self.resumeMaxFraction = resumeMaxFraction
    }

    public mutating func resetForNewEpisode() {
        lastSyncWallTime = nil
        hasMarkedComplete = false
    }

    public mutating func evaluate(
        currentTime: Double,
        duration: Double,
        nowWallTime: TimeInterval,
        forceFlush: Bool = false,
        endReason: PlaybackEndReason = .none,
        effectiveAudioVideoDuration: Double? = nil
    ) -> Action {
        var action = Action()
        let effectiveDuration: Double
        if let avDur = effectiveAudioVideoDuration, avDur > 0 {
            effectiveDuration = duration > 0 ? min(duration, avDur) : avDur
        } else {
            effectiveDuration = duration
        }
        guard effectiveDuration > 0 else { return action }

        let progress = currentTime / effectiveDuration
        let completedByVerifiedEnd = (endReason == .verifiedAudioVideoEnd && currentTime >= 1.0)
        let blockedEnd = (endReason == .networkInterruption || endReason == .userStopped || endReason == .seekedPastEnd)

        if !hasMarkedComplete && !blockedEnd && (progress >= completionThreshold || completedByVerifiedEnd) {
            hasMarkedComplete = true
            action.shouldMarkProgressComplete = true
        }

        if forceFlush {
            lastSyncWallTime = nowWallTime
            action.shouldSyncContinuity = true
            return action
        }

        if let last = lastSyncWallTime {
            if nowWallTime - last >= syncIntervalSeconds {
                lastSyncWallTime = nowWallTime
                action.shouldSyncContinuity = true
            }
        } else if currentTime >= 1.0 {
            lastSyncWallTime = nowWallTime
            action.shouldSyncContinuity = true
        }

        return action
    }
}
