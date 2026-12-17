import SwiftUI

/// Home: a spotlight, watch progress, favorites and a shelf for each video library.
struct HomeView: View {
    @Environment(AppState.self) private var appState
    @State private var model = HomeModel()
    /// True until the spotlight has taken focus once: the app opens on its main action, not the tab bar.
    @State private var heroClaimsFocus = true

    var body: some View {
        Group {
            switch model.phase {
            case .loading:
                HomeSkeleton()
            case .loaded where model.isEmpty && model.favoritesPending:
                // Favorites may still fill it: "Nothing Here Yet" waits for them.
                HomeSkeleton()
            case .failed(let message):
                TVStateMessage(
                    symbol: "wifi.exclamationmark", title: "Can't Load Home", message: message,
                    actionTitle: "Try Again", action: { Task { await model.load(appState, quietly: false) } }
                )
            case .loaded where model.isEmpty:
                TVStateMessage(
                    symbol: "sparkles.tv", title: "Nothing Here Yet",
                    message: "Your server didn't list anything to watch. Try again in a moment.",
                    actionTitle: "Reload", action: { Task { await model.load(appState, quietly: false) } }
                )
            case .loaded:
                content
            }
        }
        .background(Theme.canvas.ignoresSafeArea())
        .task { await model.load(appState, quietly: false) }
        // Something was watched or marked: refresh in place, keeping what is on screen and focus.
        .onChange(of: appState.libraryRevision) { Task { await model.load(appState, quietly: true) } }
    }

    private var content: some View {
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: TVStyle.shelfGap) {
                if let hero = model.hero {
                    HomeHero(item: hero, episode: model.heroEpisode, claimsFocus: $heroClaimsFocus)
                        .focusSection()
                }
                if !model.continueWatching.isEmpty {
                    ItemShelf(title: "Continue Watching", items: model.continueWatching, style: .thumb, prewarmsOnFocus: true)
                }
                if !model.nextUp.isEmpty {
                    ItemShelf(title: "Next Up", items: model.nextUp, style: .thumb, prewarmsOnFocus: true)
                }
                if !model.favorites.isEmpty {
                    ItemShelf(title: "Favorites", items: model.favorites)
                }
                if !model.favoriteEpisodes.isEmpty {
                    ItemShelf(title: "Favorite Episodes", items: model.favoriteEpisodes, style: .thumb)
                }
                ForEach(model.rows) { row in
                    ItemShelf(title: row.title, items: row.items)
                }
            }
            .padding(.bottom, 60)
        }
        .scrollClipDisabled()
        .ignoresSafeArea(edges: [.top, .horizontal])
    }
}

@MainActor
@Observable
final class HomeModel {
    enum Phase: Equatable { case loading, loaded, failed(String) }

    struct Row: Identifiable {
        let id: String
        let title: String
        let items: [BaseItem]
    }

    private(set) var phase: Phase = .loading
    private(set) var continueWatching: [BaseItem] = []
    private(set) var nextUp: [BaseItem] = []
    private(set) var rows: [Row] = []
    private(set) var favorites: [BaseItem] = []
    private(set) var favoriteEpisodes: [BaseItem] = []
    private(set) var hero: BaseItem?
    /// For a show in the spotlight, the episode Resume or Play starts: the one being watched or next up.
    private(set) var heroEpisode: BaseItem?
    /// The favorites requests of the newest load haven't both settled, so an empty Home isn't final.
    private(set) var favoritesPending = false
    /// Which favorites shelves (episodes or not) hold the whole list.
    private var completeFavorites: Set<Bool> = []
    private var loadGeneration = 0

    var isEmpty: Bool {
        hero == nil && continueWatching.isEmpty && nextUp.isEmpty && rows.isEmpty && favorites.isEmpty && favoriteEpisodes.isEmpty
    }

    func load(_ appState: AppState, quietly: Bool) async {
        // Only a load the closed player's reports triggered (it bumps the revision once the server has
        // the final position) may drop what that player left off on.
        let carriesLastPlayed = appState.lastPlayed != nil && appState.libraryRevision > appState.lastPlayedRevision
        let lastPlayedRevision = appState.lastPlayedRevision
        guard let client = appState.client else { return }
        loadGeneration += 1
        let generation = loadGeneration
        if !quietly && (phase != .loaded || isEmpty) { phase = .loading }
        favoritesPending = true
        defer { if generation == loadGeneration { favoritesPending = false } }
        // The favorites rows start with everything else but each joins Home on its own when it
        // arrives; a failed request keeps the row already shown.
        let favoriteRows = [false, true].map { episodes in
            Task {
                guard let list = try? await client.favorites(episodes: episodes), generation == loadGeneration else { return }
                // A partial answer never replaces a complete shelf or shortens one.
                let shown = episodes ? favoriteEpisodes : favorites
                guard list.complete || (!completeFavorites.contains(episodes) && list.items.count >= shown.count) else { return }
                if list.complete { completeFavorites.insert(episodes) } else { completeFavorites.remove(episodes) }
                if episodes { favoriteEpisodes = list.items } else { favorites = list.items }
            }
        }
        do {
            async let resume = client.resume()
            async let next = client.nextUp()
            let views = try await client.views()
            let rows = await withTaskGroup(of: (Int, Row?).self) { group in
                for (index, view) in views.enumerated() where ["movies", "tvshows", "mixed", nil].contains(view.collectionType) {
                    group.addTask {
                        // Keep curated collections in server order, including episode collections.
                        let types: [ItemKind] = view.kind == .boxSet ? [] : [.movie, .series]
                        let page = try? await client.items(parentId: view.id, types: types, limit: 24)
                        guard let items = page?.items, !items.isEmpty else { return (index, nil) }
                        return (index, Row(id: view.id, title: view.title, items: items))
                    }
                }
                var found: [(Int, Row)] = []
                for await (index, row) in group { if let row { found.append((index, row)) } }
                return found.sorted { $0.0 < $1.0 }.map(\.1)
            }
            let resumeItems = (try? await resume) ?? []
            // Next Up repeats a show that is already in Continue Watching; show it once.
            let resumingSeries = Set(resumeItems.compactMap(\.seriesId))
            let allNext = (try? await next) ?? []
            let nextItems = allNext.filter { !resumingSeries.contains($0.seriesId ?? "") }
            // A newer load (after a toggle or a playback) started meanwhile: its answer wins.
            guard generation == loadGeneration else { return }
            var newHero = hero
            if hero == nil || !quietly {
                newHero = await Self.pickHero(client, resumeItems + nextItems, rows)
            } else if let current = hero {
                // Same spotlight, so focus stays put, but with today's bookmark: Resume must never
                // start from (and report) the position it had before the last playback.
                if let fresh = try? await client.item(current.id) {
                    newHero = fresh
                } else if let listed = (resumeItems + nextItems).first(where: { $0.id == current.id }) {
                    newHero = listed
                }
            }
            // A show's Resume starts what its page's Play starts: the server's next up for it, else the
            // episode it lists as being watched. The account's Next Up is the same query for every show,
            // so it only needs asking again when the show isn't in it.
            var newHeroEpisode: BaseItem?
            if let show = newHero, show.kind == .series {
                newHeroEpisode = allNext.first { $0.seriesId == show.id }
                if newHeroEpisode == nil {
                    newHeroEpisode = (try? await client.nextUp(limit: 1, seriesId: show.id))?.first
                        ?? resumeItems.first { $0.kind == .episode && $0.seriesId == show.id }
                }
            }
            // The hero lookups awaited: a newer load may have landed meanwhile and must not be undone.
            guard generation == loadGeneration else { return }
            heroEpisode = newHeroEpisode
            continueWatching = resumeItems
            nextUp = nextItems
            self.rows = rows
            hero = newHero
            phase = .loaded
            // The server has the last player's final position now (the reload waited for it).
            // A player that closed while this load ran left a newer one, which this answer predates.
            if carriesLastPlayed, appState.lastPlayedRevision == lastPlayedRevision { appState.lastPlayed = nil }
            for row in favoriteRows { await row.value }
        } catch JellyfinError.unauthorized {
            appState.handleUnauthorized()
        } catch {
            if phase != .loaded { phase = .failed(JellyfinError.viewerMessage(for: error, host: client.host)) }
        }
    }

    /// The spotlight: the show or movie the viewer is in the middle of, else the first shelf's lead title.
    /// An episode stands in for its series so the spotlight has series art.
    private static func pickHero(_ client: JellyfinClient, _ watching: [BaseItem], _ rows: [Row]) async -> BaseItem? {
        if let first = watching.first {
            if first.kind == .episode, let seriesId = first.seriesId, let series = try? await client.item(seriesId) {
                return series
            }
            return first
        }
        return rows.first?.items.first
    }
}

/// The spotlight at the top of Home: full-bleed backdrop, the title's logo or name, a line of facts,
/// the overview, and two actions. The first shelf peeks in from the bottom.
struct HomeHero: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openItem) private var openItem
    let item: BaseItem
    let episode: BaseItem?
    @Binding var claimsFocus: Bool
    @FocusState private var focus: Focus?

    enum Focus: Hashable { case primary, info }

    static let height: CGFloat = 740

    /// What the main button starts: the title itself, or for a show the episode being watched. Right
    /// after a player closes, what it left off on, since Home hasn't reloaded from the server yet.
    private var playTarget: BaseItem? {
        if let last = appState.lastPlayed, last.id == item.id || last.seriesId == item.id { return last }
        return item.kind.isPlayable ? item : episode
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            HeroBackdrop(url: appState.client?.backdropURL(item))
            VStack(alignment: .leading, spacing: 22) {
                TitleArt(item: item, logoURL: appState.client?.logoURL(item))
                MetadataLine(parts: ItemFacts.line(item))
                if let overview = item.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.body)
                        .foregroundStyle(TVStyle.textSecondary)
                        .lineLimit(3)
                        .frame(maxWidth: 900, alignment: .leading)
                }
                // Resume (or Play), then the title's page. A show with no episode to start
                // offers its page alone, never two buttons that open the same thing.
                HStack(spacing: 24) {
                    if let target = playTarget {
                        Button { appState.play(target) } label: {
                            Label([target.progress == nil ? "Play" : "Resume", item.kind.isPlayable ? nil : target.episodeLabel]
                                    .compactMap { $0 }.joined(separator: " "),
                                  systemImage: "play.fill")
                        }
                        .buttonStyle(.pillPrimary)
                        .focused($focus, equals: .primary)
                    }
                    // Kept outside the `if`, so a reload that adds or drops the main button leaves this one
                    // (and focus on it) in place.
                    Button { openItem(item) } label: {
                        if item.kind.isPlayable { Text("More Info") } else { Label("Episodes", systemImage: "list.bullet") }
                    }
                    .buttonStyle(TVPillButtonStyle(isPrimary: playTarget == nil))
                    .focused($focus, equals: .info)
                }
                .padding(.top, 8)
                // Coming down from the tab bar lands on the main action, not the button under the tab.
                .defaultFocus($focus, playTarget == nil ? .info : .primary, priority: .userInitiated)
            }
            .padding(.leading, TVStyle.edge)
            .padding(.bottom, 80)
        }
        .frame(height: Self.height)
        .task {
            guard claimsFocus else { return }
            claimsFocus = false
            // Focus can only move to a view that is already on screen.
            try? await Task.sleep(for: .milliseconds(120))
            if appState.selectedTab == .home, appState.playback == nil { focus = playTarget == nil ? .info : .primary }
        }
    }

}

/// Backdrop art that dissolves into the page: darker on the left for text and fading out at the bottom.
struct HeroBackdrop: View {
    let url: String?
    var height: CGFloat = HomeHero.height

    var body: some View {
        ZStack {
            Theme.canvas
            Artwork(url: url, maxPixelSize: ArtworkSize.backdrop * 2)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .clipped()
            HeroScrim()
        }
        .frame(height: height)
    }
}

/// The shading over hero artwork: dark on the left for text, fading into the page at the bottom.
struct HeroScrim: View {
    var body: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: Theme.canvas.opacity(0.92), location: 0),
                    .init(color: Theme.canvas.opacity(0.65), location: 0.32),
                    .init(color: Theme.canvas.opacity(0.12), location: 0.62),
                    .init(color: .clear, location: 0.85),
                ],
                startPoint: .leading, endPoint: .trailing
            )
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .clear, location: 0.45),
                    .init(color: Theme.canvas.opacity(0.80), location: 0.82),
                    .init(color: Theme.canvas, location: 1),
                ],
                startPoint: .top, endPoint: .bottom
            )
        }
    }
}

/// The title as its logo when the server has one, else as text.
struct TitleArt: View {
    let item: BaseItem
    let logoURL: String?
    var maxWidth: CGFloat = 760

    var body: some View {
        if let logoURL {
            CachedArtworkView(urlString: logoURL, maxPixelSize: maxWidth * 2, contentMode: .fit) {
                titleText
            }
            .frame(maxWidth: maxWidth, maxHeight: 220, alignment: .bottomLeading)
            .accessibilityLabel(item.title)
        } else {
            titleText
        }
    }

    private var titleText: some View {
        Text(item.kind == .episode ? (item.seriesName ?? item.title) : item.title)
            .font(.system(size: 76, weight: .bold))
            .foregroundStyle(.white)
            .lineLimit(2)
            .minimumScaleFactor(0.7)
            .frame(maxWidth: 1100, alignment: .leading)
    }
}

/// Short facts about an item for metadata lines.
enum ItemFacts {
    static func line(_ item: BaseItem) -> [String] {
        var parts: [String] = []
        if let year = item.productionYear { parts.append(String(year)) }
        if let rating = item.officialRating { parts.append(rating) }
        if item.kind == .series, let count = item.childCount, count > 0 {
            parts.append(count == 1 ? "1 Season" : "\(count) Seasons")
        } else if item.runtimeSeconds > 0 {
            parts.append(duration(item.runtimeSeconds))
        }
        if let genres = item.genres?.prefix(2), !genres.isEmpty { parts.append(genres.joined(separator: ", ")) }
        if let score = item.communityRating, score > 0 { parts.append("★ \(String(format: "%.1f", score))") }
        return parts
    }

    /// "1 hr 52 min", "48 min".
    static func duration(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        return minutes >= 60 ? "\(minutes / 60) hr \(minutes % 60) min" : "\(minutes) min"
    }
}

struct HomeSkeleton: View {
    var body: some View {
        // Laid out like the loaded page: the spotlight's height from the top of the screen, then the
        // shelves, so each block sits where its cards will land. The stack is taller than the screen, so
        // it hangs from the top of an overlay; a plain frame would centre it and lift every block.
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                VStack(alignment: .leading, spacing: TVStyle.shelfGap) {
                    Spacer().frame(height: HomeHero.height)
                    TVShelfSkeleton(size: TVStyle.thumbSize, count: 5, captionHeight: 116)
                    TVShelfSkeleton(size: TVStyle.posterSize, count: 7, captionHeight: 156)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .ignoresSafeArea(edges: [.top, .horizontal])
        // Something focusable while loading, so Back and the tab bar behave.
        .focusable()
    }
}
