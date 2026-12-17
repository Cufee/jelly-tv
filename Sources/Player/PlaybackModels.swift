import Foundation

/// The stream's network side as the player sees it: bytes arriving per second, seconds of picture
/// buffered ahead of the playhead, and during a stall how full the buffer is toward resuming.
public struct NetworkStats: Equatable, Sendable {
    public var bytesPerSecond: Double?
    public var secondsAhead: Double?
    public var fillPercent: Int?

    public init(bytesPerSecond: Double? = nil, secondsAhead: Double? = nil, fillPercent: Int? = nil) {
        self.bytesPerSecond = bytesPerSecond
        self.secondsAhead = secondsAhead
        self.fillPercent = fillPercent
    }
}

public struct PlaybackMetrics: Codable, Sendable {
    public var startupTTFFMs: Int?
    public var urlResolutionMs: Int?
    public var lastNextTransitionMs: Int?
    public var preloadTriggered: Bool = false
    public var preloadCompleted: Bool = false
    public var autoNextTriggeredCount: Int = 0
    public var continuitySyncCount: Int = 0
    public var progressMarkedComplete: Bool = false
}

