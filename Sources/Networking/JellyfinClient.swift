import Foundation

enum JellyfinError: LocalizedError, Sendable {
    case invalidURL
    case http(status: Int, message: String)
    case unauthorized

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Enter a server address without credentials, query or fragment."
        case .http(let status, let message):
            return message.isEmpty ? "The server answered with an error (HTTP \(status))." : "\(message) (HTTP \(status))"
        case .unauthorized: return "Your sign-in has expired. Sign in again."
        }
    }

    var status: Int? {
        if case .http(let status, _) = self { return status }
        return nil
    }

    /// One plain sentence for any error thrown while talking to the server. Raw detail goes to Diagnostics.
    static func viewerMessage(for error: Error, host: String) -> String {
        if let error = error as? JellyfinError { return error.errorDescription ?? "Something went wrong." }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return "This Apple TV is offline. Check the network connection."
            case .cannotFindHost, .dnsLookupFailed:
                return "Can't find \(host). Check the address."
            case .cannotConnectToHost, .timedOut:
                return "Can't reach \(host). Check that the server is running."
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                return "Couldn't make a secure connection to \(host)."
            default: break
            }
        }
        if error is DecodingError { return "The server sent data this app doesn't understand." }
        return error.localizedDescription
    }
}

struct APILogEntry: Identifiable, Sendable {
    let id = UUID()
    let timestamp: Date
    let method: String
    let path: String
    let status: Int?
    let durationMs: Int
    let note: String?
}

/// One client per Jellyfin session. Remux metadata is optional.
actor JellyfinClient {
    static let userAgent = "JellyTV/0.1 (tvOS)"
    static let clientName = "JellyTV"
    static let clientVersion = "0.1"
    static let defaultTimeout: TimeInterval = 30
    /// Probing a new source can take longer than browsing the library.
    static let playbackInfoTimeout: TimeInterval = 95
    /// The fields every list asks for: enough to draw a card and its caption.
    static let cardFields = "Overview,PrimaryImageAspectRatio,ParentId"

    let baseURL: String
    let session: ServerSession?
    private(set) var apiLog: [APILogEntry] = []
    let deviceId: String

    private let urlSession: URLSession
    private let decoder = JSONDecoder()

    #if DEBUG
    /// Simulator walkthroughs (`--ui-no-progress`) read the catalog but never
    /// change the account: watch progress, watched marks, favorites and settings stay as they were.
    /// Signing in, Quick Connect and asking for releases still go through.
    static let readOnly = ProcessInfo.processInfo.arguments.contains("--ui-no-progress")
    static let slowLoad: Double? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--ui-slow-load"), i + 1 < args.count else { return nil }
        return Double(args[i + 1])
    }()

    /// A local stand-in for the server's bookmarks in a read-only run: the position each dropped report
    /// would have saved, laid over the items read back for the rest of the launch, so playing, Back and
    /// reopening can be walked through. Only items the server lists anyway; it never adds one to a list.
    private var fixtureTicks: [String: Int64] = [:]

    private func recordFixture(_ report: ProgressReport) {
        guard Self.readOnly else { return }
        fixtureTicks[report.itemId] = Ticks.ticks(report.positionSeconds)
    }

    private func applyFixture<T>(_ value: T) -> T {
        guard Self.readOnly, !fixtureTicks.isEmpty else { return value }
        func patch(_ item: BaseItem) -> BaseItem {
            guard let ticks = fixtureTicks[item.id] else { return item }
            var item = item
            var data = item.userData ?? UserItemData()
            // Like the server: stopping in the last 10 % marks it watched and clears the bookmark.
            if let runtime = item.runTimeTicks, runtime > 0, Double(ticks) >= Double(runtime) * 0.9 {
                data.played = true
                data.playbackPositionTicks = 0
            } else {
                data.playbackPositionTicks = ticks
            }
            item.userData = data
            return item
        }
        if let item = value as? BaseItem { return patch(item) as! T }
        if var page = value as? ItemsResponse {
            page.items = page.items.map(patch)
            return page as! T
        }
        if let items = value as? [BaseItem] { return items.map(patch) as! T }
        return value
    }
    #endif

    static func isAccountWrite(_ method: String, _ path: String) -> Bool {
        guard method != "GET" else { return false }
        let allowed = ["/Users/AuthenticateByName", "/Users/AuthenticateWithQuickConnect", "/QuickConnect/",
                       "/Sessions/Capabilities", "/PlaybackInfo"]
        return !allowed.contains { path.contains($0) }
    }

    init(baseURL: String, session: ServerSession?, deviceId: String, urlSession: URLSession = .shared) {
        self.baseURL = Self.normalize(baseURL)
        self.session = session
        self.deviceId = deviceId
        self.urlSession = urlSession
    }

    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") { s = "https://\(s)" }
        return s
    }

    nonisolated var host: String { URL(string: baseURL)?.host ?? baseURL }

    /// `MediaBrowser Client=…, Device=…, DeviceId=…, Version=…[, Token=…]`.
    nonisolated func authorizationHeader(token: String?) -> String {
        var parts = [
            "Client=\"\(Self.clientName)\"",
            "Device=\"Apple TV\"",
            "DeviceId=\"\(deviceId)\"",
            "Version=\"\(Self.clientVersion)\"",
        ]
        if let token { parts.append("Token=\"\(token)\"") }
        return "MediaBrowser " + parts.joined(separator: ", ")
    }

    // MARK: Core

    private func request(
        _ method: String, _ path: String, query: [String: String?] = [:], body: Data? = nil,
        timeout: TimeInterval = defaultTimeout
    ) async throws -> Data {
        guard var components = URLComponents(string: baseURL), components.host?.isEmpty == false,
              components.user == nil, components.password == nil, components.query == nil,
              components.fragment == nil else { throw JellyfinError.invalidURL }
        components.path += path
        let items = query.compactMap { key, value in value.map { URLQueryItem(name: key, value: $0) } }
            .sorted { $0.name < $1.name }
        if !items.isEmpty { components.queryItems = items }
        guard let url = components.url else { throw JellyfinError.invalidURL }
        #if DEBUG
        if Self.readOnly, Self.isAccountWrite(method, path) {
            return Data("{}".utf8)
        }
        // `--ui-slow-load <seconds>`: every read waits first, so walkthroughs can see loading states.
        if method == "GET", let delay = Self.slowLoad { try await Task.sleep(for: .seconds(delay)) }
        #endif

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(authorizationHeader(token: session?.token), forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let started = Date()
        do {
            let (data, response) = try await urlSession.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 {
                record(method, path, status: status, started: started, note: nil)
                throw JellyfinError.unauthorized
            }
            guard (200..<300).contains(status) else {
                let message = String(data: data.prefix(300), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                // The server's own words go to the log for Diagnostics; viewers get a plain sentence.
                record(method, path, status: status, started: started, note: message.hasPrefix("<") ? nil : message)
                throw JellyfinError.http(status: status, message: message.hasPrefix("<") ? "" : message)
            }
            record(method, path, status: status, started: started, note: nil)
            return data
        } catch let error as JellyfinError {
            throw error
        } catch {
            record(method, path, status: nil, started: started, note: (error as? URLError).map { "\($0.code.rawValue)" } ?? "\(error)")
            throw error
        }
    }

    private func get<T: Decodable>(_ path: String, _ query: [String: String?] = [:], timeout: TimeInterval = defaultTimeout) async throws -> T {
        let value = try decoder.decode(T.self, from: try await request("GET", path, query: query, timeout: timeout))
        #if DEBUG
        return applyFixture(value)
        #else
        return value
        #endif
    }

    private func record(_ method: String, _ path: String, status: Int?, started: Date, note: String?) {
        let entry = APILogEntry(
            timestamp: started, method: method, path: path, status: status,
            durationMs: Int(Date().timeIntervalSince(started) * 1000), note: note
        )
        apiLog.append(entry)
        if apiLog.count > 200 { apiLog.removeFirst(apiLog.count - 200) }
    }

    private var userId: String { session?.userId ?? "" }

    // MARK: Sign-in

    func authenticate(username: String, password: String) async throws -> AuthenticationResult {
        let body = try JSONSerialization.data(withJSONObject: ["Username": username, "Pw": password])
        return try decoder.decode(AuthenticationResult.self, from: try await request("POST", "/Users/AuthenticateByName", body: body))
    }

    func quickConnectEnabled() async throws -> Bool {
        try await get("/QuickConnect/Enabled")
    }

    func quickConnectInitiate() async throws -> QuickConnectState {
        try decoder.decode(QuickConnectState.self, from: try await request("POST", "/QuickConnect/Initiate"))
    }

    func quickConnectState(secret: String) async throws -> QuickConnectState {
        try await get("/QuickConnect/Connect", ["Secret": secret])
    }

    func authenticateWithQuickConnect(secret: String) async throws -> AuthenticationResult {
        let body = try JSONSerialization.data(withJSONObject: ["Secret": secret])
        return try decoder.decode(
            AuthenticationResult.self, from: try await request("POST", "/Users/AuthenticateWithQuickConnect", body: body)
        )
    }

    /// Tells the server what this device plays, so its item-page prewarm ranks releases the same way
    /// PlaybackInfo will. Remux saves the profile per device.
    func reportCapabilities() async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "PlayableMediaTypes": ["Video"],
            "SupportedCommands": [String](),
            "SupportsMediaControl": false,
            "DeviceProfile": DeviceProfile.libmpv,
        ])
        _ = try await request("POST", "/Sessions/Capabilities/Full", body: body)
    }

    // MARK: Browse

    func views() async throws -> [BaseItem] {
        let r: ItemsResponse = try await get("/UserViews", ["UserId": userId])
        return r.items
    }

    func resume(limit: Int = 24) async throws -> [BaseItem] {
        let r: ItemsResponse = try await get("/UserItems/Resume", [
            "UserId": userId,
            "Limit": "\(limit)", "Fields": Self.cardFields, "MediaTypes": "Video",
            "EnableImageTypes": "Primary,Backdrop,Thumb", "RemuxSkipSources": "true",
        ])
        return r.items
    }

    func nextUp(limit: Int = 24, seriesId: String? = nil) async throws -> [BaseItem] {
        let r: ItemsResponse = try await get("/Shows/NextUp", [
            "UserId": userId, "Limit": "\(limit)", "Fields": Self.cardFields, "SeriesId": seriesId,
            "EnableResumable": "false", "RemuxSkipSources": "true",
        ])
        return r.items
    }

    /// The account's favorites, the same list every Jellyfin app shows: movies and shows, or episodes.
    /// Fetched a page of 100 at a time, capped at 500 so a wrong total can't loop.
    /// `complete` is false when a later page failed and only the pages before it came back.
    func favorites(episodes: Bool) async throws -> (items: [BaseItem], complete: Bool) {
        var all: [BaseItem] = []
        while all.count < 500 {
            let page: ItemsResponse
            do {
                page = try await items(
                    types: episodes ? [.episode] : [.movie, .series], sortBy: "SortName", sortOrder: "Ascending",
                    filters: "IsFavorite", start: all.count, limit: 100
                )
            } catch {
                // A later page failing keeps the pages already fetched.
                if all.isEmpty { throw error }
                return (all, false)
            }
            all += page.items
            if page.items.count < 100 || all.count >= (page.totalRecordCount ?? .max) { break }
        }
        return (all, true)
    }

    /// One page of a library or a filtered list. Without `sortBy` the server's own order is kept, which
    /// for Remux's catalogs (Popular, Trending) is the ranking.
    func items(
        parentId: String? = nil, types: [ItemKind] = [], sortBy: String? = nil, sortOrder: String? = nil,
        filters: String? = nil, searchTerm: String? = nil, start: Int = 0, limit: Int = 60,
        recursive: Bool = true
    ) async throws -> ItemsResponse {
        try await get("/Items", [
            "UserId": userId,
            "ParentId": parentId,
            "IncludeItemTypes": types.isEmpty ? nil : types.map(\.rawValue).joined(separator: ","),
            "SortBy": sortBy, "SortOrder": sortOrder, "Filters": filters, "SearchTerm": searchTerm,
            "StartIndex": "\(start)", "Limit": "\(limit)", "Recursive": recursive ? "true" : "false",
            "Fields": Self.cardFields, "EnableTotalRecordCount": "true", "RemuxSkipSources": "true",
        ])
    }

    /// The detail page's item. `prewarm: true` leaves out `RemuxSkipSources`, which makes Remux look up
    /// the release Play would use and start its torrent while the viewer reads the page.
    func item(_ id: String, prewarm: Bool = false) async throws -> BaseItem {
        try await get("/Items/\(id)", [
            "UserId": userId,
            "RemuxSkipSources": prewarm ? nil : "true",
            "PreferredAudioLanguage": prewarm ? preferredAudioLanguage : nil,
        ])
    }

    /// The viewer's audio language (ISO 639-2), sent with every release lookup so Remux can rank
    /// releases that have it first. Servers that don't know the parameter ignore it.
    private(set) var preferredAudioLanguage: String?

    func setPreferredAudioLanguage(_ code: String) {
        preferredAudioLanguage = code.isEmpty ? nil : code
    }

    /// Saves the viewer's audio and subtitle languages (ISO 639-2, "eng") to their server account, where
    /// Remux ranks releases and picks tracks by them, and other apps on the account start in them.
    /// The server replaces the whole configuration, so the rest is read first and sent back as it was.
    /// Saves come one at a time, the latest choice last; choices made during a save wait for it.
    func saveLanguagePreferences(audio: String, subtitle: String) async {
        pendingLanguages = (audio, subtitle)
        guard !savingLanguages else { return }
        savingLanguages = true
        defer { savingLanguages = false }
        while let wanted = pendingLanguages {
            pendingLanguages = nil
            await writeLanguagePreferences(audio: wanted.audio, subtitle: wanted.subtitle)
        }
    }

    private var pendingLanguages: (audio: String, subtitle: String)?
    private var savingLanguages = false

    private func writeLanguagePreferences(audio: String, subtitle: String) async {
        guard let data = try? await request("GET", "/Users/\(userId)"),
              let user = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var config = user["Configuration"] as? [String: Any] else { return }
        let wanted = ["AudioLanguagePreference": audio, "SubtitleLanguagePreference": subtitle]
        guard wanted.contains(where: { (config[$0.key] as? String ?? "") != $0.value }) else { return }
        config.merge(wanted) { _, new in new }
        guard let body = try? JSONSerialization.data(withJSONObject: config) else { return }
        _ = try? await request("POST", "/Users/Configuration", query: ["UserId": userId], body: body)
    }

    func seasons(seriesId: String) async throws -> [BaseItem] {
        let r: ItemsResponse = try await get("/Shows/\(seriesId)/Seasons", [
            "UserId": userId, "Fields": "ChildCount", "RemuxSkipSources": "true",
        ])
        return r.items
    }

    func episodes(seriesId: String, seasonId: String?) async throws -> [BaseItem] {
        let r: ItemsResponse = try await get("/Shows/\(seriesId)/Episodes", [
            "UserId": userId, "SeasonId": seasonId, "Fields": Self.cardFields,
            "RemuxSkipSources": "true",
        ])
        return r.items
    }

    func similar(_ id: String, limit: Int = 16) async throws -> [BaseItem] {
        let r: ItemsResponse = try await get("/Items/\(id)/Similar", [
            "UserId": userId, "Limit": "\(limit)", "Fields": Self.cardFields, "RemuxSkipSources": "true",
        ])
        return r.items
    }

    func search(_ term: String, limit: Int = 40) async throws -> [BaseItem] {
        try await items(types: [.movie, .series], searchTerm: term, limit: limit).items
    }

    // MARK: User data

    func setPlayed(_ id: String, _ played: Bool) async throws -> UserItemData {
        try decoder.decode(UserItemData.self, from: try await request(played ? "POST" : "DELETE", "/UserPlayedItems/\(id)", query: ["UserId": userId]))
    }

    func setFavorite(_ id: String, _ favorite: Bool) async throws -> UserItemData {
        try decoder.decode(UserItemData.self, from: try await request(favorite ? "POST" : "DELETE", "/UserFavoriteItems/\(id)", query: ["UserId": userId]))
    }

    // MARK: Playback

    /// Remux probes the release here (seconds on a cold torrent, instant after a prewarm) and falls back
    /// across releases, so this is the one call Play waits on.
    /// `mediaSourceId` names a release the viewer picked; Remux probes it first and, unless told
    /// `RemuxNoFallback` (always, unless `allowFallback`), may answer with another release of the same resolution.
    func playbackInfo(
        itemId: String, startSeconds: Double, mediaSourceId: String? = nil, allowFallback: Bool = false,
        audioIndex: Int? = nil, subtitleIndex: Int? = nil
    ) async throws -> PlaybackInfoResponse {
        var body: [String: Any] = [
            "UserId": userId,
            "DeviceProfile": DeviceProfile.libmpv,
            "MaxStreamingBitrate": 120_000_000,
            "StartTimeTicks": Ticks.ticks(startSeconds),
            "AutoOpenLiveStream": true,
            "EnableDirectPlay": true,
            "EnableDirectStream": true,
            "EnableTranscoding": true,
        ]
        if let audioIndex { body["AudioStreamIndex"] = audioIndex }
        if let subtitleIndex { body["SubtitleStreamIndex"] = subtitleIndex }
        if let mediaSourceId { body["MediaSourceId"] = mediaSourceId }
        let data = try await request(
            "POST", "/Items/\(itemId)/PlaybackInfo",
            query: [
                "UserId": userId, "RemuxNoFallback": mediaSourceId == nil || allowFallback ? nil : "true",
                "PreferredAudioLanguage": preferredAudioLanguage,
            ],
            body: try JSONSerialization.data(withJSONObject: body), timeout: Self.playbackInfoTimeout
        )
        return try decoder.decode(PlaybackInfoResponse.self, from: data)
    }

    /// The original file, served with Range support. libmpv demuxes MKV and every track itself.
    nonisolated func directStreamURL(itemId: String, mediaSourceId: String, playSessionId: String?, token: String) -> URL? {
        var c = URLComponents(string: "\(baseURL)/Videos/\(itemId)/stream")
        c?.queryItems = [
            URLQueryItem(name: "Static", value: "true"),
            URLQueryItem(name: "MediaSourceId", value: mediaSourceId),
            URLQueryItem(name: "PlaySessionId", value: playSessionId),
            URLQueryItem(name: "DeviceId", value: deviceId),
            URLQueryItem(name: "ApiKey", value: token),
        ].filter { $0.value != nil }
        return c?.url
    }

    /// The item's intro, recap and credits. `mediaSourceId` asks for the playing release's own times
    /// (servers that don't know them answer for the item).
    func mediaSegments(itemId: String, mediaSourceId: String? = nil, playSessionId: String? = nil) async -> [MediaSegment] {
        let r: MediaSegmentsResponse? = try? await get(
            "/MediaSegments/\(itemId)", ["MediaSourceId": mediaSourceId, "PlaySessionId": playSessionId]
        )
        return r?.items ?? []
    }

    /// What Remux is doing for this device's pending PlaybackInfo. Throws `.http(404)` on servers
    /// without the route.
    func remuxStartProgress(itemId: String) async throws -> RemuxStartProgress {
        try await get("/remux/playback/progress", ["ItemId": itemId], timeout: 5)
    }

    /// The torrent behind a playing session. Throws `.http(404)` on servers without the route.
    func remuxSessionStats(playSessionId: String) async throws -> RemuxSessionStats {
        try await get("/remux/playback/\(playSessionId)/stats", timeout: 5)
    }

    /// A player failure that didn't come from a request, kept with the request log for Diagnostics.
    func notePlaybackFailure(_ what: String, detail: String) {
        record("PLAYER", what, status: nil, started: Date(), note: detail)
    }

    /// Reports go one at a time (the player's report queue); a short timeout keeps a dead request from
    /// holding back the Stopped or Playing behind it.
    static let reportTimeout: TimeInterval = 10

    func reportPlaying(_ report: ProgressReport) async {
        _ = try? await request("POST", "/Sessions/Playing", body: report.json(), timeout: Self.reportTimeout)
    }

    func reportProgress(_ report: ProgressReport) async {
        #if DEBUG
        recordFixture(report)
        #endif
        _ = try? await request("POST", "/Sessions/Playing/Progress", body: report.json(), timeout: Self.reportTimeout)
    }

    func reportStopped(_ report: ProgressReport) async {
        #if DEBUG
        recordFixture(report)
        #endif
        _ = try? await request("POST", "/Sessions/Playing/Stopped", body: report.json(), timeout: Self.reportTimeout)
    }

    // MARK: Images

    /// `maxWidth` asks the server for a smaller copy; remote (TMDB) originals come back full size either
    /// way and the image pipeline downsamples them.
    nonisolated func imageURL(itemId: String, type: String, tag: String?, maxWidth: Int, index: Int? = nil) -> String {
        var path = "\(baseURL)/Items/\(itemId)/Images/\(type)"
        if let index { path += "/\(index)" }
        var query = "maxWidth=\(maxWidth)&quality=90"
        if let tag { query += "&tag=\(tag)" }
        return path + "?" + query
    }
}

/// The body of `/Sessions/Playing`, `/Progress` and `/Stopped`.
struct ProgressReport: Sendable {
    var itemId: String
    var mediaSourceId: String?
    var playSessionId: String?
    var positionSeconds: Double
    var isPaused: Bool
    var audioStreamIndex: Int?
    var subtitleStreamIndex: Int?
    var failed = false

    func json() -> Data {
        var body: [String: Any] = [
            "ItemId": itemId,
            "PositionTicks": Ticks.ticks(positionSeconds),
            "IsPaused": isPaused,
            "CanSeek": true,
            "PlayMethod": "DirectPlay",
        ]
        if let mediaSourceId { body["MediaSourceId"] = mediaSourceId }
        if let playSessionId { body["PlaySessionId"] = playSessionId }
        if let audioStreamIndex { body["AudioStreamIndex"] = audioStreamIndex }
        if let subtitleStreamIndex { body["SubtitleStreamIndex"] = subtitleStreamIndex }
        if failed { body["Failed"] = true }
        return (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
    }
}
