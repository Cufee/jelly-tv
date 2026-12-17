import Foundation

/// The engine's one record of where the stream really is and which seek is in flight.
///
/// `playhead` moves only to positions the stream reached: playback advancing, or a seek mpv landed.
/// `pending` is a seek mpv accepted and hasn't landed; the bar may show its target, but nothing saves
/// or resumes from it. Every way a seek ends clears `pending`: it lands (`landed`), mpv refuses it (the
/// engine never calls `sent`), mpv ignores it and plays on from the old spot (`observed`), a newer seek
/// replaces it (`sent`), the file ends (`ended`), or the load ends (`reset`).
struct SeekTracker {
    struct Pending: Equatable {
        let target: Double
        /// The viewer's own seek (scrub, skip, scan), as opposed to Skip Intro/Credits.
        let manual: Bool
        /// The playhead when it was sent, to tell a seek mpv ignored from a slow one.
        let from: Double
        /// Playback speed when it was sent: at 2× an ignored seek plays on twice as fast.
        var rate: Double = 1
        let sentAt: Date
    }

    private(set) var playhead: Double?
    private(set) var pending: Pending?
    /// The viewer's last seek that landed: an end of file just after it is still the seek's.
    private(set) var lastManualLanding: (target: Double, at: Date)?

    /// A new load or a stop: nothing is known about the next stream.
    mutating func reset() {
        playhead = nil
        pending = nil
        lastManualLanding = nil
    }

    /// mpv accepted a seek. It replaces any seek still in flight.
    mutating func sent(to target: Double, manual: Bool, from: Double, rate: Double = 1, at now: Date) {
        pending = Pending(target: target, manual: manual, from: from, rate: max(rate, 1), sentAt: now)
        lastManualLanding = nil
    }

    /// Playback sped up while a seek is in flight: an ignored seek now plays on faster from the old spot.
    mutating func rateChanged(_ rate: Double) {
        if let seek = pending, rate > seek.rate { pending?.rate = rate }
    }

    /// mpv decoded a frame after the seek: where it landed is the playhead.
    mutating func landed(at position: Double?, at now: Date) {
        guard let seek = pending else { return }
        playhead = position ?? seek.target
        if seek.manual { lastManualLanding = (seek.target, now) }
        pending = nil
    }

    /// A playback position from mpv (not during a seek's own wait). With no seek in flight it is the
    /// playhead. With one in flight, mpv reports the target until it lands; a position that keeps
    /// advancing from the old spot for a few seconds means mpv ignored the seek.
    mutating func observed(_ position: Double, at now: Date) {
        if let seek = pending {
            guard Self.wasIgnored(seek, position: position, now: now) else { return }
            pending = nil
        }
        playhead = position
    }

    /// The file ended at `position`. True when the end comes from the viewer's seek past the end, which
    /// never finishes the episode: the playhead stays where the stream really was. Any other end is
    /// where the stream got to.
    mutating func ended(at position: Double, at now: Date) -> Bool {
        let seekCaused: Bool
        if let seek = pending, seek.manual {
            seekCaused = Self.isSeekCausedEnd(seekPending: true, secondsSinceLanding: nil, target: seek.target, position: position)
        } else if let landing = lastManualLanding {
            seekCaused = Self.isSeekCausedEnd(
                seekPending: false, secondsSinceLanding: now.timeIntervalSince(landing.at), target: landing.target, position: position
            )
        } else {
            seekCaused = false
        }
        pending = nil
        lastManualLanding = nil
        if !seekCaused { playhead = position }
        return seekCaused
    }

    /// True when an end of file comes from the viewer's seek past the end: the seek is still in flight
    /// (a slow torrent seek can take many seconds), or landed under 1.5 s ago, and aimed at or beyond
    /// where the file ended.
    static func isSeekCausedEnd(seekPending: Bool, secondsSinceLanding: Double?, target: Double?, position: Double) -> Bool {
        guard let target, target >= max(0.5, position - 0.35) else { return false }
        return seekPending || (secondsSinceLanding.map { $0 < 1.5 } ?? false)
    }

    /// mpv ignored the seek: 3 s after it was sent, playback is still advancing from where it was, away
    /// from the target. (While a seek waits for data, mpv reports its target, never the old spot.)
    static func wasIgnored(_ seek: Pending, position: Double, now: Date) -> Bool {
        let elapsed = now.timeIntervalSince(seek.sentAt)
        return elapsed >= 3
            && abs(position - seek.target) > 1.5
            && position > seek.from
            && position <= seek.from + elapsed * seek.rate + 2
    }
}
