import Foundation

/// Sends playback reports one at a time, in the order they were made, so a slow Progress can't land
/// after the Stopped that follows it, or after the next session's (or next player's) Playing.
///
/// It never falls behind: a session keeps at most one unsent Progress (the latest replaces it), and
/// queuing a session's Stopped drops its unsent Progress, since Stopped carries the final position.
@MainActor
final class ReportQueue {
    enum Kind: Equatable { case playing, progress, stopped, other }

    static let shared = ReportQueue()

    private struct Entry {
        let session: String
        let kind: Kind
        let work: @MainActor () async -> Void
    }

    private var entries: [Entry] = []
    private var worker: Task<Void, Never>?

    /// Queues `work` for `session` (a play session id). Work that isn't a report (a page refresh after
    /// the final Stopped) passes `.other`.
    func add(_ kind: Kind, session: String = "", _ work: @escaping @MainActor () async -> Void) {
        if kind == .progress || kind == .stopped {
            entries.removeAll { $0.session == session && $0.kind == .progress }
        }
        entries.append(Entry(session: session, kind: kind, work: work))
        guard worker == nil else { return }
        worker = Task { @MainActor in
            while !self.entries.isEmpty {
                await self.entries.removeFirst().work()
            }
            self.worker = nil
        }
    }
}
