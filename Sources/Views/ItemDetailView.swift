import SwiftUI

/// A movie's or show's page: full-bleed backdrop, title art, facts and overview, then the actions.
/// Shows add their seasons and episodes below. Opening the page asks Remux to warm the release Play
/// will use, so the stream is usually ready by the time Play is pressed.
struct ItemDetailView: View {
    @Environment(AppState.self) private var appState
    let item: BaseItem

    @State private var detail: BaseItem?
    /// The episode Play starts on a show's page: next up, else the first.
    @State private var playTarget: BaseItem?
    /// The item whose releases the Sources menu lists, fetched with the prewarm.
    @State private var sourcesItem: BaseItem?
    @State private var seasons: [BaseItem] = []
    @State private var selectedSeason: String?
    @State private var episodes: [BaseItem] = []
    @State private var episodesLoading = false
    @State private var similar: [BaseItem] = []
    @State private var showOverview = false
    @State private var showSources = false
    @State private var confirmMarkPlayed = false
    @State private var loadError: String?
    @FocusState private var focus: Focus?
    @State private var placedFocus = false
    @State private var checkingAgain = false
    @State private var focusCheckAgainOnDismiss = false
    @FocusState private var episodeFocus: String?

    enum Focus: Hashable { case play, overview, sources, fromBeginning }

    private var shown: BaseItem { detail ?? item }
    private var isSeries: Bool { shown.kind == .series }
    private var playable: BaseItem? { isSeries ? playTarget : shown }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: TVStyle.shelfGap) {
                header
                if isSeries { seasonsSection }
                if !similar.isEmpty {
                    ItemShelf(title: "More Like This", items: similar)
                }
            }
            .padding(.bottom, 80)
            // An episode's page has no full-width row: without this it hugs its header, centred.
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollClipDisabled()
        .background(alignment: .top) {
            HeroBackdrop(url: appState.client?.backdropURL(shown), height: 1080)
                .ignoresSafeArea()
        }
        .background(Theme.canvas.ignoresSafeArea())
        .ignoresSafeArea(edges: [.top, .horizontal])
        .defaultFocus($focus, .play)
        .task {
            // A page opened without a press (coming back to a title after tvOS ended the app) leaves
            // focus on the tab bar: start on Play, as a page opened from a card does.
            guard !placedFocus else { return }
            placedFocus = true
            try? await Task.sleep(for: .milliseconds(400))
            if focus == nil, episodeFocus == nil { focus = .play }
        }
        .task { await load() }
        // Play turned into Check Again: the buttons it hid can't keep focus or an open Sources list.
        .onChange(of: noStreams) { _, none in
            guard none else { return }
            if showSources {
                // Closing the sheet would hand focus back to the Sources button, which is gone, so
                // focus fell to the tab bar. Once the sheet has left, land on Check Again.
                focusCheckAgainOnDismiss = true
                showSources = false
            } else if focus == .sources || focus == .fromBeginning {
                focus = .play
            }
        }
        .onChange(of: appState.libraryRevision) { Task { await refreshWatchState() } }
        .task(id: selectedSeason) { await loadEpisodes() }
        .confirmationDialog(
            shown.isPlayed ? "Mark every episode of \(shown.title) as unwatched?" : "Mark every episode of \(shown.title) as watched?",
            isPresented: $confirmMarkPlayed, titleVisibility: .visible
        ) {
            Button(shown.isPlayed ? "Mark as Unwatched" : "Mark as Watched") {
                Task { await appState.setPlayed(shown, !shown.isPlayed) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .remoteSheet(isPresented: $showOverview) {
            OverviewSheet(item: shown)
        }
        .remoteSheet(isPresented: $showSources, onDismiss: {
            if focusCheckAgainOnDismiss { focus = .play }
            focusCheckAgainOnDismiss = false
        }) {
            if let target = playable {
                // Always openable: "Automatic" is a valid choice while the releases are still loading.
                SourcesSheet(item: target, sources: sourcesItem?.id == target.id ? (sourcesItem?.mediaSources ?? []) : []) { sourceId in
                    showSources = false
                    appState.play(target, sourceId: sourceId)
                }
            }
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 22) {
            Spacer(minLength: 0)
            TitleArt(item: shown, logoURL: appState.client?.logoURL(shown))
            MetadataLine(parts: ItemFacts.line(shown))
            if let overview = shown.overview, !overview.isEmpty {
                Button { showOverview = true } label: {
                    Text(overview)
                        .font(.body)
                        .foregroundStyle(TVStyle.textSecondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: 1000, alignment: .leading)
                }
                .buttonStyle(OverviewButtonStyle())
                .focused($focus, equals: .overview)
            }
            if let availability {
                Label(availability, systemImage: noStreams ? "exclamationmark.circle" : "calendar")
                    .font(.callout)
                    .foregroundStyle(TVStyle.textSecondary)
            }
            actions
                .padding(.top, 8)
                // Down from the overview and Up from the seasons both land on Play.
                .focusSection()
                .defaultFocus($focus, .play, priority: .userInitiated)
            if let loadError {
                Text(loadError)
                    .font(.callout)
                    .foregroundStyle(TVStyle.textSecondary)
            }
        }
        .padding(.horizontal, TVStyle.edge)
        .padding(.bottom, isSeries ? 30 : 120)
        // A show's season tabs and the top of its episodes peek in below the header. Play must sit high
        // enough that focusing it never scrolls the page, or the tab bar half-hides.
        .frame(height: isSeries ? 760 : 920, alignment: .bottomLeading)
        .focusSection()
    }

    private var actions: some View {
        HStack(spacing: 24) {
            Button {
                if noStreams {
                    Task { await checkSourcesAgain() }
                } else if let playable {
                    appState.play(playable)
                }
            } label: {
                if noStreams {
                    Label(checkingAgain ? "Checking…" : "Check Again", systemImage: "arrow.clockwise")
                } else {
                    Label(playTitle, systemImage: "play.fill")
                }
            }
            .buttonStyle(.pillPrimary)
            .focused($focus, equals: .play)

            if let playable, playable.progress != nil, !noStreams {
                Button { appState.play(playable, startAt: 0) } label: {
                    Label("From Beginning", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.pill)
                .focused($focus, equals: .fromBeginning)
            }

            if playable != nil, !noStreams {
                Button { showSources = true } label: {
                    Label(sourcesTitle, systemImage: "server.rack")
                }
                .buttonStyle(.pill)
                .focused($focus, equals: .sources)
            }

            Button {
                Task { await appState.setFavorite(shown, !shown.isFavorite) }
            } label: {
                Image(systemName: shown.isFavorite ? "heart.fill" : "heart")
            }
            .buttonStyle(.pill)
            .accessibilityLabel(shown.isFavorite ? "Remove from Favorites" : "Add to Favorites")

            // Marking a whole show is rare and hard to undo, so it sits behind a menu and a question.
            Menu {
                Button(shown.isPlayed ? "Mark as Unwatched" : "Mark as Watched",
                       systemImage: shown.isPlayed ? "eye.slash" : "checkmark.circle") {
                    if isSeries { confirmMarkPlayed = true } else { Task { await appState.setPlayed(shown, !shown.isPlayed) } }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .accessibilityLabel("More")
            }
            .buttonStyle(.pill)
        }
    }

    /// "Play", "Resume · 23 min left", "Resume S1, E4", "Play S1, E1". Stays enabled while the show's
    /// next episode loads ("Play") so focus has somewhere to land.
    private var playTitle: String {
        guard let playable else { return "Play" }
        if playable.kind == .episode, let coming = playable.comingLabel { return coming }
        let episode = isSeries ? playable.episodeLabel.map { " \($0)" } ?? "" : ""
        if let progress = playable.progress, playable.runtimeSeconds > 0 {
            let left = max(1, Int(((1 - progress) * playable.runtimeSeconds / 60).rounded(.up)))
            return isSeries ? "Resume\(episode)" : "Resume · \(left) min left"
        }
        return "Play\(episode)"
    }

    /// Remux looked up what Play would start and found nothing.
    private var noStreams: Bool {
        guard let playable, sourcesItem?.id == playable.id else { return false }
        return sourcesItem?.hasNoStreams == true
    }

    /// One line above the buttons when Play can't start anything real: no streams, or not out yet.
    private var availability: String? {
        guard let playable else { return nil }
        if noStreams {
            return playable.isUnreleased
                ? "No streams yet. \(playable.kind == .episode ? "It airs" : "It comes out") \(Self.longDate(playable))."
                : "No streams available right now. Try again later."
        }
        if playable.isUnreleased {
            return "\(playable.kind == .episode ? "Airs" : "Comes out") \(Self.longDate(playable)). Sources listed now may be something else."
        }
        return nil
    }

    private static func longDate(_ item: BaseItem) -> String {
        item.releaseDate?.formatted(.dateTime.month(.wide).day().year()) ?? "later"
    }

    /// Asks Remux for releases again (it keeps an empty answer for about a minute).
    private func checkSourcesAgain() async {
        guard let playable, !checkingAgain else { return }
        checkingAgain = true
        defer { checkingAgain = false }
        // A failed check (the server restarting) keeps the last answer rather than offering Play.
        guard let fetched = await appState.prewarmedItem(playable.id), self.playable?.id == playable.id else { return }
        sourcesItem = fetched
    }

    private var sourcesTitle: String {
        guard sourcesItem?.id == playable?.id, let count = sourcesItem?.mediaSources?.count else { return "Finding Sources…" }
        return count == 1 ? "1 Source" : "\(count) Sources"
    }

    // MARK: Seasons and episodes

    @ViewBuilder
    private var seasonsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if seasons.count > 1 {
                Picker("Season", selection: $selectedSeason) {
                    ForEach(seasons) { season in
                        Text(season.title).tag(Optional(season.id))
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .padding(.horizontal, TVStyle.edge)
                .focusSection()
            }
            if episodes.isEmpty && episodesLoading {
                // With season tabs the row has no title line, so the skeleton's is cropped away and its
                // blocks rise to where the untitled row's cards land.
                let untitled = seasons.count > 1 ? TVStyle.shelfTitleHeight + 4 : 0
                TVShelfSkeleton(size: TVStyle.thumbSize, count: 5, captionHeight: 175)
                    .padding(.top, -untitled)
                    .clipped()
            } else if !episodes.isEmpty {
                // With season tabs above, the row needs no title of its own. Entering the row lands
                // on the next episode to watch, so every card must exist even when it is off screen;
                // the row then scrolls to it with the margin intact. A season of hundreds (long anime)
                // stays lazy: laying out every card would load every thumbnail at once.
                TVShelf(seasons.count > 1 ? "" : (seasons.first?.title ?? "Episodes"), lazy: episodes.count > 40) {
                    ForEach(episodes) { episode in
                        EpisodeCard(episode: episode)
                            .focused($episodeFocus, equals: episode.id)
                    }
                }
                .defaultFocus($episodeFocus, playTarget?.id, priority: .userInitiated)
            }
        }
    }

    // MARK: Loading

    private func load() async {
        guard let client = appState.client else { return }
        let startTarget = playTarget?.id
        do {
            let fetched = try await client.item(item.id)
            detail = fetched
            loadError = nil
            if fetched.kind == .series {
                async let next = client.nextUp(limit: 1, seriesId: fetched.id)
                async let seasonList = client.seasons(seriesId: fetched.id)
                // Specials (season 0) go last, as in the TV app.
                let list = (try? await seasonList) ?? []
                seasons = list.filter { ($0.indexNumber ?? 1) > 0 } + list.filter { $0.indexNumber == 0 }
                var target = (try? await next)?.first
                if target == nil, let first = seasons.first {
                    target = try? await client.episodes(seriesId: fetched.id, seasonId: first.id).first
                }
                // A newer pick (from returning out of the player) wins over this slow first load.
                if playTarget?.id == startTarget {
                    playTarget = target
                    selectedSeason = target?.seasonId ?? seasons.first?.id
                    if let target {
                        let prewarmed = await appState.prewarmedItem(target.id)
                        // The viewer may have picked another episode meanwhile; its releases win.
                        if playTarget?.id == target.id { sourcesItem = prewarmed }
                    }
                }
                if selectedSeason == nil { selectedSeason = playTarget?.seasonId ?? seasons.first?.id }
            } else if fetched.kind.isPlayable {
                sourcesItem = await appState.prewarmedItem(fetched.id)
            }
            similar = (try? await client.similar(fetched.id)) ?? []
        } catch JellyfinError.unauthorized {
            appState.handleUnauthorized()
        } catch {
            loadError = JellyfinError.viewerMessage(for: error, host: client.host)
        }
    }

    private func loadEpisodes() async {
        guard let client = appState.client, isSeries, let selectedSeason else { return }
        episodesLoading = true
        defer { episodesLoading = false }
        let list = (try? await client.episodes(seriesId: shown.id, seasonId: selectedSeason)) ?? []
        guard selectedSeason == self.selectedSeason else { return }
        episodes = list
    }

    /// After playback or a mark, refresh progress and the next episode without moving focus.
    private func refreshWatchState() async {
        guard let client = appState.client else { return }
        if let fetched = try? await client.item(item.id) { detail = fetched }
        if isSeries {
            if let next = try? await client.nextUp(limit: 1, seriesId: item.id).first {
                let moved = next.id != playTarget?.id
                playTarget = next
                if moved {
                    // The releases belong to the episode Play starts; fetch the new one's, and drop
                    // the answer if Play has moved on again meanwhile.
                    sourcesItem = nil
                    let fetched = await appState.prewarmedItem(next.id)
                    if playTarget?.id == next.id { sourcesItem = fetched }
                }
            }
            await loadEpisodes()
        }
    }
}

/// An episode in a show's row: its still, "E4 · Title", minutes left or watched, and two lines of
/// overview. Select plays it; holding Select offers the real choices.
struct EpisodeCard: View {
    @Environment(AppState.self) private var appState
    let episode: BaseItem

    var body: some View {
        Button { if !episode.isUnreleased { appState.play(episode) } } label: {
            EpisodeCardLabel(
                imageURL: appState.client?.thumbURL(episode),
                title: [episode.indexNumber.map { "E\($0)" }, episode.title].compactMap { $0 }.joined(separator: " · "),
                subtitle: subtitle,
                detail: episode.overview,
                progress: episode.progress,
                isWatched: episode.isPlayed
            )
            // Not aired yet: there's nothing to play, and the card says when there will be.
            .opacity(episode.isUnreleased ? 0.5 : 1)
        }
        .buttonStyle(.borderless)
        .contextMenu { ItemMenu(item: episode, offersShow: false) }
    }

    private var subtitle: String? {
        if let coming = episode.comingLabel { return coming }
        if let progress = episode.progress, episode.runtimeSeconds > 0 {
            return "\(max(1, Int(((1 - progress) * episode.runtimeSeconds / 60).rounded(.up)))) min left"
        }
        return episode.runtimeSeconds > 0 ? ItemFacts.duration(episode.runtimeSeconds) : nil
    }
}

/// The overview on a page: lifts on a quiet platter when focused, keeping its white text readable.
struct OverviewButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        OverviewBody(configuration: configuration)
    }

    private struct OverviewBody: View {
        let configuration: ButtonStyleConfiguration
        @TVControlFocus private var isFocused

        var body: some View {
            configuration.label
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(isFocused ? Theme.surfaceStrong : .clear))
                .padding(.horizontal, -20)
                .animation(TVStyle.focusSpring, value: isFocused)
        }
    }
}

/// The whole overview, readable from the couch. Back closes it.
struct OverviewSheet: View {
    let item: BaseItem

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text(item.title)
                .font(.title2.bold())
            ScrollView {
                Text(item.overview ?? "")
                    .font(.body)
                    .foregroundStyle(TVStyle.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .focusable()
        }
        .padding(60)
        .frame(width: 1200, height: 700)
    }
}

/// Every release the server found for an item, labelled by where it comes from. Choosing one plays
/// it; "Automatic" lets the server pick and fall back.
struct SourcesSheet: View {
    @Environment(AppState.self) private var appState
    let item: BaseItem
    let sources: [MediaSource]
    let choose: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Sources")
                .font(.title2.bold())
                .padding(.horizontal, 20)
            ScrollView {
                VStack(spacing: 14) {
                    Button { choose(nil) } label: {
                        SourceRow(title: "Automatic", detail: "The best source that starts, with fallback", symbol: "sparkles")
                    }
                    .buttonStyle(TVRowButtonStyle(multiline: true))
                    ForEach(sources, id: \.id) { source in
                        let label = SourceLabel(source)
                        Button { choose(source.id) } label: {
                            SourceRow(
                                title: label.title.isEmpty ? (source.name ?? "Source") : label.title,
                                detail: [label.detail, label.filename].compactMap { $0?.isEmpty == false ? $0 : nil }
                                    .joined(separator: "\n"),
                                symbol: label.kindSymbol,
                                note: appState.playbackPreferences.missingAudioNote(label)
                                    ?? (label.remembered ? "Worked last time" : (label.standby ? "Ready" : nil))
                            )
                        }
                        .buttonStyle(TVRowButtonStyle(multiline: true))
                    }
                }
                .padding(20)
            }
        }
        .padding(40)
        .frame(width: 1300, height: 900)
    }
}

struct SourceRow: View {
    let title: String
    let detail: String
    let symbol: String
    var note: String? = nil
    @Environment(\.tvRowIsFocused) private var isFocused

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            Image(systemName: symbol)
                .font(.system(size: 34))
                .frame(width: 44)
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.system(size: 29, weight: .medium))
                    .lineLimit(1)
                if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 23))
                        .foregroundStyle(isFocused ? Color.black.opacity(0.6) : TVStyle.textSecondary)
                        .lineLimit(3)
                }
            }
            Spacer(minLength: 0)
            if let note {
                Text(note)
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(isFocused ? Color.black.opacity(0.7) : TVStyle.textSecondary)
            }
        }
        .padding(.vertical, 16)
    }
}
