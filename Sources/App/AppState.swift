import Foundation
import Observation
import SwiftUI

/// The app's one source of truth: who is signed in to which server, which tab is showing, and what is
/// playing. Views read it from the environment.
@MainActor
@Observable
final class AppState {
    enum AppTab: Hashable { case home, movies, shows, search, settings }

    enum Phase: Equatable {
        /// Reconnecting to the saved server at launch; nothing else shows, so the sign-in form never flashes.
        case launching
        case signedOut
        case signedIn
    }

    private(set) var phase: Phase = .launching
    private(set) var client: JellyfinClient?
    private(set) var session: ServerSession?
    var selectedTab: AppTab = .home

    /// The player, when one is open. Setting it presents the full-screen player.
    var playback: PlaybackController?
    /// What the last player left off on, for Home's Resume until Home reloads from the server (which
    /// waits for the final position to land).
    var lastPlayed: BaseItem?
    /// `libraryRevision` when `lastPlayed` was set.
    private(set) var lastPlayedRevision = 0

    /// Detail page to open at launch (simulator walkthroughs: `--ui-detail <id>`).
    var launchDetailId: String?

    /// Bumped whenever something the viewer did changes watch state (played, favorite, progress), so
    /// pages that show it reload quietly.
    private(set) var libraryRevision = 0

    let deviceId: String

    /// Settings › Playback, saved as they change.
    var playbackPreferences = PlaybackPreferences.load() {
        didSet {
            playbackPreferences.save()
            let prefs = playbackPreferences
            if prefs.audioLanguage != oldValue.audioLanguage, let client {
                Task { await client.setPreferredAudioLanguage(prefs.audioLanguage) }
            }
            if prefs.audioLanguage != oldValue.audioLanguage || prefs.subtitleLanguage != oldValue.subtitleLanguage,
               let client {
                Task { await client.saveLanguagePreferences(audio: prefs.audioLanguage, subtitle: prefs.subtitleLanguage) }
            }
        }
    }

    private static let sessionKey = "jellytv.session"
    private static let deviceIdKey = "jellytv.deviceId"
    private var prewarmedAt: [String: Date] = [:]

    init() {
        let defaults = UserDefaults.standard
        if let id = defaults.string(forKey: Self.deviceIdKey) {
            deviceId = id
        } else {
            deviceId = UUID().uuidString
            defaults.set(deviceId, forKey: Self.deviceIdKey)
        }
    }

    var host: String { client?.host ?? "" }

    // MARK: Launch and sign-in

    func launch() async {
        guard phase == .launching else { return }
        let parked = UserDefaults.standard.dictionary(forKey: Self.parkedKey)
        clearParked()
        #if DEBUG
        applyDebugLaunchArguments()
        #endif
        guard let data = UserDefaults.standard.data(forKey: Self.sessionKey),
              var saved = try? JSONDecoder().decode(ServerSession.self, from: data),
              let token = KeychainStore.loadToken(forServer: saved.serverURL) else {
            phase = .signedOut
            return
        }
        saved.token = token
        await signIn(saved, persist: false)
        openParkedItem(parked)
    }

    /// Starts using a signed-in account. The session is trusted until a request says otherwise, so a
    /// slow server never holds the first screen.
    func signIn(_ newSession: ServerSession, persist: Bool = true) async {
        let client = JellyfinClient(baseURL: newSession.serverURL, session: newSession, deviceId: deviceId)
        await client.setPreferredAudioLanguage(playbackPreferences.audioLanguage)
        self.client = client
        self.session = newSession
        if persist {
            var stored = newSession
            stored.token = ""
            UserDefaults.standard.set(try? JSONEncoder().encode(stored), forKey: Self.sessionKey)
            KeychainStore.saveToken(newSession.token, forServer: newSession.serverURL)
        }
        phase = .signedIn
        Task { try? await client.reportCapabilities() }
    }

    func signOut() {
        playback?.close()
        playback = nil
        clearParked()
        launchDetailId = nil
        if let session { KeychainStore.deleteToken(forServer: session.serverURL) }
        UserDefaults.standard.removeObject(forKey: Self.sessionKey)
        client = nil
        session = nil
        selectedTab = .home
        phase = .signedOut
    }

    /// A request said the token no longer works.
    func handleUnauthorized() {
        guard phase == .signedIn else { return }
        signOut()
    }

    // MARK: Watch state

    func noteLibraryChanged() { libraryRevision += 1 }

    func setPlayed(_ item: BaseItem, _ played: Bool) async {
        guard let client else { return }
        _ = try? await client.setPlayed(item.id, played)
        noteLibraryChanged()
    }

    func setFavorite(_ item: BaseItem, _ favorite: Bool) async {
        guard let client else { return }
        _ = try? await client.setFavorite(item.id, favorite)
        noteLibraryChanged()
    }

    // MARK: Playback

    /// Asks Remux to find and warm the release Play would use, at most once per item every 5 minutes
    /// (the server's own limit). Cheap to call from cards the viewer rests on.
    func prewarm(_ itemId: String) {
        guard let client else { return }
        let now = Date()
        if let last = prewarmedAt[itemId], now.timeIntervalSince(last) < 300 { return }
        prewarmedAt[itemId] = now
        Task.detached(priority: .utility) { _ = try? await client.item(itemId, prewarm: true) }
    }

    /// The detail page's prewarm: the same request, kept for its list of releases (the Sources menu).
    func prewarmedItem(_ itemId: String) async -> BaseItem? {
        guard let client else { return nil }
        prewarmedAt[itemId] = Date()
        return try? await client.item(itemId, prewarm: true)
    }

    /// Opens the player at once over the item's artwork; the stream is resolved behind it.
    /// `startAt` nil resumes where the viewer left off.
    func play(_ item: BaseItem, startAt: Double? = nil, sourceId: String? = nil, queue: [BaseItem] = []) {
        // An episode that hasn't aired has nothing real to play, from any card or menu.
        guard let client, let session, !(item.kind == .episode && item.isUnreleased) else { return }
        playback?.close()
        let controller = PlaybackController(
            item: item, client: client, token: session.token,
            startAt: startAt ?? debugStartAt ?? PlaybackRules.resumeSeconds(for: item),
            sourceId: sourceId ?? debugArgument("--ui-source"), queue: queue, preferences: playerPreferences
        )
        controller.onFinish = { [weak self] in self?.noteLibraryChanged() }
        controller.onPreferencesChanged = { [weak self] chosen in
            guard let self else { return }
            // Only the track choices: the rest may carry a walkthrough's override.
            self.playbackPreferences.audioLanguage = chosen.audioLanguage
            self.playbackPreferences.subtitleMode = chosen.subtitleMode
            self.playbackPreferences.subtitleLanguage = chosen.subtitleLanguage
        }
        playback = controller
        controller.start()
    }

    /// `--ui-start-at <seconds>`: walkthroughs open the player there instead of the bookmark.
    private var debugStartAt: Double? { debugArgument("--ui-start-at").flatMap(Double.init) }

    /// A walkthrough's launch argument value (`--ui-source <id>` plays that release); nil in Release.
    private func debugArgument(_ flag: String) -> String? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: flag), i + 1 < args.count { return args[i + 1] }
        #endif
        return nil
    }

    /// What the player opens with: the saved settings, plus a walkthrough's override.
    private var playerPreferences: PlaybackPreferences {
        var prefs = playbackPreferences
        #if DEBUG
        // `--ui-still-watching-after <n>`: ask after n episodes that started by themselves.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--ui-still-watching-after"), i + 1 < args.count, let n = Int(args[i + 1]) {
            prefs.asksStillWatching = true
            prefs.stillWatchingEpisodes = n
        }
        #endif
        return prefs
    }

    func closePlayer() {
        if let playback {
            lastPlayed = playback.resumeTarget
            lastPlayedRevision = libraryRevision
        }
        playback?.close()
        playback = nil
        clearParked()
    }

    // MARK: Coming back to a player tvOS ended while the app was away

    private static let parkedKey = "jellytv.parkedItem"

    /// Remembers the title playing when the app went away. If tvOS ends the app meanwhile, the next
    /// launch opens that title's page, where Resume picks up from the position the server got.
    func noteParked(_ controller: PlaybackController) {
        guard let session else { return }
        UserDefaults.standard.set([
            "id": controller.current.id, "at": Date().timeIntervalSince1970,
            "server": session.serverURL, "user": session.userId,
        ], forKey: Self.parkedKey)
    }

    func clearParked() {
        UserDefaults.standard.removeObject(forKey: Self.parkedKey)
    }

    /// The page to open at launch for a player tvOS ended in the background: the same account's,
    /// from the last day.
    private func openParkedItem(_ saved: [String: Any]?) {
        guard let saved, let id = saved["id"] as? String, let at = saved["at"] as? Double,
              Date().timeIntervalSince1970 - at < 24 * 60 * 60,
              saved["server"] as? String == session?.serverURL, saved["user"] as? String == session?.userId,
              launchDetailId == nil else { return }
        launchDetailId = id
    }

    // MARK: Debug launch arguments (simulator walkthroughs)

    #if DEBUG
    /// `--ui-tab movies|shows|search|settings` and `--ui-detail <id>` open a screen after sign-in.
    private func applyDebugLaunchArguments() {
        let args = ProcessInfo.processInfo.arguments
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        switch value("--ui-tab") {
        case "movies": selectedTab = .movies
        case "shows": selectedTab = .shows
        case "search": selectedTab = .search
        case "settings": selectedTab = .settings
        default: break
        }
        if let id = value("--ui-detail") { launchDetailId = id }
    }
    #endif
}
