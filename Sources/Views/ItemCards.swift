import SwiftUI

/// A card for any item. Movies, shows and collections are posters that open their page; episodes are
/// 16:9 stills that play straight away. Only the artwork lifts on focus; the caption steps aside.
struct ItemCard: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openItem) private var openItem
    let item: BaseItem
    var style: Style = .poster
    /// Resting on this card warms its stream on the server (Continue Watching, Next Up).
    var prewarmsOnFocus = false
    @FocusState private var isFocused: Bool

    enum Style { case poster, thumb, wideThumb }

    var body: some View {
        Group {
            if item.kind.isPlayable && style != .poster {
                Button { appState.play(item) } label: { label }
            } else {
                NavigationLink(value: item) { label }
            }
        }
        .buttonStyle(.borderless)
        .focused($isFocused)
        .onPlayPauseCommand {
            if item.kind.isPlayable { appState.play(item) } else { openItem(item) }
        }
        .contextMenu { ItemMenu(item: item) }
        .task(id: isFocused) {
            guard prewarmsOnFocus, isFocused, item.kind.isPlayable else { return }
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            appState.prewarm(item.id)
        }
        .accessibilityLabel([item.seriesName, item.title, item.episodeLabel].compactMap { $0 }.joined(separator: ", "))
    }

    @ViewBuilder
    private var label: some View {
        let client = appState.client
        switch style {
        case .poster:
            PosterCardLabel(
                imageURL: client?.posterURL(item),
                title: item.kind == .episode ? (item.seriesName ?? item.title) : item.title,
                subtitle: posterSubtitle,
                progress: item.progress,
                isWatched: item.isPlayed
            )
        case .thumb, .wideThumb:
            EpisodeCardLabel(
                imageURL: client?.thumbURL(item),
                title: item.kind == .episode ? (item.seriesName ?? item.title) : item.title,
                subtitle: thumbSubtitle,
                progress: item.progress,
                isWatched: item.isPlayed,
                size: style == .wideThumb ? TVStyle.wideThumbSize : TVStyle.thumbSize
            )
        }
    }

    private var posterSubtitle: String? {
        item.comingLabel ?? item.productionYear.map(String.init)
    }

    /// "S1, E4 · 23 min left" for a started episode, "S1, E4 · Title" otherwise.
    private var thumbSubtitle: String? {
        var parts: [String] = []
        if let label = item.episodeLabel { parts.append(label) }
        if let coming = item.comingLabel {
            parts.append(coming)
        } else if let progress = item.progress, item.runtimeSeconds > 0 {
            let left = Int(((1 - progress) * item.runtimeSeconds / 60).rounded(.up))
            parts.append("\(max(1, left)) min left")
        } else if item.kind == .episode {
            parts.append(item.title)
        } else if let year = item.productionYear {
            parts.append(String(year))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "  ·  ")
    }
}

/// What holding Select on an item offers. Only real choices: Resume and Play from Beginning appear
/// together only when the item has been started.
struct ItemMenu: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openItem) private var openItem
    let item: BaseItem
    /// False on the show's own page, where "Go to Show" would go nowhere.
    var offersShow = true

    var body: some View {
        if item.kind.isPlayable, !(item.kind == .episode && item.isUnreleased) {
            if item.progress != nil {
                Button("Resume", systemImage: "play.fill") { appState.play(item) }
                Button("Play from Beginning", systemImage: "arrow.counterclockwise") { appState.play(item, startAt: 0) }
            } else {
                Button("Play", systemImage: "play.fill") { appState.play(item) }
            }
        }
        if item.kind == .episode, offersShow, let seriesId = item.seriesId {
            Button("Go to Show", systemImage: "tv") {
                Task {
                    if let series = try? await appState.client?.item(seriesId) { openItem(series) }
                }
            }
        } else if item.kind != .episode, item.kind.isPlayable || item.kind == .series {
            Button("Details", systemImage: "info.circle") { openItem(item) }
        }
        if item.kind.isPlayable || item.kind == .series {
            Button(item.isPlayed ? "Mark as Unwatched" : "Mark as Watched",
                   systemImage: item.isPlayed ? "eye.slash" : "checkmark.circle") {
                Task { await appState.setPlayed(item, !item.isPlayed) }
            }
        }
        Button(item.isFavorite ? "Remove from Favorites" : "Add to Favorites",
               systemImage: item.isFavorite ? "heart.slash" : "heart") {
            Task { await appState.setFavorite(item, !item.isFavorite) }
        }
    }
}

/// A titled row of cards.
struct ItemShelf: View {
    let title: String
    let items: [BaseItem]
    var style: ItemCard.Style = .poster
    var prewarmsOnFocus = false

    var body: some View {
        TVShelf(title) {
            ForEach(items) { item in
                ItemCard(item: item, style: style, prewarmsOnFocus: prewarmsOnFocus)
            }
        }
    }
}
